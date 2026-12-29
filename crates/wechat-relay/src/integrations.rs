use std::collections::HashSet;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use tracing::{info, warn};
use wechat_protocol::RelayEvent;

/// Authorization scope granted by a bearer/query/header token.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthScope {
    Full,
    ReadOnly,
}

/// Persistent JSONL audit log entry for tool invocations.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditEntry {
    pub timestamp: DateTime<Utc>,
    pub client: String,
    pub scope: AuthScope,
    pub tool: String,
    pub read_only: bool,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<i32>,
}

/// Append-only JSONL audit logger stored in Application Support.
pub struct AuditLogger {
    path: PathBuf,
    lock: Mutex<()>,
}

impl AuditLogger {
    pub fn open(path: PathBuf) -> Self {
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        Self {
            path,
            lock: Mutex::new(()),
        }
    }

    pub fn record(&self, entry: &AuditEntry) {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(mut file) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
        {
            if let Ok(line) = serde_json::to_string(entry) {
                let _ = writeln!(file, "{}", line);
            }
        }
    }

    pub fn tail(&self, limit: usize) -> Vec<AuditEntry> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let Ok(content) = std::fs::read_to_string(&self.path) else {
            return Vec::new();
        };
        let mut entries: Vec<AuditEntry> = content
            .lines()
            .rev()
            .take(limit.clamp(1, 500))
            .filter_map(|line| serde_json::from_str::<AuditEntry>(line).ok())
            .collect();
        entries.reverse();
        entries
    }
}

/// Prometheus-compatible atomic metrics counters.
#[derive(Default)]
pub struct RelayMetrics {
    pub http_requests_total: AtomicU64,
    pub tool_invocations_total: AtomicU64,
    pub tool_errors_total: AtomicU64,
    pub auth_failures_total: AtomicU64,
    pub webhook_deliveries_total: AtomicU64,
    pub webhook_failures_total: AtomicU64,
}

impl RelayMetrics {
    pub fn render_prometheus(
        &self,
        uptime_secs: u64,
        ws_subscribers: usize,
        latest_seq: u64,
        cached_chats: usize,
        cached_messages: usize,
    ) -> String {
        format!(
            "# HELP wechat_relay_uptime_seconds Relay server uptime in seconds\n\
             # TYPE wechat_relay_uptime_seconds gauge\n\
             wechat_relay_uptime_seconds {}\n\
             # HELP wechat_relay_http_requests_total Total HTTP requests served\n\
             # TYPE wechat_relay_http_requests_total counter\n\
             wechat_relay_http_requests_total {}\n\
             # HELP wechat_relay_tool_invocations_total Total WeChat tool invocations\n\
             # TYPE wechat_relay_tool_invocations_total counter\n\
             wechat_relay_tool_invocations_total {}\n\
             # HELP wechat_relay_tool_errors_total Total failed WeChat tool invocations\n\
             # TYPE wechat_relay_tool_errors_total counter\n\
             wechat_relay_tool_errors_total {}\n\
             # HELP wechat_relay_auth_failures_total Total rejected auth attempts\n\
             # TYPE wechat_relay_auth_failures_total counter\n\
             wechat_relay_auth_failures_total {}\n\
             # HELP wechat_relay_ws_clients Active WebSocket / event subscribers\n\
             # TYPE wechat_relay_ws_clients gauge\n\
             wechat_relay_ws_clients {}\n\
             # HELP wechat_relay_latest_seq Latest monotonic event sequence number\n\
             # TYPE wechat_relay_latest_seq gauge\n\
             wechat_relay_latest_seq {}\n\
             # HELP wechat_relay_cached_chats Total chats cached in SQLite\n\
             # TYPE wechat_relay_cached_chats gauge\n\
             wechat_relay_cached_chats {}\n\
             # HELP wechat_relay_cached_messages Total messages cached in SQLite\n\
             # TYPE wechat_relay_cached_messages gauge\n\
             wechat_relay_cached_messages {}\n\
             # HELP wechat_relay_webhook_deliveries_total Total successful outbound webhook deliveries\n\
             # TYPE wechat_relay_webhook_deliveries_total counter\n\
             wechat_relay_webhook_deliveries_total {}\n\
             # HELP wechat_relay_webhook_failures_total Total failed outbound webhook deliveries\n\
             # TYPE wechat_relay_webhook_failures_total counter\n\
             wechat_relay_webhook_failures_total {}\n",
            uptime_secs,
            self.http_requests_total.load(Ordering::Relaxed),
            self.tool_invocations_total.load(Ordering::Relaxed),
            self.tool_errors_total.load(Ordering::Relaxed),
            self.auth_failures_total.load(Ordering::Relaxed),
            ws_subscribers,
            latest_seq,
            cached_chats,
            cached_messages,
            self.webhook_deliveries_total.load(Ordering::Relaxed),
            self.webhook_failures_total.load(Ordering::Relaxed),
        )
    }
}

/// Outbound webhook dispatcher supporting ntfy.sh, Discord/Slack, and generic JSON webhooks.
pub struct WebhookDispatcher {
    urls: Vec<String>,
    client: reqwest::Client,
}

impl WebhookDispatcher {
    pub fn new(urls: Vec<String>) -> Self {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(8))
            .build()
            .unwrap_or_default();
        Self { urls, client }
    }

    pub fn is_enabled(&self) -> bool {
        !self.urls.is_empty()
    }

    pub fn dispatch_event(
        &self,
        event: &RelayEvent,
        host_name: &str,
        metrics: &std::sync::Arc<RelayMetrics>,
    ) {
        if self.urls.is_empty() {
            return;
        }
        let (title, body, event_type) = match event {
            RelayEvent::UnreadUpdate { deltas, .. } if !deltas.is_empty() => {
                let summary = deltas
                    .iter()
                    .take(4)
                    .map(|d| format!("{} (+{})", d.name, d.current_unread.saturating_sub(d.previous_unread)))
                    .collect::<Vec<_>>()
                    .join(", ");
                (
                    format!("WeChat Unread ({})", host_name),
                    summary,
                    "unread_updates",
                )
            }
            RelayEvent::NewMessages {
                chat_name,
                messages,
                ..
            } if !messages.is_empty() => {
                let preview = messages
                    .last()
                    .map(|m| m.text.chars().take(120).collect::<String>())
                    .unwrap_or_default();
                (
                    format!("WeChat: {}", chat_name),
                    preview,
                    "new_messages",
                )
            }
            _ => return,
        };

        let payload = serde_json::json!({
            "event": event_type,
            "host": host_name,
            "title": title,
            "message": body,
            "text": format!("**{}**: {}", title, body),
            "content": format!("**{}**: {}", title, body),
            "timestamp": Utc::now().to_rfc3339(),
        });

        for url in self.urls.clone() {
            let client = self.client.clone();
            let payload = payload.clone();
            let title = title.clone();
            let body = body.clone();
            let metrics = metrics.clone();
            tokio::spawn(async move {
                let req = if url.contains("ntfy.sh") || url.contains("/ntfy/") {
                    client
                        .post(&url)
                        .header("Title", &title)
                        .header("Tags", "speech_balloon")
                        .body(body)
                } else {
                    client.post(&url).json(&payload)
                };
                match req.send().await {
                    Ok(resp) if resp.status().is_success() => {
                        metrics
                            .webhook_deliveries_total
                            .fetch_add(1, Ordering::Relaxed);
                    }
                    Ok(resp) => {
                        metrics
                            .webhook_failures_total
                            .fetch_add(1, Ordering::Relaxed);
                        warn!("Webhook {} returned HTTP {}", url, resp.status());
                    }
                    Err(e) => {
                        metrics
                            .webhook_failures_total
                            .fetch_add(1, Ordering::Relaxed);
                        warn!("Webhook {} failed: {}", url, e);
                    }
                }
            });
        }
    }
}

/// Advertise `_wechat-relay._tcp` via native macOS mDNSResponder (`dns-sd -R`) for zero-config LAN discovery.
pub fn spawn_bonjour_advertiser(host_name: &str, port: u16, tls_enabled: bool) {
    let service_name = format!("WeChat Relay ({})", host_name);
    let port_str = port.to_string();
    let tls_txt = format!("tls={}", if tls_enabled { "1" } else { "0" });
    let ver_txt = format!("version={}", env!("CARGO_PKG_VERSION"));
    tokio::spawn(async move {
        match tokio::process::Command::new("/usr/bin/dns-sd")
            .args([
                "-R",
                &service_name,
                "_wechat-relay._tcp",
                "local",
                &port_str,
                &tls_txt,
                &ver_txt,
            ])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        {
            Ok(mut child) => {
                info!(
                    "Bonjour mDNS advertising '{}' as _wechat-relay._tcp on port {}",
                    service_name, port_str
                );
                let _ = child.wait().await;
            }
            Err(e) => {
                warn!("Bonjour mDNS advertisement unavailable: {}", e);
            }
        }
    });
}

/// Parse a comma-separated tool allowlist into a HashSet.
pub fn parse_tool_allowlist(raw: Option<&str>) -> Option<HashSet<String>> {
    let raw = raw?.trim();
    if raw.is_empty() {
        return None;
    }
    let set: HashSet<String> = raw
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if set.is_empty() { None } else { Some(set) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allowlist_parses_comma_separated_tools() {
        let set = parse_tool_allowlist(Some("wechat_status, list_recent_chats , ")).unwrap();
        assert!(set.contains("wechat_status"));
        assert!(set.contains("list_recent_chats"));
        assert_eq!(set.len(), 2);
        assert!(parse_tool_allowlist(Some("   ")).is_none());
    }

    #[test]
    fn audit_logger_writes_and_tails_jsonl() {
        let path = std::env::temp_dir().join(format!(
            "wechat-relay-audit-test-{}.jsonl",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&path);
        let logger = AuditLogger::open(path.clone());
        logger.record(&AuditEntry {
            timestamp: Utc::now(),
            client: "127.0.0.1".into(),
            scope: AuthScope::Full,
            tool: "reply_to_messages_by_chat".into(),
            read_only: false,
            ok: true,
            error_code: None,
            pid: Some(1234),
        });
        let entries = logger.tail(10);
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].tool, "reply_to_messages_by_chat");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn metrics_renders_prometheus_format() {
        let m = RelayMetrics::default();
        m.http_requests_total.fetch_add(42, Ordering::Relaxed);
        let out = m.render_prometheus(100, 3, 99, 12, 340);
        assert!(out.contains("wechat_relay_http_requests_total 42"));
        assert!(out.contains("wechat_relay_cached_messages 340"));
    }
}
