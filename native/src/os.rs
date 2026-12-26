use std::{ffi::OsStr, os::windows::ffi::OsStrExt, ptr::null};
use windows_sys::Win32::{Foundation::*, System::Threading::*};

pub fn wide(s: impl AsRef<OsStr>) -> Vec<u16> {
    s.as_ref().encode_wide().chain([0]).collect()
}
pub struct Handle(pub HANDLE);
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.0);
        }
    }
}
impl Handle {
    pub fn lock(s: &str) -> Option<Self> {
        unsafe {
            let name = wide(format!("Local\\{s}"));
            let h = CreateMutexW(null(), 0, name.as_ptr());
            if h.is_null() {
                return None;
            }
            let existed = GetLastError() == ERROR_ALREADY_EXISTS;
            (!existed).then_some(Self(h))
        }
    }
    pub fn event(s: &str, manual: bool) -> Option<Self> {
        unsafe {
            let h = CreateEventW(
                null(),
                manual.into(),
                0,
                wide(format!("Local\\{s}")).as_ptr(),
            );
            if h.is_null() { None } else { Some(Self(h)) }
        }
    }
    pub fn signal(s: &str, check: bool) -> bool {
        unsafe {
            let h = OpenEventW(EVENT_MODIFY_STATE, 0, wide(format!("Local\\{s}")).as_ptr());
            if h.is_null() {
                return false;
            }
            let guard = Self(h);
            check || SetEvent(guard.0) != 0
        }
    }
    pub fn process(pid: u32, born: u64) -> Option<Self> {
        unsafe {
            let h = OpenProcess(
                PROCESS_SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
                0,
                pid,
            );
            if h.is_null() {
                return None;
            }
            let obj = Self(h);
            (born != 0 && creation(pid) == born && !obj.wait(0)).then_some(obj)
        }
    }
    pub fn wait(&self, ms: u32) -> bool {
        unsafe { WaitForSingleObject(self.0, ms) != WAIT_TIMEOUT }
    }
}
pub const PLAIN: u32 = 1;
pub const UPDATE: u32 = 2;
pub const ENHANCED: u32 = 3;
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Root {
    pub born: u64,
    pub pid: u32,
    pub kind: u32,
    pub port: u32,
    pub build: [u16; 256],
}
impl Root {
    pub fn empty() -> Self {
        unsafe { std::mem::zeroed() }
    }
    pub fn active(self) -> bool {
        self.born != 0 && unsafe { creation(self.pid) } == self.born
    }
    pub fn owns(self) -> bool {
        (1024..=65535).contains(&self.port)
            && unsafe { owns_port(self.pid, self.born, self.port as u16) }
    }
    pub fn reload_name(&self) -> String {
        format!("GPTBubbleNativeReload-{}-{}", self.pid, self.born)
    }
}
// COM and its cached proxies belong to the coordinator thread only.
pub struct Com(std::marker::PhantomData<*const ()>);
impl Com {
    pub fn start() -> Option<Self> {
        unsafe { com_start() }.then(|| Self(std::marker::PhantomData))
    }
}
impl Drop for Com {
    fn drop(&mut self) {
        unsafe { com_stop() }
    }
}
pub fn roots() -> Option<Vec<Root>> {
    let mut list = [Root::empty(); 8];
    let n = unsafe { read_roots(list.as_mut_ptr(), 8) };
    if n < 0 {
        return None;
    }
    Some(list[..n as usize].to_vec())
}
pub fn now() -> u64 {
    unsafe { clock_filetime() }
}
pub fn tray() -> i32 {
    unsafe { tray_state() }
}
pub fn idle() -> u64 {
    unsafe { idle_ms() as u64 * 10_000 }
}
unsafe extern "C" {
    pub fn creation(pid: u32) -> u64;
    fn clock_filetime() -> u64;
    pub fn login_time() -> u64;
    pub fn has_client() -> i32;
    fn read_roots(out: *mut Root, cap: i32) -> i32;
    pub fn store_ready() -> bool;
    pub fn current_package(name: *const u16) -> bool;
    fn com_start() -> bool;
    fn com_stop();
    pub fn activation_ready() -> bool;
    pub fn activate_store(port: u32, rejected: *mut bool) -> u32;
    pub fn ordinary_store();
    fn tray_state() -> i32;
    pub fn other_tray(pid: u32) -> u32;
    pub fn repair_tray(pid: u32, born: u64) -> bool;
    pub fn window_count(pid: u32) -> i32;
    fn owns_port(pid: u32, born: u64, port: u16) -> bool;
    fn idle_ms() -> u32;
    pub fn request_exit(
        target: *const Root,
        survivor: *const Root,
        role: i32,
        logon: bool,
        strict: bool,
        stop: HANDLE,
    ) -> i32;
}

#[test]
fn single_owner_and_one_shot_reload() {
    let name = format!("GPTBubble-Test-{}", std::process::id());
    let lock = Handle::lock(&name).unwrap();
    assert!(Handle::lock(&name).is_none());
    drop(lock);
    assert!(Handle::lock(&name).is_some());
    let e = Handle::event(&name, false).unwrap();
    assert!(Handle::signal(&name, true) && !e.wait(0));
    assert!(Handle::signal(&name, false) && e.wait(0) && !e.wait(0));
}
