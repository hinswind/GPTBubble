use crate::Msg;
use serde_json::{Value as V, json};
use std::{
    env,
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{Child, ChildStdout},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver, Sender},
    },
    thread,
    time::{Duration, Instant},
};

pub fn runtime() -> Option<(PathBuf, Option<PathBuf>)> {
    let paths = env::var_os("PATH")?;
    for dir in env::split_paths(&paths).filter(|p| p.is_absolute()) {
        if !dir.join("codex.cmd").is_file() {
            continue;
        }
        let root = dir.join("node_modules/@openai/codex");
        if !root.join("bin/codex.js").is_file() {
            continue;
        }
        for pkg in [
            root.join("node_modules/@openai/codex-win32-x64"),
            dir.join("node_modules/@openai/codex-win32-x64"),
            root.clone(),
        ] {
            for name in ["bin/codex.exe", "codex.exe"] {
                let exe = pkg.join("vendor/x86_64-pc-windows-msvc").join(name);
                if exe.is_file() {
                    return Some((exe, Some(root)));
                }
            }
        }
    }
    env::split_paths(&paths)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("codex.exe"))
        .find(|p| p.is_file())
        .map(|p| (p, None))
}

#[derive(Default)]
pub struct Control {
    pub stop: AtomicBool,
    pub refresh: AtomicBool,
}
impl Control {
    pub fn stopped(&self) -> bool {
        self.stop.load(Ordering::Relaxed)
    }
}
struct Server(Child);
impl Drop for Server {
    fn drop(&mut self) {
        drop(self.0.stdin.take());
        for _ in 0..20 {
            if let Ok(Some(_)) = self.0.try_wait() {
                return;
            }
            thread::sleep(Duration::from_millis(25));
        }
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn lines(out: ChildStdout) -> Receiver<V> {
    let (tx, rx) = mpsc::sync_channel(32);
    thread::spawn(move || {
        let mut out = BufReader::new(out);
        let mut buf = Vec::new();
        loop {
            use std::io::Read;
            buf.clear();
            if out
                .by_ref()
                .take(2_000_001)
                .read_until(b'\n', &mut buf)
                .unwrap_or(0)
                == 0
                || buf.len() > 2_000_000
            {
                return;
            }
            if let Ok(v) = serde_json::from_slice(&buf)
                && tx.send(v).is_err()
            {
                return;
            }
        }
    });
    rx
}
// Only this short-lived child opts out of plugin discovery. Never change
// the desktop's environment or the user's CLI configuration.
#[cfg(not(feature = "fixture"))]
fn cli_once(control: &Control) -> Option<V> {
    use std::{
        os::windows::process::CommandExt,
        process::{Command, Stdio},
    };
    if control.stopped() {
        return None;
    }
    let (exe, package) = runtime()?;
    let mut cmd = Command::new(exe);
    if let Some(pkg) = package {
        cmd.env("CODEX_MANAGED_PACKAGE_ROOT", pkg)
            .env("CODEX_MANAGED_BY_NPM", "1")
            .env_remove("CODEX_MANAGED_BY_BUN")
            .env_remove("CODEX_MANAGED_BY_PNPM");
    }
    let mut server = Server(
        cmd.args([
            "app-server",
            "--listen",
            "stdio://",
            "--disable",
            "remote_plugin",
            "--disable",
            "plugins",
            "--disable",
            "apps",
        ])
        .creation_flags(0x08000000)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?,
    );
    let output = lines(server.0.stdout.take()?);
    let input = server.0.stdin.as_mut()?;
    writeln!(input,"{}",json!({"id":1,"method":"initialize","params":{"clientInfo":{"name":"codex_usage_overlay","title":"Codex Usage Overlay","version":"0.2.0"}}})).ok()?;
    writeln!(input, "{}", json!({"method":"initialized","params":{}})).ok()?;
    writeln!(
        input,
        "{}",
        json!({"id":2,"method":"account/rateLimits/read"})
    )
    .ok()?;
    input.flush().ok()?;
    let deadline = Instant::now() + Duration::from_secs(12);
    while !control.stopped() && Instant::now() < deadline {
        match output.recv_timeout(Duration::from_millis(200)) {
            Ok(v) if v["id"] == 2 => return view(&v["result"]),
            Err(mpsc::RecvTimeoutError::Disconnected) => return None,
            _ => {}
        }
    }
    None
}

#[cfg(feature = "fixture")]
fn cli_once(_: &Control) -> Option<V> {
    let mut log = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open("queries")
        .ok()?;
    writeln!(log, "cli").ok()?;
    Some(
        json!({"windows":[{"minutes":300,"left":93,"reset":2000000000},{"minutes":10080,"left":63,"reset":2000001000}],"available":"62,101","balance":null,"count":2,"expires":[2000000000,2000001000]}),
    )
}

// Keep at most one filtered snapshot, scoped to this desktop attachment.
// CLI and desktop may use different accounts. Never replace the desktop
// percentages, balance or count with values from the supplemental query.
#[derive(Default)]
struct Reader {
    details: Option<(Instant, V)>,
    retry: Option<Instant>,
}
fn compatible(a: &V, b: &V) -> bool {
    let (Some(x), Some(y)) = (a["windows"].as_array(), b["windows"].as_array()) else {
        return false;
    };
    a["count"] == b["count"]
        && a["available"] == b["available"]
        && !x.is_empty()
        && x.len() == y.len()
        && x.iter().zip(y).all(|(i, j)| {
            i["minutes"] == j["minutes"]
                && i["reset"].as_i64().is_some_and(|t| t > 0)
                && i["reset"] == j["reset"]
        })
}
fn complete(v: &V, now: i64) -> bool {
    v["expires"].as_array().is_some_and(|times| {
        Some(times.len() as u64) == v["count"].as_u64()
            && times
                .iter()
                .all(|t| t.as_i64().is_some_and(|sec| sec > now))
    })
}
impl Reader {
    fn read(
        &mut self,
        desktop: Option<V>,
        fetch: impl FnOnce() -> Option<V>,
    ) -> (Option<V>, &'static str) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs() as i64;
        let Some(mut data) = desktop else {
            let value = fetch();
            if let Some(v) = &value {
                self.details = Some((Instant::now(), v.clone()));
            }
            return (value, "临时 CLI");
        };
        if complete(&data, now) {
            self.details = None;
            self.retry = None;
            return (Some(data), "Codex 页面");
        }
        if let Some((age, previous)) = &self.details
            && age.elapsed() < Duration::from_secs(3600)
            && compatible(&data, previous)
            && complete(previous, now)
        {
            data["expires"] = previous["expires"].clone();
            return (Some(data), "Codex 页面 + 到期缓存");
        }
        self.details = None;
        if self.retry.is_some_and(|when| Instant::now() < when) {
            return (Some(data), "Codex 页面（明细待重试）");
        }
        if let Some(extra) = fetch()
            && compatible(&data, &extra)
            && complete(&extra, now)
        {
            data["expires"] = extra["expires"].clone();
            self.details = Some((Instant::now(), extra));
            self.retry = None;
            return (Some(data), "Codex 页面 + 临时补查到期日");
        }
        self.retry = Some(Instant::now() + Duration::from_secs(300));
        (Some(data), "Codex 页面（明细待重试）")
    }
}

fn desktop(owner: crate::Root, policy: &crate::page::Policy) -> Option<V> {
    let raw = crate::page::usage(owner, policy)?;
    raw["rateLimitResetCredits"]["availableCount"].as_u64()?;
    view(&raw)
}
pub fn run(
    owner: crate::Root,
    policy: crate::page::Policy,
    control: Arc<Control>,
    tx: Sender<Msg>,
) {
    let mut reader = Reader::default();
    let mut source = "";
    while !control.stopped() {
        let (value, mode) = reader.read(desktop(owner, &policy), || cli_once(&control));
        if control.stopped() {
            break;
        }
        let success = value.is_some();
        let mode = if success { mode } else { "暂不可用" };
        if source != mode {
            crate::log(&format!("额度来源为 {mode}"), false);
            source = mode;
        }
        if tx.send(Msg::Data(value)).is_err() {
            break;
        }
        let start = Instant::now();
        let interval = Duration::from_secs(if success { 60 } else { 15 });
        while !control.stopped() && start.elapsed() < interval {
            if start.elapsed() >= Duration::from_secs(1)
                && control.refresh.swap(false, Ordering::Relaxed)
            {
                break;
            }
            thread::sleep(Duration::from_millis(200));
        }
    }
}
fn credits(v: &V) -> Option<String> {
    let raw = match v {
        V::String(s) => s.trim().to_owned(),
        V::Number(n) => n.to_string(),
        _ => return None,
    };
    let mut parts = raw.split('.');
    let whole = parts.next()?;
    if whole.is_empty() || !whole.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let mut n = whole.parse::<u128>().ok()?;
    if let Some(frac) = parts.next() {
        if parts.next().is_some() || frac.is_empty() || !frac.bytes().all(|c| c.is_ascii_digit()) {
            return None;
        }
        if frac.as_bytes()[0] >= b'5' {
            n = n.checked_add(1)?
        }
    }
    let mut s = n.to_string();
    for i in (1..s.len()).rev().step_by(3) {
        if i > 2 {
            s.insert(i - 2, ',')
        }
    }
    Some(s)
}
pub fn view(data: &V) -> Option<V> {
    let bucket = data["rateLimitsByLimitId"]
        .get("codex")
        .filter(|v| !v.is_null())
        .unwrap_or(&data["rateLimits"]);
    let windows:Vec<_>=["primary","secondary"].iter().filter_map(|&k|{
        let w=&bucket[k];
        let left=(100.0-w["usedPercent"].as_f64()?).clamp(0.0,100.0);
        Some(json!({"minutes":w["windowDurationMins"].as_u64().unwrap_or(0), "left":left, "reset":w["resetsAt"].as_i64().unwrap_or(0)}))
    }).collect();
    if windows.is_empty() {
        return None;
    }
    let c = &bucket["credits"];
    let unlimited = c["unlimited"] == true;
    let balance = credits(&c["balance"]);
    let available = if unlimited {
        Some("不限量".into())
    } else {
        balance.clone()
    };
    let compact = if !unlimited && windows.iter().any(|w| w["left"].as_f64() == Some(0.0)) {
        balance
    } else {
        None
    };
    let r = &data["rateLimitResetCredits"];
    let mut expires: Vec<_> = r["credits"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|v| v["status"].is_null() || v["status"] == "available")
        .filter_map(|v| v["expiresAt"].as_i64())
        .collect();
    expires.sort_unstable();
    Some(
        json!({"windows":windows,"available":available,"balance":compact,"expires":expires,"count":r["availableCount"].as_u64().unwrap_or(0)}),
    )
}
#[test]
#[cfg(not(feature = "fixture"))]
#[ignore = "requires a single running enhanced desktop and local CLI login"]
fn live_desktop_usage() {
    let _com = crate::os::Com::start().unwrap();
    let roots = crate::os::roots().unwrap();
    let [owner] = roots.as_slice() else {
        panic!("expected one desktop")
    };
    assert!(owner.active() && owner.kind == crate::os::ENHANCED && owner.owns());
    let mut reader = Reader::default();
    for index in 0..2 {
        let start = Instant::now();
        let data = desktop(*owner, &crate::page::Policy {}).expect("no desktop quota");
        let mut called = false;
        let (v, mode) = reader.read(Some(data), || {
            called = true;
            cli_once(&Control::default())
        });
        let v = v.unwrap();
        let expiry = v["expires"].as_array().unwrap().len() as u64 == v["count"].as_u64().unwrap();
        println!(
            "read={index} mode={mode} elapsed={:?} balance={} expiry={} cli={called}",
            start.elapsed(),
            v["available"].is_string(),
            expiry
        );
        assert!(expiry && (index == 0 || !called));
    }
}

#[test]
fn expiry_cache_is_bounded_and_invalidated() {
    let mut reader = Reader::default();
    let mut data = json!({"count":1,"available":"60","windows":[{"minutes":300,"reset":4000000000_u64,"left":75}],"expires":[]});
    let mut full = data.clone();
    full["expires"] = json!([4000000000_u64]);
    let first = reader
        .read(Some(data.clone()), || Some(full.clone()))
        .0
        .unwrap();
    assert_eq!(first, full);
    data["windows"][0]["left"] = json!(70);
    for _ in 0..500 {
        let next = reader
            .read(Some(data.clone()), || panic!("redundant process"))
            .0
            .unwrap();
        assert_eq!(next["windows"][0]["left"], 70);
        assert_eq!(next["expires"], full["expires"]);
    }
    for key in ["count", "available"] {
        let mut other = data.clone();
        other[key] = json!(2);
        assert!(!compatible(&other, &full));
    }
    assert!(!complete(&full, 4_000_000_000));
    data["windows"][0]["reset"] = json!(123);
    let mismatch = reader.read(Some(data.clone()), || Some(full)).0.unwrap();
    assert_eq!(mismatch, data);
    assert!(reader.details.is_none());
    assert_eq!(
        reader
            .read(Some(data.clone()), || panic!("retry too soon"))
            .0,
        Some(data)
    );
}

#[test]
fn fallback_and_recovery() {
    let mut reader = Reader::default();
    let mut snapshot = json!({"count":1,"available":"100","windows":[{"minutes":300,"reset":4000000000_u64}],"expires":[4000000000_u64]});
    assert!(reader.read(None, || None).0.is_none());
    assert_eq!(
        reader.read(None, || Some(snapshot.clone())).0,
        Some(snapshot.clone())
    );
    snapshot["expires"] = json!([]);
    let restored = reader
        .read(Some(snapshot.clone()), || panic!("extra query"))
        .0
        .unwrap();
    assert_eq!(restored["expires"], json!([4000000000_u64]));
    snapshot["count"] = json!(0);
    assert_eq!(
        reader
            .read(Some(snapshot.clone()), || panic!("no detail needed"))
            .0,
        Some(snapshot)
    );
    assert!(reader.details.is_none());
}

#[test]
fn filtered_balance() {
    let v=view(&json!({"rateLimits":{"credits":{"balance":"62100.988"},"primary":{"usedPercent":100}},"rateLimitResetCredits":{"credits":[{"id":"secret","expiresAt":22},{"status":"used","expiresAt":12}]}})).unwrap();
    assert_eq!(v["balance"], "62,101");
    assert_eq!(v["expires"], json!([22]));
    assert!(!v.to_string().contains("secret"));
    assert_eq!(credits(&json!("1234567.5")).unwrap(), "1,234,568");
    assert!(view(&json!({"rateLimits":{"primary":{"usedPercent":null}}})).is_none());
}
