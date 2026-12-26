//! One loopback-only DevTools connection for each verified application page.
use crate::os::{Root, wide};
use serde_json::{Value as V, json};
use std::{
    collections::HashMap,
    ffi::c_void,
    ptr::{null, null_mut},
    time::{Duration, Instant},
};
use windows_sys::Win32::Networking::WinHttp::*;

type Result<T> = std::result::Result<T, ()>;
struct Http(*mut c_void);
impl Http {
    fn new(p: *mut c_void) -> Result<Self> {
        if p.is_null() { Err(()) } else { Ok(Self(p)) }
    }
}
impl Drop for Http {
    fn drop(&mut self) {
        unsafe {
            WinHttpCloseHandle(self.0);
        }
    }
}
fn check(ok: bool) -> Result<()> {
    if ok { Ok(()) } else { Err(()) }
}
struct Connection {
    handle: Http,
    _session: Http,
}
impl Connection {
    fn open(owner: Root, receive_ms: i32) -> Result<Self> {
        unsafe {
            check(owner.owns())?;
            let s = Http::new(WinHttpOpen(
                wide("GPTBubble").as_ptr(),
                WINHTTP_ACCESS_TYPE_NO_PROXY,
                null(),
                null(),
                0,
            ))?;
            check(WinHttpSetTimeouts(s.0, 1000, 1000, 2000, receive_ms) != 0)?;
            let h = Http::new(WinHttpConnect(
                s.0,
                wide("127.0.0.1").as_ptr(),
                owner.port as u16,
                0,
            ))?;
            Ok(Self {
                handle: h,
                _session: s,
            })
        }
    }
    fn get(&self, owner: Root, path: &str, socket: bool) -> Result<Http> {
        unsafe {
            check(owner.owns())?;
            let h = Http::new(WinHttpOpenRequest(
                self.handle.0,
                wide("GET").as_ptr(),
                wide(path).as_ptr(),
                null(),
                null(),
                null(),
                0,
            ))?;
            let flags = WINHTTP_DISABLE_REDIRECTS
                | WINHTTP_DISABLE_COOKIES
                | WINHTTP_DISABLE_AUTHENTICATION;
            check(
                WinHttpSetOption(
                    h.0,
                    WINHTTP_OPTION_DISABLE_FEATURE,
                    (&flags as *const u32).cast(),
                    4,
                ) != 0,
            )?;
            if socket {
                check(WinHttpSetOption(h.0, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, null(), 0) != 0)?
            }
            check(
                WinHttpSendRequest(h.0, null(), 0, null(), 0, 0, 0) != 0
                    && WinHttpReceiveResponse(h.0, null_mut()) != 0,
            )?;
            let mut status = 0u32;
            check(
                WinHttpQueryHeaders(
                    h.0,
                    WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                    null(),
                    (&mut status as *mut u32).cast(),
                    &mut 4,
                    null_mut(),
                ) != 0,
            )?;
            check(status == if socket { 101 } else { 200 })?;
            if socket {
                Http::new(WinHttpWebSocketCompleteUpgrade(h.0, 0))
            } else {
                Ok(h)
            }
        }
    }
    fn pages(&self, owner: Root, policy: &Policy) -> Result<Vec<String>> {
        let req = self.get(owner, "/json/list", false)?;
        let mut buf = [0u8; 8192];
        let mut bytes = Vec::new();
        loop {
            let mut n = 0;
            check(unsafe { WinHttpReadData(req.0, buf.as_mut_ptr().cast(), 8192, &mut n) } != 0)?;
            if n == 0 {
                break;
            }
            check(bytes.len() + n as usize <= 2_000_000)?;
            bytes.extend_from_slice(&buf[..n as usize]);
        }
        let v: V = serde_json::from_slice(&bytes).map_err(|_| ())?;
        Ok(v.as_array()
            .ok_or(())?
            .iter()
            .filter(|p| p["type"] == "page" && policy.accept(p["url"].as_str().unwrap_or_default()))
            .filter_map(|p| p["id"].as_str())
            .filter(|id| (16..=64).contains(&id.len()) && id.bytes().all(|c| c.is_ascii_hexdigit()))
            .map(String::from)
            .take(16)
            .collect())
    }
}

#[derive(Clone)]
pub struct Policy {
    #[cfg(feature = "fixture")]
    pub url: String,
}
impl Policy {
    fn accept(&self, url: &str) -> bool {
        #[cfg(feature = "fixture")]
        {
            url == self.url
        }
        #[cfg(not(feature = "fixture"))]
        {
            matches!(
                url.split(['?', '#']).next(),
                Some("app://-/" | "app://-/index.html")
            )
        }
    }
    fn location(&self) -> String {
        #[cfg(feature = "fixture")]
        {
            format!("location.href==={}", json!(self.url))
        }
        #[cfg(not(feature = "fixture"))]
        {
            r#"location.protocol==="app:"&&location.host==="-"&&["/","/index.html"].includes(location.pathname)"#.into()
        }
    }
}
struct Session {
    socket: Http,
    seq: u64,
    context: u64,
    paint: Option<Instant>,
    version: u64,
    stamp: Option<u64>,
    binding: crate::session::Binding,
}
impl Session {
    fn rpc(&mut self, method: &str, params: V) -> Result<V> {
        self.seq += 1;
        let s = json!({"id":self.seq,"method":method,"params":params}).to_string();
        check(
            unsafe {
                WinHttpWebSocketSend(
                    self.socket.0,
                    WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE,
                    s.as_ptr().cast(),
                    s.len() as u32,
                )
            } == 0,
        )?;
        let timeout = if params["awaitPromise"] == true {
            9000
        } else {
            3500
        };
        let deadline = Instant::now() + Duration::from_millis(timeout);
        let mut data = Vec::new();
        let mut buf = [0u8; 8192];
        loop {
            let (mut n, mut kind) = (0, 0);
            check(Instant::now() < deadline)?;
            check(
                unsafe {
                    WinHttpWebSocketReceive(
                        self.socket.0,
                        buf.as_mut_ptr().cast(),
                        8192,
                        &mut n,
                        &mut kind,
                    )
                } == 0,
            )?;
            check(data.len() + n as usize <= 2_000_000)?;
            data.extend_from_slice(&buf[..n as usize]);
            if kind == WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE {
                continue;
            }
            check(kind == WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE)?;
            let mut answer: V = serde_json::from_slice(&data).map_err(|_| ())?;
            if answer["id"] == self.seq {
                check(answer["error"].is_null() && answer["result"]["exceptionDetails"].is_null())?;
                return Ok(answer["result"].take());
            }
            data.clear();
        }
    }
    fn js(&mut self, expression: String) -> Result<V> {
        let mut r = self.rpc(
            "Runtime.evaluate",
            json!({"contextId":self.context,"expression":expression,"returnByValue":true}),
        )?;
        Ok(r["result"]["value"].take())
    }
    fn verified(socket: Http, policy: &Policy) -> Result<(Self, V)> {
        let mut s = Self {
            socket,
            seq: 0,
            context: 0,
            paint: None,
            version: 0,
            stamp: None,
            binding: crate::session::Binding::default(),
        };
        let tree = s.rpc("Page.getFrameTree", json!({}))?;
        let frame = &tree["frameTree"]["frame"];
        let url = frame["url"].as_str().ok_or(())?;
        let full = format!("{}{}", url, frame["urlFragment"].as_str().unwrap_or(""));
        check(policy.accept(url) || policy.accept(&full))?;
        Ok((s, frame["id"].clone()))
    }
    fn open(socket: Http, policy: &Policy, install: &str, hidden: bool) -> Result<Self> {
        let (mut s, frame) = Self::verified(socket, policy)?;
        let world = s.rpc(
            "Page.createIsolatedWorld",
            json!({"frameId":frame,"worldName":"GPTBubble.Quota"}),
        )?;
        s.context = world["executionContextId"].as_u64().ok_or(())?;
        check(
            s.js(format!(
                "(()=>{{if(!({}))return false;({install})({hidden},4000);return true}})()",
                policy.location()
            ))? == true,
        )?;
        Ok(s)
    }
    fn tick(&mut self, view: &V, version: u64, hidden: bool) -> Result<V> {
        let paint =
            self.version != version || self.paint.is_none_or(|t| t.elapsed().as_secs() >= 30);
        let data = if paint {
            view.to_string()
        } else {
            "null".into()
        };
        // The isolated page checks the same id and generation again after I/O.
        let key = self.js("globalThis.__gptBubbleBar?.sessionKey?.()".into())?;
        let snapshot = self.binding.snapshot(&key);
        let state = self.js(format!(
            "globalThis.__gptBubbleBar?.tick({data},{hidden},{snapshot})"
        ))?;
        check(!state.is_null())?;
        if paint {
            self.paint = Some(Instant::now());
            self.version = version
        }
        Ok(state)
    }
    // Only the fixed, embedded quota reader runs in the main world. The
    // separately loaded toolbar script always runs in its isolated world.
    fn query(&mut self, policy: &Policy, stamp_only: bool) -> Result<V> {
        let expression = format!(
            "(()=>{{if(!({}))return null;return ({})({stamp_only})}})()",
            policy.location(),
            include_str!("desktop-quota.js")
        );
        let mut resp=self.rpc("Runtime.evaluate",json!({
            "expression":expression,"returnByValue":true,"awaitPromise":!stamp_only,"silent":true
        }))?;
        Ok(resp["result"]["value"].take())
    }
    fn changed(&mut self, policy: &Policy) -> bool {
        let Ok(value) = self.query(policy, true) else {
            return false;
        };
        let Some(stamp) = value.as_u64() else {
            self.stamp = Some(0);
            return false;
        };
        self.stamp.replace(stamp).is_some_and(|last| last != stamp)
    }
    fn dispose(&mut self) {
        let _ = self.js("globalThis.__gptBubbleBar?.dispose()".into());
    }
}
// Use a separate, short-lived connection so a slow quota response never
// blocks the isolated bar heartbeat or the Bubble handoff.
pub fn usage(owner: Root, policy: &Policy) -> Option<V> {
    if owner.kind != crate::os::ENHANCED {
        return None;
    }
    let conn = Connection::open(owner, 9000).ok()?;
    let ids = conn.pages(owner, policy).ok()?;
    for id in ids.iter().take(3) {
        let Ok((mut session, _)) = conn
            .get(owner, &format!("/devtools/page/{id}"), true)
            .and_then(|h| Session::verified(h, policy))
        else {
            continue;
        };
        let value = session.query(policy, false).ok()?;
        if value.is_object() {
            return Some(value);
        }
    }
    None
}
#[derive(Default)]
pub struct Status {
    pub mounted: bool,
    pub refresh: bool,
    pub exit: bool,
    pub missing: u64,
}
pub struct Pages {
    sessions: HashMap<String, Session>,
    connection: Option<Connection>,
    last: Option<Instant>,
    owner: Root,
    policy: Policy,
    install: String,
}
impl Pages {
    pub fn new(owner: Root, policy: Policy, src: &str) -> Option<Self> {
        let start = src.find("export function installQuotaBar(")?;
        let install = src[start + "export ".len()..].trim().to_owned();
        Some(Self {
            sessions: HashMap::new(),
            connection: None,
            last: None,
            owner,
            policy,
            install,
        })
    }
    fn sync(&mut self, hidden: bool) -> Result<()> {
        if self.connection.is_none() {
            self.connection = Some(Connection::open(self.owner, 3000)?)
        }
        let c = self.connection.as_ref().unwrap();
        let ids = c.pages(self.owner, &self.policy)?;
        self.sessions.retain(|id, s| {
            if ids.contains(id) {
                true
            } else {
                s.dispose();
                false
            }
        });
        for id in ids {
            if self.sessions.contains_key(&id) {
                continue;
            }
            if let Ok(session) = c
                .get(self.owner, &format!("/devtools/page/{id}"), true)
                .and_then(|h| Session::open(h, &self.policy, &self.install, hidden))
            {
                self.sessions.insert(id, session);
            }
        }
        Ok(())
    }
    pub fn tick(&mut self, view: &V, version: u64, hidden: bool) -> Status {
        let probe = self.last.is_none_or(|v| v.elapsed().as_millis() >= 3500);
        if probe || self.sessions.is_empty() {
            self.last = Some(Instant::now());
            if self.sync(hidden).is_err() && self.sessions.is_empty() {
                self.connection = None
            }
        }
        let mut status = Status::default();
        let mut missing = 1000;
        self.sessions.retain(|_, s| {
            let Ok(v) = s.tick(view, version, hidden) else {
                s.dispose();
                return false;
            };
            if probe && s.changed(&self.policy) {
                status.refresh = true;
            }
            match v.as_str() {
                Some("mounted") => status.mounted = true,
                Some("refresh") => {
                    status.refresh = true;
                    status.mounted = true
                }
                Some("exit") => status.exit = true,
                _ => missing = missing.min(v["missingMs"].as_f64().unwrap_or(0.0) as u64),
            }
            true
        });
        if !self.sessions.is_empty() {
            status.missing = missing
        }
        status
    }
}
impl Drop for Pages {
    fn drop(&mut self) {
        for s in self.sessions.values_mut() {
            s.dispose()
        }
    }
}
#[cfg(all(test, not(feature = "fixture")))]
#[test]
fn only_internal_pages() {
    for s in [
        "app://-/",
        "app://-/index.html?window=main",
        "app://-/#chat",
    ] {
        assert!(Policy {}.accept(s))
    }
    for s in [
        "https://chatgpt.com",
        "app://-@other/",
        "app://-/x",
        "about:blank",
        "app://fs/index.html",
    ] {
        assert!(!Policy {}.accept(s))
    }
}
