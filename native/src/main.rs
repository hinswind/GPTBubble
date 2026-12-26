#![windows_subsystem = "windows"]
#![cfg_attr(feature = "fixture", allow(dead_code))]
mod feed;
mod monitor;
mod os;
mod page;
mod session;
#[cfg(not(feature = "fixture"))]
mod watch;
use os::{Handle, Root, wide};
use serde_json::{Value as V, json};
#[cfg(not(feature = "fixture"))]
use std::path::PathBuf;
use std::{
    fs,
    path::Path,
    sync::{Arc, atomic::Ordering, mpsc},
    thread,
    time::{Duration, Instant},
};

enum Msg {
    Data(Option<V>),
    Page(page::Status, bool),
}
unsafe extern "C" {
    fn bubble_data(
        credits: *const u16,
        balance: *const u16,
        count: i32,
        times: *const i64,
        n: usize,
        error: bool,
    );
    fn bubble_row(label: *const u16, left: i32, reset_at: i64, minutes: u32);
    fn bubble_refresh();
    fn bubble_create(pid: u32) -> bool;
    fn bubble_pump(show: bool) -> i32;
    fn bubble_destroy();
    #[cfg(feature = "fixture")]
    fn fixture_paint() -> bool;
}
fn label(m: u64) -> String {
    match m {
        10000.. => "每周".into(),
        1440.. => format!("每{}天", (m + 720) / 1440),
        60.. => format!("每{}小时", (m + 30) / 60),
        1.. => format!("每{m}分钟"),
        _ => "限额".into(),
    }
}
struct Bubble {
    _lease: Handle,
}
impl Drop for Bubble {
    fn drop(&mut self) {
        unsafe { bubble_destroy() }
    }
}
impl Bubble {
    fn open(owner: Root, view: &V) -> Option<Self> {
        let key = if cfg!(feature = "fixture") {
            format!("GPTBubbleFixture{}", owner.pid)
        } else {
            "CodexUsageOverlay".into()
        };
        let lease = Handle::lock(&key)?;
        if !unsafe { bubble_create(owner.pid) } {
            return None;
        }
        let b = Self { _lease: lease };
        b.set(view);
        Some(b)
    }
    fn set(&self, v: &V) {
        let expires: Vec<_> = v["expires"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(V::as_i64)
            .collect();
        unsafe {
            bubble_data(
                wide(v["available"].as_str().unwrap_or("")).as_ptr(),
                wide(v["balance"].as_str().unwrap_or("")).as_ptr(),
                v["count"].as_u64().unwrap_or(0).min(i32::MAX as u64) as i32,
                expires.as_ptr(),
                expires.len(),
                v["error"] == true,
            );
            for w in v["windows"].as_array().into_iter().flatten() {
                bubble_row(
                    wide(label(w["minutes"].as_u64().unwrap_or_default())).as_ptr(),
                    w["left"].as_f64().unwrap_or_default().round() as i32,
                    w["reset"].as_i64().unwrap_or_default(),
                    w["minutes"]
                        .as_u64()
                        .and_then(|v| u32::try_from(v).ok())
                        .unwrap_or_default(),
                );
            }
            bubble_refresh();
        }
    }
}
#[cfg(not(feature = "fixture"))]
fn state_dir() -> PathBuf {
    std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_default()
        .join("GPTBubble")
}
#[cfg(not(feature = "fixture"))]
fn log(message: &str, status: bool) {
    use std::io::Write;
    let dir = state_dir();
    if !dir.is_absolute() || fs::create_dir_all(&dir).is_err() {
        return;
    }
    let file = dir.join("GPTBubble.log");
    let mut t = unsafe { std::mem::zeroed() };
    unsafe { windows_sys::Win32::System::SystemInformation::GetLocalTime(&mut t) };
    let line = format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02} [Native] {message}",
        t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond
    );
    if file.metadata().is_ok_and(|m| m.len() > 1024 * 1024) {
        let _ = fs::rename(&file, dir.join("GPTBubble.log.1"));
    }
    if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(&file) {
        let _ = writeln!(f, "{line}");
    }
    if status {
        let _ = fs::write(dir.join("page-status.txt"), line);
    }
}
#[cfg(feature = "fixture")]
fn log(message: &str, _: bool) {
    println!("{message}")
}
fn report(message: &str) {
    log(message, true)
}

fn source(dir: &Path) -> Option<String> {
    fs::read_to_string(dir.join("quota-bar.mjs"))
        .ok()
        .filter(|s| s.contains("export function installQuotaBar("))
}
#[derive(PartialEq, Debug)]
enum Display {
    Inline,
    Hiding,
    Fallback,
}
fn transition(current: &Display, mounted: bool, hidden: bool, elapsed: Duration) -> Display {
    if mounted {
        Display::Inline
    } else if hidden {
        Display::Fallback
    } else if elapsed >= Duration::from_millis(4900) || *current != Display::Inline {
        Display::Hiding
    } else {
        Display::Inline
    }
}
#[test]
fn handoff_requires_confirmation() {
    use Display::*;
    assert_eq!(
        transition(&Inline, false, false, Duration::from_secs(4)),
        Inline
    );
    assert_eq!(
        transition(&Inline, false, false, Duration::from_secs(5)),
        Hiding
    );
    assert_eq!(
        transition(&Hiding, false, true, Duration::from_secs(5)),
        Fallback
    );
    assert_eq!(transition(&Fallback, true, true, Duration::ZERO), Inline);
}

#[derive(PartialEq)]
enum End {
    Reload,
    Done,
}
struct Input {
    view: V,
    version: u64,
    hidden: bool,
}
fn serve(
    dir: &Path,
    owner: Root,
    policy: page::Policy,
    mut check: impl FnMut() -> Option<End>,
) -> End {
    let (tx, rx) = mpsc::channel();
    let control = Arc::new(feed::Control::default());
    let worker = {
        let c = control.clone();
        let out = tx.clone();
        let feed_policy = policy.clone();
        thread::spawn(move || feed::run(owner, feed_policy, c, out))
    };
    // The UI thread never waits on network I/O while tracking the fallback window.
    let (send, input) = mpsc::channel::<Input>();
    let src = source(dir);
    let embedded = owner.kind == os::ENHANCED && owner.port >= 1024 && src.is_some();
    let page = if embedded {
        Some(thread::spawn(move || {
            let Some(mut pages) = page::Pages::new(owner, policy, &src.unwrap()) else {
                return;
            };
            while let Ok(i) = input.recv() {
                let s = pages.tick(&i.view, i.version, i.hidden);
                if tx.send(Msg::Page(s, i.hidden)).is_err() {
                    break;
                }
            }
        }))
    } else {
        None
    };
    let mut display = if embedded {
        Display::Inline
    } else {
        Display::Fallback
    };
    let mut overlay: Option<Bubble> = None;
    let mut view = V::Null;
    let mut version = 0;
    let mut pending = false;
    let mut sent_version = 0;
    let mut missing = Some(Instant::now());
    let mut next = Instant::now();
    let mut redraw = next;
    let mut announced = false;
    #[cfg(feature = "fixture")]
    let mut recovered = false;
    let end = loop {
        if let Some(e) = check() {
            break e;
        }
        if display == Display::Fallback {
            if overlay.is_none() && Instant::now() >= redraw {
                overlay = Bubble::open(owner, &view);
                if overlay.is_some() {
                    report("已启用 Bubble 兜底")
                }
                redraw = Instant::now() + Duration::from_secs(1);
            }
            if let Some(b) = &overlay {
                if Instant::now() >= redraw {
                    b.set(&view);
                    redraw = Instant::now() + Duration::from_secs(30)
                }
                match unsafe { bubble_pump(true) } {
                    1 => control.refresh.store(true, Ordering::Relaxed),
                    2 => break End::Done,
                    _ => {}
                }
                #[cfg(feature = "fixture")]
                if !recovered && unsafe { fixture_paint() } {
                    recovered = true;
                    let _ = fs::write("bubble", "painted");
                }
            }
        }
        if embedded && !pending && Instant::now() >= next {
            let i = Input {
                view: view.clone(),
                version,
                hidden: display != Display::Inline,
            };
            sent_version = version;
            if send.send(i).is_err() {
                break End::Done;
            }
            pending = true;
        }
        let wait = Duration::from_millis(if overlay.is_some() { 75 } else { 220 });
        let wait = if embedded && !pending {
            wait.min(next.saturating_duration_since(Instant::now()))
        } else {
            wait
        };
        match rx.recv_timeout(wait) {
            Ok(Msg::Data(data)) => {
                // Transient transport errors should not erase the last known quota.
                if data.is_none() && !view["windows"].is_null() {
                    continue;
                }
                view = data.unwrap_or_else(|| json!({"error":true}));
                version += 1;
                #[cfg(feature = "fixture")]
                if version >= 2 && !view["windows"].is_null() {
                    let _ = fs::write("updated", "yes");
                }
                if let Some(b) = &overlay {
                    b.set(&view)
                }
                next = Instant::now();
            }
            Ok(Msg::Page(status, hidden)) => {
                pending = false;
                if status.exit {
                    break End::Done;
                }
                if status.refresh {
                    control.refresh.store(true, Ordering::Relaxed)
                }
                let now = Instant::now();
                let elapsed = if status.mounted {
                    missing = None;
                    Duration::ZERO
                } else {
                    let since = missing.get_or_insert_with(|| {
                        now - Duration::from_millis(status.missing.min(1000))
                    });
                    now.duration_since(*since)
                };
                let ready = sent_version == version && !view["windows"].is_null();
                let target = transition(
                    &display,
                    status.mounted && (!hidden || ready),
                    hidden,
                    elapsed,
                );
                if target == Display::Inline {
                    // Destroy the entire external window before the next visible page tick.
                    if overlay.take().is_some() {
                        announced = false
                    }
                    redraw = now;
                    if status.mounted && !hidden && ready && !announced {
                        report("已启用内嵌额度条");
                        announced = true;
                        #[cfg(feature = "fixture")]
                        {
                            let _ =
                                fs::write(if recovered { "recovered" } else { "ready" }, "mounted");
                        }
                    }
                }
                let interval = if sent_version != version || (target == Display::Inline) == hidden {
                    0
                } else if status.mounted {
                    1000
                } else if hidden {
                    450
                } else {
                    4900_u64.saturating_sub(elapsed.as_millis() as u64).min(400)
                };
                display = target;
                next = now + Duration::from_millis(interval);
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break End::Done,
            _ => {}
        }
    };
    control.stop.store(true, Ordering::Relaxed);
    drop(overlay);
    drop(send);
    if let Some(p) = page {
        let _ = p.join();
    }
    let _ = worker.join();
    end
}

#[cfg(feature = "fixture")]
fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    assert!(args.len() == 4 && args[0] == "--fixture");
    let pid = args[1].parse().unwrap();
    let owner = Root {
        pid,
        born: unsafe { os::creation(pid) },
        port: args[2].parse().unwrap(),
        kind: os::ENHANCED,
        ..Root::empty()
    };
    let url = args[3].clone();
    assert!(
        url.strip_prefix("about:blank#bench-")
            .is_some_and(|x| !x.is_empty() && x.bytes().all(|c| c.is_ascii_hexdigit()))
    );
    assert!(owner.owns());
    let start = Instant::now();
    let _com = os::Com::start().unwrap();
    let _ = os::roots();
    let mut guard = monitor::Guard::new(os::now());
    let stop = Handle::event(&format!("GPTBubbleTestStop{pid}"), true).unwrap();
    serve(Path::new("."), owner, page::Policy { url }, || {
        guard.poll(owner, &stop);
        (!owner.active() || Path::new("stop").exists() || start.elapsed().as_secs() > 120)
            .then_some(End::Done)
    });
}

#[cfg(not(feature = "fixture"))]
fn main() {
    let Some(path) = std::env::current_exe().ok() else {
        std::process::exit(1)
    };
    let Some(com) = os::Com::start() else {
        std::process::exit(1)
    };
    let args: Vec<_> = std::env::args().skip(1).collect();
    let result = watch::run(path.parent().unwrap(), &args);
    drop(com);
    std::process::exit(result)
}
