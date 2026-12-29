use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex};

/// Strict FIFO mutex to serialize WeChat GUI / clipboard operations across concurrent
/// Relay, MCP, and Desktop clients without starvation.
pub struct FairGuiLock {
    state: Mutex<LockState>,
}

struct LockState {
    locked: bool,
    waiters: VecDeque<Arc<(Mutex<bool>, Condvar)>>,
}

pub struct FairGuiGuard<'a> {
    lock: &'a FairGuiLock,
}

impl FairGuiLock {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(LockState {
                locked: false,
                waiters: VecDeque::new(),
            }),
        }
    }

    pub fn lock(&self) -> FairGuiGuard<'_> {
        let waiter = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if !st.locked && st.waiters.is_empty() {
                st.locked = true;
                return FairGuiGuard { lock: self };
            }
            let w = Arc::new((Mutex::new(false), Condvar::new()));
            st.waiters.push_back(w.clone());
            w
        };

        let (m, cv) = &*waiter;
        let mut granted = m.lock().unwrap_or_else(|e| e.into_inner());
        while !*granted {
            granted = cv.wait(granted).unwrap_or_else(|e| e.into_inner());
        }
        FairGuiGuard { lock: self }
    }

    fn unlock(&self) {
        let next = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(w) = st.waiters.pop_front() {
                Some(w)
            } else {
                st.locked = false;
                None
            }
        };
        if let Some(w) = next {
            let (m, cv) = &*w;
            let mut granted = m.lock().unwrap_or_else(|e| e.into_inner());
            *granted = true;
            cv.notify_one();
        }
    }
}

impl Default for FairGuiLock {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for FairGuiGuard<'_> {
    fn drop(&mut self) {
        self.lock.unlock();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::thread;
    use std::time::Duration;

    #[test]
    fn fifo_order_is_preserved() {
        let lock = Arc::new(FairGuiLock::new());
        let order = Arc::new(Mutex::new(Vec::new()));

        let guard = lock.lock();
        let mut handles = Vec::new();
        for i in 0..4 {
            let l = lock.clone();
            let o = order.clone();
            handles.push(thread::spawn(move || {
                let _g = l.lock();
                o.lock().unwrap().push(i);
            }));
            thread::sleep(Duration::from_millis(15));
        }
        drop(guard);
        for h in handles {
            h.join().unwrap();
        }
        assert_eq!(*order.lock().unwrap(), vec![0, 1, 2, 3]);
    }
}
