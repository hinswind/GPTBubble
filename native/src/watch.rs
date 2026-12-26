//! One decision per desktop lifetime, including vetoes and tray restores.
use super::{
    End, feed,
    monitor::Guard,
    os::{self, ENHANCED, Handle, PLAIN, Root, UPDATE},
    page, report, serve, source, state_dir,
};
use std::os::windows::fs::MetadataExt;
use std::{fs, net::TcpListener, path::Path, ptr, time::Instant};
const SECOND: u64 = 10_000_000;
const DOTNET_EPOCH: u64 = 504911232000000000;
fn in_logon(t: u64, logon: u64) -> bool {
    logon != 0 && (logon..=logon + 90 * SECOND).contains(&t)
}
fn first_logon(start: u64) -> u64 {
    let t = unsafe { os::login_time() };
    if !in_logon(start, t) {
        return 0;
    }
    let dir = state_dir();
    if !dir.is_absolute() || fs::create_dir_all(&dir).is_err() {
        return 0;
    }
    let path = dir.join("last-logon.txt");
    let key = (t + DOTNET_EPOCH).to_string();
    if fs::read_to_string(&path).is_ok_and(|v| v.trim_start_matches('\u{feff}').trim() == key) {
        return 0;
    }
    if fs::write(path, key).is_err() {
        return 0;
    }
    t
}
#[derive(Debug, PartialEq)]
struct Eligible {
    logon: bool,
    strict: bool,
}
fn eligible(
    r: &Root,
    started: u64,
    update_since: u64,
    login: u64,
    now: u64,
    idle: u64,
) -> Option<Eligible> {
    let age = now.checked_sub(r.born)?;
    if r.kind == UPDATE {
        return (r.born > update_since && age <= 6 * SECOND && idle >= age).then_some(Eligible {
            logon: false,
            strict: true,
        });
    }
    let logon = in_logon(started, login) && in_logon(r.born, login);
    if r.kind != PLAIN
        || (r.born < started && !logon)
        || age > if logon { 45 * SECOND } else { 6 * SECOND }
    {
        return None;
    }
    let strict = r.born < started || age > 6 * SECOND;
    (!strict || idle >= age).then_some(Eligible { logon, strict })
}
fn settled(stop: &Handle, login: bool) -> Option<Vec<Root>> {
    let mut items = os::roots()?;
    for _ in 0..if login { 16 } else { 4 } {
        if items.len() < 2 || stop.wait(150) {
            break;
        }
        items = os::roots()?;
    }
    Some(items)
}
fn vacant(after_exit: bool) -> bool {
    // Don't activate during a competing launch or with an orphaned icon.
    let until = Instant::now();
    let mut empty = false;
    for _ in 0..if after_exit { 65 } else { 8 } {
        if until.elapsed().as_secs() >= 12 || !os::roots().is_some_and(|v| v.is_empty()) {
            return false;
        }
        let clear = os::tray() == 0;
        if clear && empty {
            return true;
        }
        empty = clear;
        std::thread::sleep(std::time::Duration::from_millis(180));
    }
    false
}
fn preflight(dir: &Path) -> Option<u32> {
    if feed::runtime().is_none()
        || source(dir).is_none()
        || !unsafe { os::store_ready() && os::activation_ready() }
    {
        return None;
    }
    Some(
        TcpListener::bind(("127.0.0.1", 0))
            .ok()?
            .local_addr()
            .ok()?
            .port() as u32,
    )
}
fn activate(port: u32, restore: bool, stop: &Handle) -> Option<Root> {
    if !vacant(restore) || (!restore && stop.wait(0)) {
        return None;
    }
    let start = os::now();
    let mut rejected = false;
    let pid = unsafe { os::activate_store(port, &mut rejected) };
    if pid == 0 {
        // A delayed COM reply must never cause two launches.
        if restore && rejected && vacant(false) {
            unsafe { os::ordinary_store() }
        }
        return None;
    }
    let timer = Instant::now();
    while timer.elapsed().as_secs() < 50 && !stop.wait(200) {
        let Some(roots) = settled(stop, false) else {
            continue;
        };
        if roots.is_empty() {
            continue;
        }
        let own = roots
            .iter()
            .find(|r| r.pid == pid && r.born >= start && r.port == port && r.kind == ENHANCED)?;
        if roots.len() == 1 {
            // The page worker checks the listener before every new connection.
            // Start its five-second fallback clock even on a slow login.
            return Some(*own);
        }
        if roots.len() == 2 {
            let keep = roots.iter().find(|r| r.pid != pid)?;
            if own.build == keep.build && own.owns() {
                unsafe {
                    os::request_exit(own, keep, 2, false, true, stop.0);
                }
            }
        }
        return None;
    }
    None
}
fn manage(dir: &Path, r: Root, stop: &Handle, armed: u64, display: bool, lease: Option<Handle>) {
    let Some(app) = Handle::process(r.pid, r.born) else {
        return;
    };
    let mut guard = Guard::new(armed);
    let mut lease = lease;
    let mut dismissed = !display;
    while !app.wait(0) && !stop.wait(0) {
        guard.poll(r, stop);
        if !dismissed && lease.is_none() {
            lease = Handle::lock("GPTBubblePage")
        }
        if !dismissed && lease.is_some() {
            let event = Handle::event(&r.reload_name(), false);
            let end = serve(dir, r, page::Policy {}, || {
                if app.wait(0) || stop.wait(0) {
                    return Some(End::Done);
                }
                if event.as_ref().is_some_and(|e| e.wait(0)) {
                    return Some(End::Reload);
                }
                guard.poll(r, stop);
                None
            });
            if end == End::Reload {
                report("重载额度组件");
                continue;
            }
            // Keep the lease even after explicit dismissal, until this desktop exits.
            dismissed = true;
            report("本次额度显示已结束");
        }
        app.wait(400);
    }
}
fn watch(dir: &Path, clear: bool) -> i32 {
    let Some(_lock) = Handle::lock("GPTBubbleRunner") else {
        return 0;
    };
    let Some(stop) = Handle::event("GPTBubbleStopWatch", true) else {
        return 1;
    };
    let mut started = os::now();
    let update_since = started;
    let marker = state_dir().join("stopped.session");
    if marker.is_absolute() && marker.is_file() {
        if !clear
            && fs::metadata(&marker)
                .is_ok_and(|info| info.last_write_time() >= unsafe { os::login_time() })
        {
            return 0;
        }
        let _ = fs::remove_file(&marker);
    }
    let mut login = first_logon(started);
    let mut attempted_update = None;
    report("原生启动监视器已就绪");
    while !stop.wait(0) {
        if unsafe { os::has_client() } != 1 {
            stop.wait(350);
            continue;
        }
        let Some(roots) = settled(&stop, login != 0) else {
            stop.wait(400);
            continue;
        };
        let Some(&r) = roots.first() else {
            stop.wait(350);
            continue;
        };
        let mut owner = r;
        let mut lease = None;
        let mut show = roots.len() == 1 && matches!(r.kind, PLAIN | UPDATE | ENHANCED);
        let armed = if roots.len() == 2 { started } else { os::now() };
        if show {
            lease = Handle::lock("GPTBubblePage");
            if r.kind == UPDATE && lease.is_some() {
                for _ in 0..5 {
                    if unsafe { os::current_package(r.build.as_ptr()) }
                        || !r.active()
                        || stop.wait(350)
                    {
                        break;
                    }
                }
            }
            if lease.is_some()
                && !(r.kind == UPDATE && attempted_update == Some(r.build))
                && unsafe { os::current_package(r.build.as_ptr()) }
                && let Some(e) = eligible(&r, started, update_since, login, os::now(), os::idle())
                && let Some(port) = preflight(dir)
            {
                if r.kind == UPDATE {
                    attempted_update = Some(r.build);
                    report("已识别商店更新重启，检查页面增强条件")
                }
                if unsafe { os::request_exit(&r, ptr::null(), 0, e.logon, e.strict, stop.0) } == 1 {
                    if let Some(new) = activate(port, true, &stop) {
                        owner = new;
                    } else {
                        show = false;
                        report("未确认增强实例，保留系统启动结果");
                    }
                } else {
                    report("保留普通启动，不再请求退出")
                }
            }
        }
        started = os::now();
        login = 0;
        manage(dir, owner, &stop, armed, show, lease);
    }
    0
}
fn open(dir: &Path) -> i32 {
    let Some(lease) = Handle::lock("GPTBubblePage") else {
        return 0;
    };
    let Some(stop) = Handle::event("GPTBubbleStopWatch", true) else {
        return 1;
    };
    let Some(port) = preflight(dir) else {
        report("未通过原生启动检查");
        return 1;
    };
    let Some(app) = activate(port, false, &stop) else {
        report("未启动新实例，保留已有窗口");
        return 1;
    };
    manage(dir, app, &stop, os::now(), true, Some(lease));
    0
}
fn reload(check: bool) -> i32 {
    if let Some(roots) = os::roots()
        && let [r] = roots.as_slice()
        && r.kind == ENHANCED
        && r.owns()
        && Handle::signal(&r.reload_name(), check)
    {
        return 0;
    }
    1
}
fn check(dir: &Path) -> i32 {
    let app = unsafe { os::store_ready() };
    let activation = unsafe { os::activation_ready() };
    let cli = feed::runtime().is_some();
    let page = source(dir).is_some();
    let roots = os::roots();
    println!(
        "store={app} activation={activation} cli={cli} page={page} tray={} roots={:?}",
        os::tray(),
        roots.as_ref().map(Vec::len)
    );
    if let Some(list) = &roots {
        for r in list {
            println!(
                "pid={} kind={} verified_loopback={} windows={} active={} current_package={}",
                r.pid,
                r.kind,
                r.owns(),
                unsafe { os::window_count(r.pid) },
                r.active(),
                unsafe { os::current_package(r.build.as_ptr()) }
            );
        }
    }
    i32::from(!app || !activation || !cli || !page || roots.is_none())
}
pub fn run(dir: &Path, args: &[String]) -> i32 {
    let opts = args.iter().map(String::as_str).collect::<Vec<_>>();
    match opts.as_slice() {
        [] | ["--watch"] => watch(dir, false),
        ["--watch", "--clear"] => watch(dir, true),
        ["--open"] => open(dir),
        ["--check"] => check(dir),
        ["--reload"] | ["--reload-check"] => reload(args[0] == "--reload-check"),
        _ => 2,
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn test(kind: u32, b: u64, s: u64, login: u64, now: u64, idle: u64) -> Option<Eligible> {
        eligible(
            &Root {
                kind,
                born: b * SECOND,
                ..Root::empty()
            },
            s * SECOND,
            101 * SECOND,
            login * SECOND,
            now * SECOND,
            idle * SECOND,
        )
    }
    #[test]
    fn existing_and_custom_arguments() {
        assert!(test(PLAIN, 104, 105, 0, 106, 20).is_none());
        assert!(test(ENHANCED, 107, 105, 0, 108, 20).is_none());
        assert!(test(0, 107, 105, 0, 108, 20).is_none());
        assert!(test(PLAIN, 107, 105, 0, 114, 20).is_none());
        assert!(test(PLAIN, 107, 105, 0, 110, 20).is_some());
    }
    #[test]
    fn slow_login_needs_idle() {
        assert!(test(PLAIN, 107, 117, 100, 150, 50).is_some_and(|e| e.logon && e.strict));
        assert!(test(PLAIN, 107, 117, 100, 150, 41).is_none());
        assert!(test(PLAIN, 107, 117, 100, 153, 70).is_none());
        assert!(test(PLAIN, 192, 191, 100, 201, 70).is_none());
    }
    #[test]
    fn updates_during_teardown() {
        assert!(test(UPDATE, 106, 108, 100, 110, 4).is_some_and(|e| !e.logon && e.strict));
        assert!(test(UPDATE, 101, 104, 100, 105, 5).is_none());
        assert!(test(UPDATE, 106, 108, 100, 110, 3).is_none());
        assert!(test(UPDATE, 106, 108, 100, 113, 20).is_none());
    }
}
