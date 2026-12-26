use super::os::{self, Handle, Root};

pub struct Guard {
    armed: u64,
    next: u64,
    seen: u32,
    next_tray: u64,
    missed: u32,
    repaired: bool,
}
impl Guard {
    pub fn new(armed: u64) -> Self {
        Self {
            armed,
            next: 0,
            seen: 0,
            next_tray: 0,
            missed: 0,
            repaired: false,
        }
    }
    pub fn poll(&mut self, app: Root, stop: &Handle) {
        let now = os::now();
        if now >= self.next {
            self.next = now + 9_000_000;
            let extra = unsafe { os::other_tray(app.pid) };
            if extra != 0 && extra != self.seen {
                self.seen = extra;
                if let Some(list) = os::roots()
                    && let [keep, second] = list.as_slice()
                    && keep.born == app.born
                    && keep.pid == app.pid
                    && second.pid == extra
                    && second.kind == os::PLAIN
                    && second.born > self.armed
                    && second.born > keep.born
                    && second.build == keep.build
                    && now.saturating_sub(second.born) <= 60_000_000
                {
                    unsafe {
                        os::request_exit(second, keep, 1, false, true, stop.0);
                    }
                }
            }
        }
        if now >= self.next_tray && now.saturating_sub(app.born) > 60_000_000 {
            self.next_tray = now + 40_000_000;
            let state = os::tray();
            if state == 1 {
                self.repaired = false
            }
            if state != 0 || self.repaired || cfg!(feature = "fixture") {
                self.missed = 0;
                return;
            }
            self.missed += 1;
            if self.missed < 2 {
                return;
            }
            if let Some(_guard) = Handle::lock("GPTBubbleTrayRepair")
                && os::roots()
                    .is_some_and(|v| v.len() == 1 && v[0].pid == app.pid && v[0].born == app.born)
                && os::tray() == 0
            {
                self.repaired = true;
                unsafe {
                    os::repair_tray(app.pid, app.born);
                }
            }
        }
    }
}
