use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use wechat_protocol::{RelayEvent, SequencedEvent, ToolResponse};

const DEFAULT_EVENT_LOG_CAPACITY: usize = 512;
const DEFAULT_IDEMPOTENCY_CAPACITY: usize = 512;
const DEFAULT_IDEMPOTENCY_TTL: Duration = Duration::from_secs(300);

/// Result of attempting to replay missed events since a client's `since_seq`.
#[derive(Debug)]
pub enum ReplayOutcome {
    /// Client is caught up or all missed events fit inside the ring buffer.
    Events(Vec<SequencedEvent>),
    /// `since_seq` predates the oldest retained event (or is ahead of server seq,
    /// e.g. after a relay restart), so the client needs a full `SyncSnapshot`.
    Gap {
        #[allow(dead_code)]
        latest_seq: u64,
    },
}

/// Bounded in-memory monotonic event ring buffer for WebSocket / HTTP catch-up
/// across Cloudflare Tunnel, Tailscale, Wi-Fi, or sleep/wake reconnects.
pub struct EventLog {
    next_seq: AtomicU64,
    capacity: usize,
    entries: Mutex<VecDeque<SequencedEvent>>,
}

impl EventLog {
    pub fn new(capacity: usize) -> Self {
        Self {
            next_seq: AtomicU64::new(0),
            capacity: capacity.max(16),
            entries: Mutex::new(VecDeque::with_capacity(capacity.max(16))),
        }
    }

    pub fn latest_seq(&self) -> u64 {
        self.next_seq.load(Ordering::Acquire)
    }

    /// Assign the next monotonic sequence number to `event` and retain it in
    /// the ring buffer if `event.is_replayable()`.
    pub fn record(&self, event: RelayEvent) -> SequencedEvent {
        let seq = self.next_seq.fetch_add(1, Ordering::AcqRel) + 1;
        let sequenced = SequencedEvent { seq, event };
        if sequenced.event.is_replayable() {
            let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
            if guard.len() >= self.capacity {
                guard.pop_front();
            }
            guard.push_back(sequenced.clone());
        }
        sequenced
    }

    /// Replay events strictly newer than `since_seq`, optionally filtered to `pid`.
    pub fn replay_since(&self, since_seq: u64, pid: Option<i32>) -> ReplayOutcome {
        let latest = self.latest_seq();
        if since_seq == latest {
            return ReplayOutcome::Events(Vec::new());
        }
        // Client's seq is ahead of server (relay restarted) -> force snapshot
        if since_seq > latest {
            return ReplayOutcome::Gap { latest_seq: latest };
        }
        // Client has never synced (since_seq == 0) -> force snapshot when we have events
        if since_seq == 0 {
            return ReplayOutcome::Gap { latest_seq: latest };
        }

        let guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let oldest_seq = match guard.front() {
            Some(first) => first.seq,
            None => {
                // Only non-replayable events (e.g. heartbeats) occurred since startup
                return ReplayOutcome::Events(Vec::new());
            }
        };

        // If the client missed events that were already evicted, require a snapshot
        if since_seq + 1 < oldest_seq {
            return ReplayOutcome::Gap { latest_seq: latest };
        }

        let replayed: Vec<SequencedEvent> = guard
            .iter()
            .filter(|ev| ev.seq > since_seq)
            .filter(|ev| match (pid, ev.event.pid()) {
                (Some(wanted), Some(ev_pid)) => wanted == ev_pid,
                _ => true,
            })
            .cloned()
            .collect();

        ReplayOutcome::Events(replayed)
    }
}

impl Default for EventLog {
    fn default() -> Self {
        Self::new(DEFAULT_EVENT_LOG_CAPACITY)
    }
}

struct CachedRpcResult {
    response: ToolResponse,
    inserted_at: Instant,
}

/// Short-lived deduplication cache keyed by `idempotency_key` so retries over
/// flaky Cloudflare Tunnels / Tailscale / mobile hotspots never double-send messages.
pub struct IdempotencyCache {
    ttl: Duration,
    capacity: usize,
    entries: Mutex<HashMap<String, CachedRpcResult>>,
}

impl IdempotencyCache {
    pub fn new(capacity: usize, ttl: Duration) -> Self {
        Self {
            ttl,
            capacity: capacity.max(16),
            entries: Mutex::new(HashMap::new()),
        }
    }

    pub fn get(&self, key: &str) -> Option<ToolResponse> {
        let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        if let Some(entry) = guard.get(key) {
            if now.duration_since(entry.inserted_at) <= self.ttl {
                return Some(entry.response.clone());
            }
        }
        guard.remove(key);
        None
    }

    pub fn insert(&self, key: String, response: ToolResponse) {
        let mut guard = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        if guard.len() >= self.capacity {
            guard.retain(|_, v| now.duration_since(v.inserted_at) <= self.ttl);
            if guard.len() >= self.capacity {
                // Evict oldest entry
                if let Some(oldest_key) = guard
                    .iter()
                    .min_by_key(|(_, v)| v.inserted_at)
                    .map(|(k, _)| k.clone())
                {
                    guard.remove(&oldest_key);
                }
            }
        }
        guard.insert(
            key,
            CachedRpcResult {
                response,
                inserted_at: now,
            },
        );
    }
}

impl Default for IdempotencyCache {
    fn default() -> Self {
        Self::new(DEFAULT_IDEMPOTENCY_CAPACITY, DEFAULT_IDEMPOTENCY_TTL)
    }
}

/// Detect local LAN and Tailscale (CGNAT 100.64.0.0/10) IPv4 addresses on macOS/Unix
/// for helpful startup connection hints.
pub fn detect_network_ips() -> (Option<String>, Option<String>) {
    let mut lan_ip: Option<String> = None;
    let mut tailscale_ip: Option<String> = None;

    if let Ok(output) = std::process::Command::new("ifconfig").output() {
        let text = String::from_utf8_lossy(&output.stdout);
        for line in text.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("inet ") {
                if let Some(ip) = rest.split_whitespace().next() {
                    if ip == "127.0.0.1" || ip.starts_with("169.254.") {
                        continue;
                    }
                    if is_tailscale_ipv4(ip) {
                        if tailscale_ip.is_none() {
                            tailscale_ip = Some(ip.to_string());
                        }
                    } else if is_private_lan_ipv4(ip) && lan_ip.is_none() {
                        lan_ip = Some(ip.to_string());
                    }
                }
            }
        }
    }

    (lan_ip, tailscale_ip)
}

fn is_tailscale_ipv4(ip: &str) -> bool {
    let parts: Vec<u8> = ip.split('.').filter_map(|p| p.parse().ok()).collect();
    // Tailscale uses CGNAT 100.64.0.0/10 (100.64.x.x - 100.127.x.x)
    parts.len() == 4 && parts[0] == 100 && (64..=127).contains(&parts[1])
}

fn is_private_lan_ipv4(ip: &str) -> bool {
    let parts: Vec<u8> = ip.split('.').filter_map(|p| p.parse().ok()).collect();
    if parts.len() != 4 {
        return false;
    }
    parts[0] == 10
        || (parts[0] == 172 && (16..=31).contains(&parts[1]))
        || (parts[0] == 192 && parts[1] == 168)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;
    use serde_json::json;

    fn sample_event(pid: Option<i32>, label: &str) -> RelayEvent {
        RelayEvent::ToolExecuted {
            request_id: label.into(),
            tool: "wechat_status".into(),
            pid,
            ok: true,
            timestamp: Utc::now(),
        }
    }

    #[test]
    fn event_log_replays_and_detects_gaps() {
        let log = EventLog::new(16);
        for i in 1..=20 {
            let pid = if i % 2 == 0 { Some(100) } else { Some(200) };
            log.record(sample_event(pid, &format!("req-{i}")));
        }
        assert_eq!(log.latest_seq(), 20);

        // Ring buffer holds seq 5..=20 -> since_seq=3 is a gap
        match log.replay_since(3, None) {
            ReplayOutcome::Gap { latest_seq } => assert_eq!(latest_seq, 20),
            other => panic!("expected Gap, got {other:?}"),
        }

        // since_seq=16 returns 17, 18, 19, 20 (filtered by pid=100 -> 18, 20)
        match log.replay_since(16, Some(100)) {
            ReplayOutcome::Events(evs) => {
                let seqs: Vec<u64> = evs.iter().map(|e| e.seq).collect();
                assert_eq!(seqs, vec![18, 20]);
            }
            other => panic!("expected Events, got {other:?}"),
        }

        // since_seq > latest (relay restart) -> Gap
        match log.replay_since(99, None) {
            ReplayOutcome::Gap { latest_seq } => assert_eq!(latest_seq, 20),
            other => panic!("expected Gap on restart, got {other:?}"),
        }
    }

    #[test]
    fn idempotency_cache_deduplicates_and_expires() {
        let cache = IdempotencyCache::new(16, Duration::from_millis(40));
        assert!(cache.get("k1").is_none());
        cache.insert("k1".into(), ToolResponse::ok_value(json!({"sent": true})));
        assert!(cache.get("k1").is_some());
        std::thread::sleep(Duration::from_millis(55));
        assert!(cache.get("k1").is_none());
    }

    #[test]
    fn tailscale_and_lan_ip_classification() {
        assert!(is_tailscale_ipv4("100.64.0.1"));
        assert!(is_tailscale_ipv4("100.101.42.9"));
        assert!(!is_tailscale_ipv4("100.128.0.1"));
        assert!(is_private_lan_ipv4("192.168.1.50"));
        assert!(is_private_lan_ipv4("10.0.0.5"));
        assert!(is_private_lan_ipv4("172.20.10.2"));
        assert!(!is_private_lan_ipv4("8.8.8.8"));
    }
}
