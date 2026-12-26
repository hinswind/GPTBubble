//! Per-page session statistics. The active composer supplies a UUID, never a
//! path. Only a rollout with the same UUID in its name and header is eligible.
use serde_json::{Value as V, json};
use std::{
    fs::{self, File},
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    os::windows::fs::MetadataExt,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use windows_sys::Win32::{Foundation::FILETIME, System::Time::FileTimeToSystemTime};

fn day(id: &str) -> Option<u64> {
    if id.len() != 36
        || id.as_bytes()[14] != b'7'
        || !id.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
    {
        return None;
    }
    u64::from_str_radix(&id[..13].replace('-', ""), 16)
        .ok()
        .map(|ms| ms / 86_400_000)
}
fn folder(root: &Path, day: u64) -> Option<PathBuf> {
    let time = (day * 86400 + 11_644_473_600) * 10_000_000;
    let ft = FILETIME {
        dwLowDateTime: time as u32,
        dwHighDateTime: (time >> 32) as u32,
    };
    let mut date = unsafe { std::mem::zeroed() };
    if unsafe { FileTimeToSystemTime(&ft, &mut date) } == 0 {
        return None;
    }
    Some(root.join(format!(
        "{:04}/{:02}/{:02}",
        date.wYear, date.wMonth, date.wDay
    )))
}
#[cfg(not(feature = "fixture"))]
fn root() -> Option<PathBuf> {
    use std::env;
    let home = env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .or_else(|| env::var_os("USERPROFILE").map(|p| PathBuf::from(p).join(".codex")))?;
    home.is_absolute().then(|| home.join("sessions"))
}
#[cfg(feature = "fixture")]
fn root() -> Option<PathBuf> {
    Some(PathBuf::from("sessions"))
}

fn resolve(root: &Path, id: &str) -> Option<PathBuf> {
    let day = day(id)?;
    let suffix = format!("-{id}.jsonl");
    let mut path = None;
    // UUIDv7 timestamps are UTC. Rollout directories use the local day.
    for d in [day, day.saturating_sub(1), day + 1] {
        let Some(folder) = folder(root, d) else {
            continue;
        };
        let Ok(entries) = fs::read_dir(folder) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(s) = name.to_str() else { continue };
            if s.starts_with("rollout-")
                && s.ends_with(&suffix)
                && entry.file_type().ok()?.is_file()
            {
                if path.is_some() {
                    return None;
                }
                path = Some(entry.path());
            }
        }
    }
    path
}

#[derive(Clone, Copy, Default, PartialEq)]
struct Tokens {
    input: u64,
    cached: u64,
    output: u64,
}
impl Tokens {
    fn parse(data: &V) -> Option<Self> {
        let t = Self {
            input: data["input_tokens"].as_u64()?,
            cached: data["cached_input_tokens"].as_u64().unwrap_or(0),
            output: data["output_tokens"].as_u64()?,
        };
        (t.cached <= t.input && t.input.checked_add(t.output)? == data["total_tokens"].as_u64()?)
            .then_some(t)
    }
    fn delta(self, prev: Self) -> Option<Self> {
        let t = Self {
            input: self.input.checked_sub(prev.input)?,
            cached: self.cached.checked_sub(prev.cached)?,
            output: self.output.checked_sub(prev.output)?,
        };
        (t.cached <= t.input).then_some(t)
    }
    fn total(self) -> u64 {
        self.input + self.output
    }
    fn cost(self, r: [f64; 3]) -> f64 {
        ((self.input - self.cached) as f64 * r[0]
            + self.cached as f64 * r[1]
            + self.output as f64 * r[2])
            / 1_000_000.
    }
}

// Standard text rates per million tokens, [uncached input, cached input, output].
// https://developers.openai.com/api/docs/pricing/
// https://help.openai.com/en/articles/12642688
// Estimates only. Never assume a flat conversion between USD and plan credits.
#[derive(Clone, Copy)]
struct Rate {
    usd: [f64; 3],
    credits: Option<[f64; 3]>,
}
fn rate(model: &str) -> Option<Rate> {
    let (usd, credits) = match model {
        "gpt-6.3-astra" | "gpt-6.2-astra" => ([8., 0.4, 40.], Some([200., 10., 1000.])),
        "gpt-6-astra" => ([10., 1., 50.], Some([250., 25., 1250.])),
        "gpt-6.2-sol" | "gpt-6.1-sol" => ([2., 0.1, 10.], Some([50., 2.5, 250.])),
        "gpt-6-sol" => ([2., 0.2, 10.], Some([50., 5., 250.])),
        "gpt-6.1-terra" => ([1., 0.05, 5.], Some([25., 1.25, 125.])),
        "gpt-6-luna" => ([0.1, 0.01, 0.5], Some([2.5, 0.25, 12.5])),
        "gpt-5.6-sol" => ([5., 0.5, 30.], Some([125., 12.5, 750.])),
        "gpt-5.6-terra" => ([2., 0.2, 12.], Some([50., 5., 300.])),
        "gpt-5.6-luna" => ([0.2, 0.02, 1.2], Some([5., 0.5, 30.])),
        "gpt-5.5" => ([5., 0.5, 30.], None),
        "gpt-5.4" => ([2.5, 0.25, 15.], None),
        "gpt-5.3-codex" | "gpt-5.2" => ([1.75, 0.175, 14.], Some([43.75, 4.375, 350.])),
        _ => return None,
    };
    Some(Rate { usd, credits })
}
#[derive(Default)]
struct Estimate {
    usd: f64,
    credits: f64,
    unknown: bool,
    no_credits: bool,
    has_data: bool,
}
impl Estimate {
    fn add(&mut self, delta: Tokens, rate: Option<Rate>) {
        if delta.total() == 0 {
            return;
        }
        self.has_data = true;
        let Some(rate) = rate else {
            self.unknown = true;
            return;
        };
        let mut usd = rate.usd;
        if delta.input > 272_000 {
            usd[0] *= 2.;
            usd[1] *= 2.;
            usd[2] *= 1.5;
        }
        self.usd += delta.cost(usd);
        if let Some(r) = rate.credits {
            self.credits += delta.cost(r)
        } else {
            self.no_credits = true
        }
    }
    fn value(&self) -> V {
        if !self.has_data || self.unknown {
            return V::Null;
        }
        json!({"usd":self.usd,"credits":(!self.no_credits).then_some(self.credits)})
    }
}
type Context = (u64, u64); // used tokens and capacity at the time of the sample
#[derive(Default)]
struct Stats {
    total: Tokens,
    records: bool,
    context: Option<Context>,
    // One numeric pair per durable compaction, never the summary or chat text.
    compactions: Vec<(Option<Context>, Option<Context>)>,
    price: Option<Rate>,
    turn: String,
    all: Estimate,
    recent: Estimate,
}
impl Stats {
    fn begin(&mut self, p: &V) {
        let Some(id) = p["turn_id"].as_str() else {
            return;
        };
        if self.turn != id {
            self.turn = id.to_owned();
            self.recent = Estimate::default();
            self.price = None;
        }
    }
    fn compact(&mut self) {
        self.compactions.push((self.context.take(), None));
    }
    // Large compactions can contain hundreds of KiB of replacement history.
    // Only inspect the envelope before the payload, never nested message text.
    fn compact_header(line: &[u8]) -> bool {
        let head = String::from_utf8_lossy(&line[..line.len().min(256)]);
        let Some((prefix, _)) = head.split_once("\"payload\"") else {
            return false;
        };
        prefix
            .split_once("\"type\"")
            .and_then(|(_, rest)| rest.trim_start().strip_prefix(':'))
            .is_some_and(|v| v.trim_start().starts_with("\"compacted\""))
    }
    fn record_line(&mut self, line: &[u8], id: &str) -> io::Result<()> {
        let head = String::from_utf8_lossy(&line[..line.len().min(256)]);
        if head.contains("\"compacted\"") && Self::compact_header(line) {
            self.compact();
            return Ok(());
        }
        if ![
            "\"token_usage_record\"",
            "\"thread_token_usage\"",
            "\"token_count\"",
            "\"turn_context\"",
            "\"task_started\"",
            "\"compacted\"",
            "\"session_meta\"",
        ]
        .iter()
        .any(|key| head.contains(key))
        {
            return Ok(());
        }
        let Ok(row) = serde_json::from_slice::<V>(line) else {
            return Ok(());
        };
        if row["type"] == "session_meta"
            || (row["type"] == "token_usage_record" && row["payload"]["thread_id"] != id)
        {
            return Err(io::ErrorKind::InvalidData.into());
        }
        self.record(&row);
        Ok(())
    }
    fn record(&mut self, v: &V) {
        let p = &v["payload"];
        match (v["type"].as_str(), p["type"].as_str()) {
            (Some("turn_context"), _) => {
                self.begin(p);
                self.price = p["model"].as_str().and_then(rate);
            }
            (Some("compacted"), _) => self.compact(),
            (Some("event_msg"), Some("task_started")) => self.begin(p),
            // Per-response records include usage omitted from context snapshots.
            // Once present, only these records drive cost and token totals.
            (Some("token_usage_record"), _) => {
                let Some(total) = Tokens::parse(&p["thread_token_usage"]) else {
                    return;
                };
                let Some(delta) = total.delta(self.total) else {
                    return;
                };
                self.records = true;
                if delta.total() == 0 {
                    return;
                }
                self.begin(p);
                self.total = total;
                let price = p["model"].as_str().and_then(rate);
                if Tokens::parse(&p["usage"]) != Some(delta) {
                    // A gap may cover several models. Do not price it as a single call.
                    self.all.unknown = true;
                    self.recent.unknown = true;
                }
                self.all.add(delta, price);
                self.recent.add(delta, price);
            }
            (Some("event_msg"), Some("token_count")) => {
                let i = &p["info"];
                let Some(total) = Tokens::parse(&i["total_token_usage"]) else {
                    return;
                };
                self.context = i["last_token_usage"]["total_tokens"]
                    .as_u64()
                    .zip(i["model_context_window"].as_u64())
                    .filter(|(_, max)| *max > 0);
                // Compaction can change the active context without changing
                // cumulative billing. Pair only the first valid post-event sample.
                if let Some((_, after)) = self.compactions.last_mut()
                    && after.is_none()
                {
                    *after = self.context;
                }
                if self.records {
                    return;
                }
                let Some(delta) = total.delta(self.total) else {
                    return;
                };
                self.total = total;
                self.all.add(delta, self.price);
                self.recent.add(delta, self.price);
            }
            _ => {}
        }
    }
    fn view(&self) -> V {
        if self.total.total() == 0 {
            return V::Null;
        }
        json!({"context":self.context,"compactions":self.compactions,"tokens":self.total.total(),"input":self.total.input,
            "cached":self.total.cached,"output":self.total.output,"all":self.all.value(),"turn":self.recent.value()})
    }
}

// Read complete lines only. Stream past oversized content and skip message
// bodies before JSON decoding. A partial append is retried at the next tick.
#[derive(Default)]
struct Rollout {
    offset: u64,
    created: u64,
    modified: u64,
    stats: Stats,
    preview: Option<V>,
}
impl Rollout {
    // Only after validating the header, read the newest complete snapshot.
    // Never expose costs from a partial history, even when the tail is priced.
    fn tail(path: &Path, id: &str, size: u64) -> io::Result<V> {
        let mut file = File::open(path)?;
        let start = size.saturating_sub(512 * 1024);
        file.seek(SeekFrom::Start(start))?;
        let mut lines = BufReader::new(file.take(size - start));
        lines.skip_until(b'\n')?;
        let mut line = Vec::new();
        let mut stats = Stats::default();
        loop {
            line.clear();
            lines.read_until(b'\n', &mut line)?;
            if line.last() != Some(&b'\n') {
                break;
            }
            stats.record_line(&line, id)?;
        }
        let mut value = stats.view();
        if value.is_object() {
            value["pending"] = V::Bool(true);
            value["compactions"] = V::Null;
            value["all"] = V::Null;
            value["turn"] = V::Null;
        }
        Ok(value)
    }
    fn read(&mut self, path: &Path, id: &str) -> io::Result<V> {
        let meta = path.symlink_metadata()?;
        if !meta.is_file() || meta.file_type().is_symlink() {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let size = meta.len();
        if self.created != meta.creation_time()
            || size < self.offset
            || (size == self.offset && self.modified != meta.last_write_time())
        {
            *self = Self {
                created: meta.creation_time(),
                ..Self::default()
            };
        }
        self.modified = meta.last_write_time();
        if size == self.offset {
            return Ok(self.stats.view());
        }
        let mut f = File::open(path)?;
        f.seek(SeekFrom::Start(self.offset))?;
        let mut reader = BufReader::with_capacity(64 * 1024, f.take(size - self.offset));
        let mut line = Vec::new();
        let start = self.offset;
        let timer = Instant::now();
        loop {
            line.clear();
            let bytes = reader
                .by_ref()
                .take(128 * 1024)
                .read_until(b'\n', &mut line)?;
            if bytes == 0 {
                break;
            }
            if line.last() != Some(&b'\n') {
                if bytes < 128 * 1024 {
                    break;
                }
                if self.offset == 0 {
                    return Err(io::ErrorKind::InvalidData.into());
                }
                // skip_until returns a byte count even at EOF. A writer may
                // still be appending, so require the newline before committing.
                let mut length = bytes as u64;
                loop {
                    let chunk = reader.fill_buf()?;
                    if chunk.is_empty() {
                        return Ok(self.stats.view());
                    }
                    let end = chunk.iter().position(|&b| b == b'\n');
                    let consumed = end.map_or(chunk.len(), |i| i + 1);
                    reader.consume(consumed);
                    length += consumed as u64;
                    if end.is_some() {
                        break;
                    }
                }
                if Stats::compact_header(&line) {
                    self.stats.compact();
                }
                self.offset += length;
            } else {
                if self.offset == 0 {
                    let row = serde_json::from_slice::<V>(&line).unwrap_or_default();
                    if row["type"] != "session_meta" || row["payload"]["id"] != id {
                        return Err(io::ErrorKind::InvalidData.into());
                    }
                } else {
                    self.stats.record_line(&line, id)?;
                }
                self.offset += bytes as u64;
            }
            // Bound work per heartbeat even for large, image-heavy histories.
            if self.offset < size
                && (self.offset - start >= 64 * 1024 * 1024
                    || timer.elapsed() > Duration::from_millis(75))
            {
                if self.preview.is_none() {
                    self.preview = Some(Self::tail(path, id, size)?);
                }
                return Ok(self.preview.clone().unwrap_or_default());
            }
        }
        self.preview = None;
        Ok(self.stats.view())
    }
}

#[derive(Default)]
pub struct Binding {
    id: String,
    path: Option<PathBuf>,
    retry: Option<Instant>,
    file: Rollout,
}
impl Binding {
    pub fn snapshot(&mut self, key: &V) -> V {
        let Some(id) = key["id"].as_str().filter(|s| day(s).is_some()) else {
            if !self.id.is_empty() {
                *self = Self::default();
            }
            return V::Null;
        };
        let Some(epoch) = key["epoch"].as_u64() else {
            return V::Null;
        };
        if self.id != id {
            *self = Self {
                id: id.into(),
                ..Self::default()
            };
        }
        if self.path.is_none() && self.retry.is_none_or(|t| Instant::now() >= t) {
            self.path = root().and_then(|r| resolve(&r, id));
            self.retry = Some(Instant::now() + Duration::from_secs(3));
        }
        let Some(path) = &self.path else {
            return V::Null;
        };
        match self.file.read(path, id) {
            Ok(stats) => json!({"id":id,"epoch":epoch,"stats":stats}),
            Err(_) => {
                self.path = None;
                self.file = Rollout::default();
                self.retry = Some(Instant::now() + Duration::from_secs(3));
                V::Null
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample(input: u64, cached: u64, output: u64, context: u64) -> V {
        json!({"type":"event_msg","payload":{"type":"token_count","info":{
            "last_token_usage":{"total_tokens":context},"model_context_window":100000,
            "total_token_usage":{"input_tokens":input,"cached_input_tokens":cached,"output_tokens":output,
            "reasoning_output_tokens":5,"total_tokens":input+output}
        }}})
    }
    fn turn(id: &str, model: &str) -> V {
        json!({"type":"turn_context","payload":{"turn_id":id,"model":model}})
    }
    #[test]
    fn prices_each_turn_once_and_keeps_totals_across_compaction() {
        let mut s = Stats::default();
        s.record(&turn("1", "gpt-6.3-astra"));
        let a = sample(100000, 50000, 10000, 34000);
        s.record(&a);
        s.record(&a);
        assert_eq!(s.view()["tokens"], 110000);
        assert!((s.all.usd - 0.82).abs() < 1e-9);
        assert_eq!(s.view()["all"]["credits"], 20.5);
        s.record(&json!({"type":"compacted"}));
        assert!(s.view()["context"].is_null());
        s.record(&turn("2", "gpt-6.2-sol"));
        s.record(&a);
        assert!(s.view()["turn"].is_null());
        s.record(&sample(200000, 50000, 20000, 14000));
        assert_eq!(s.view()["context"], json!([14000, 100000]));
        assert!((s.all.usd - 1.12).abs() < 1e-9);
        assert!((s.recent.usd - 0.30).abs() < 1e-9);
        s.record(&turn("3", "unknown-model"));
        s.record(&sample(210000, 50000, 30000, 24000));
        assert!(s.view()["all"].is_null());
        assert_eq!(s.view()["tokens"], 240000);
    }

    #[test]
    fn prefers_per_response_cost_and_keeps_context_separate() {
        let mut stats = Stats::default();
        let a = sample(100000, 50000, 10000, 34000);
        let first = &a["payload"]["info"]["total_token_usage"];
        let mut rec = json!({"type":"token_usage_record","payload":{"model":"gpt-6.3-astra","turn_id":"a","thread_id":"first","usage":first,"thread_token_usage":first}});
        let bytes = serde_json::to_vec(&rec).unwrap();
        assert!(stats.record_line(&bytes, "other").is_err());
        stats.record_line(&bytes, "first").unwrap();
        stats.record(&a);
        stats.record(&rec);
        assert_eq!(stats.view()["tokens"], 110000);
        rec["payload"]["model"] = json!("gpt-6.2-sol");
        rec["payload"]["turn_id"] = json!("b");
        rec["payload"]["thread_token_usage"] =
            sample(200000, 100000, 20000, 30000)["payload"]["info"]["total_token_usage"].take();
        stats.record(&rec);
        stats.record(&sample(180000, 90000, 15000, 26000));
        let v = stats.view();
        assert_eq!(v["tokens"], 220000);
        assert_eq!(v["context"], json!([26000, 100000]));
        assert!((stats.recent.usd - 0.205).abs() < 1e-9);
        assert!((stats.all.usd - 1.025).abs() < 1e-9);
    }

    #[test]
    fn validates_uuid_and_reads_only_complete_appends() {
        use std::io::Write;
        let id = "01a2814c-7000-7000-8000-000000000123";
        assert!(day("../bad").is_none());
        assert_eq!(
            folder(Path::new("test"), day(id).unwrap()).unwrap(),
            Path::new("test/2026/12/17")
        );
        let path = std::env::temp_dir().join(format!(
            "gptbubble-rollout-{}-{}.tmp",
            std::process::id(),
            crate::os::now()
        ));
        let mut file = File::create_new(&path).unwrap();
        writeln!(
            file,
            "{}",
            json!({"type":"session_meta","payload":{"id":id}})
        )
        .unwrap();
        writeln!(file, "{}", turn("a", "gpt-6.3-astra")).unwrap();
        writeln!(file, "{}", "x".repeat(200000)).unwrap();
        writeln!(file, "{}", sample(500, 400, 10, 510)).unwrap();
        let mut cursor = Rollout::default();
        assert!(Rollout::default().read(&path, "other").is_err());
        assert_eq!(cursor.read(&path, id).unwrap()["tokens"], 510);
        let offset = cursor.offset;
        write!(file, "{}", sample(600, 500, 20, 620)).unwrap();
        assert_eq!(cursor.read(&path, id).unwrap()["tokens"], 510);
        assert_eq!(cursor.offset, offset);
        writeln!(file).unwrap();
        assert_eq!(cursor.read(&path, id).unwrap()["tokens"], 620);
        let preview = Rollout::tail(&path, id, cursor.offset).unwrap();
        assert_eq!(preview["pending"], true);
        assert_eq!(preview["context"], json!([620, 100000]));
        assert!(preview["all"].is_null());
        assert!(preview["compactions"].is_null());
        // Large summaries must be counted only once, after the newline arrives.
        let compaction = format!(
            r#"{{"ordinal":10,"type":"compacted","payload":{{"summary":"{}"}}}}"#,
            "x".repeat(300000)
        );
        write!(file, "{compaction}").unwrap();
        let offset = cursor.offset;
        assert_eq!(cursor.read(&path, id).unwrap()["compactions"], json!([]));
        assert_eq!(cursor.offset, offset);
        writeln!(file).unwrap();
        let waiting = cursor.read(&path, id).unwrap();
        assert!(waiting["context"].is_null());
        assert_eq!(waiting["compactions"], json!([[[620, 100000], null]]));
        writeln!(file, "{}", sample(600, 500, 20, 110)).unwrap();
        writeln!(file, "{}", sample(630, 510, 25, 145)).unwrap();
        let result = cursor.read(&path, id).unwrap();
        assert_eq!(result["context"], json!([145, 100000]));
        assert_eq!(
            result["compactions"],
            json!([[[620, 100000], [110, 100000]]])
        );
        assert_eq!(cursor.read(&path, id).unwrap(), result);
        assert!(!Stats::compact_header(
            br#"{"type":"response_item","payload":{"type":"compacted"}}"#
        ));
        file.set_len(0).unwrap();
        assert!(cursor.read(&path, id).unwrap().is_null());
        assert!(cursor.stats.compactions.is_empty());
        drop(file);
        fs::remove_file(path).unwrap();
    }

    #[test]
    #[cfg(not(feature = "fixture"))]
    #[ignore = "requires CODEX_THREAD_ID pointing at a local rollout with usage"]
    fn current_rollout() {
        let id = std::env::var("CODEX_THREAD_ID").unwrap();
        let mut binding = Binding::default();
        let key = json!({"id":id,"epoch":1});
        let start = Instant::now();
        for _pass in 0..64 {
            let result = binding.snapshot(&key);
            let data = &result["stats"];
            if data["pending"] == true && _pass == 0 {
                println!(
                    "preview in {:?}, context={}",
                    start.elapsed(),
                    data["context"].is_array()
                );
            }
            if data.is_null() || data["pending"] == true {
                continue;
            }
            assert_eq!(result["id"], key["id"]);
            assert!(data["context"].is_array());
            assert!(data["tokens"].as_u64().unwrap() > 0);
            let items = data["compactions"].as_array().unwrap();
            let pairs = items
                .iter()
                .filter(|c| c[0].is_array() && c[1].is_array())
                .count();
            println!("compactions={}, paired={pairs}", items.len());
            println!(
                "first scan {:?}, context present, session priced={}, turn priced={}",
                start.elapsed(),
                !data["all"].is_null(),
                !data["turn"].is_null()
            );
            assert!(binding.snapshot(&V::Null).is_null());
            assert!(binding.file.stats.view().is_null());
            return;
        }
        panic!("usage unavailable");
    }
}
