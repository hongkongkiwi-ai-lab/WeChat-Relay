use std::collections::HashSet;
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::{IpAddr, ToSocketAddrs};
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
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

const MAX_AUDIT_LOG_BYTES: u64 = 10 * 1024 * 1024;
const AUDIT_TAIL_WINDOW_BYTES: u64 = 256 * 1024;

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

    fn rotate_if_needed(&self) {
        if let Ok(meta) = std::fs::metadata(&self.path)
            && meta.len() >= MAX_AUDIT_LOG_BYTES
        {
            let mut rotated = self.path.as_os_str().to_os_string();
            rotated.push(".1");
            let _ = std::fs::rename(&self.path, PathBuf::from(rotated));
        }
    }

    pub fn record(&self, entry: &AuditEntry) {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        self.rotate_if_needed();
        if let Ok(mut file) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
            && let Ok(line) = serde_json::to_string(entry)
        {
            let _ = writeln!(file, "{}", line);
        }
    }

    pub fn tail(&self, limit: usize) -> Vec<AuditEntry> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let Ok(mut file) = std::fs::File::open(&self.path) else {
            return Vec::new();
        };
        let Ok(meta) = file.metadata() else {
            return Vec::new();
        };
        let len = meta.len();
        let start = len.saturating_sub(AUDIT_TAIL_WINDOW_BYTES);
        if file.seek(SeekFrom::Start(start)).is_err() {
            return Vec::new();
        }
        let mut buf = Vec::with_capacity((len - start) as usize);
        if file.read_to_end(&mut buf).is_err() {
            return Vec::new();
        }
        let content = String::from_utf8_lossy(&buf);
        let slice = if start > 0 {
            content
                .find('\n')
                .map(|idx| &content[idx + 1..])
                .unwrap_or(&content)
        } else {
            &content
        };
        let mut entries: Vec<AuditEntry> = slice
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

fn is_private_or_special_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, _, _] = v4.octets();
            v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_unspecified()
                || (a == 100 && (64..=127).contains(&b)) // CGNAT 100.64.0.0/10
                || a == 0
                || a >= 224
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_private_or_special_ip(IpAddr::V4(v4));
            }
            let seg0 = v6.segments()[0];
            v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || (seg0 & 0xfe00) == 0xfc00 // fc00::/7 unique local
                || (seg0 & 0xffc0) == 0xfe80 // fe80::/10 link local
        }
    }
}

/// Validate a webhook URL against SSRF (scheme + host/IP check).
/// Returns `(host, port)` on success.
pub fn validate_webhook_url(raw: &str, allow_private: bool) -> Result<(String, u16), String> {
    let trimmed = raw.trim();
    let (default_port, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        (443u16, r)
    } else if let Some(r) = trimmed.strip_prefix("http://") {
        (80u16, r)
    } else {
        return Err(format!("Unsupported webhook scheme: {}", trimmed));
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() {
        return Err("Webhook URL missing host".to_string());
    }
    // Strip optional userinfo only if needed? Reject userinfo to prevent parser confusion.
    if authority.contains('@') {
        return Err("Webhook URL must not contain userinfo".to_string());
    }
    let (host, port) = if authority.starts_with('[') {
        let Some(end) = authority.find(']') else {
            return Err("Invalid IPv6 bracket in webhook URL".to_string());
        };
        let h = &authority[1..end];
        let p = authority[end + 1..]
            .strip_prefix(':')
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(default_port);
        (h.to_string(), p)
    } else if let Some((h, p_str)) = authority.rsplit_once(':') {
        let p = p_str
            .parse::<u16>()
            .map_err(|_| "Invalid port in webhook URL".to_string())?;
        (h.to_string(), p)
    } else {
        (authority.to_string(), default_port)
    };

    if host.is_empty() {
        return Err("Empty webhook host".to_string());
    }

    if !allow_private {
        let lower = host.to_lowercase();
        if lower == "localhost"
            || lower.ends_with(".localhost")
            || lower.ends_with(".local")
            || lower.ends_with(".internal")
        {
            return Err(format!("Blocked private/local webhook host '{}'", host));
        }
        if let Ok(ip) = host.parse::<IpAddr>()
            && is_private_or_special_ip(ip)
        {
            return Err(format!("Blocked private/special webhook IP '{}'", ip));
        }
    }
    Ok((host, port))
}

fn check_webhook_dns(
    host: &str,
    port: u16,
    allow_private: bool,
) -> Result<Vec<std::net::SocketAddr>, String> {
    if allow_private {
        return Ok(Vec::new());
    }
    let addrs: Vec<_> = (host, port)
        .to_socket_addrs()
        .map_err(|e| format!("DNS resolution failed for {}: {}", host, e))?
        .collect();
    if addrs.is_empty() {
        return Err(format!("No DNS records for {}", host));
    }
    for addr in &addrs {
        if is_private_or_special_ip(addr.ip()) {
            return Err(format!(
                "Blocked SSRF: webhook host '{}' resolved to private IP {}",
                host,
                addr.ip()
            ));
        }
    }
    Ok(addrs)
}

fn sanitize_http_header_ascii(input: &str) -> String {
    let cleaned: String = input
        .chars()
        .map(|c| {
            if c.is_ascii() && !c.is_ascii_control() {
                c
            } else {
                ' '
            }
        })
        .collect();
    let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        "WeChat Notification".to_string()
    } else {
        collapsed
    }
}

/// Outbound webhook dispatcher supporting ntfy.sh, Discord/Slack, and generic JSON webhooks.
pub struct WebhookDispatcher {
    urls: Vec<String>,
    allow_private: bool,
    client: reqwest::Client,
}

impl WebhookDispatcher {
    pub fn new(urls: Vec<String>) -> Self {
        let allow_private = std::env::var("WECHAT_RELAY_ALLOW_PRIVATE_WEBHOOKS")
            .map(|v| v.trim() == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(8))
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap_or_default();
        let mut valid_urls = Vec::new();
        for u in urls {
            match validate_webhook_url(&u, allow_private) {
                Ok(_) => valid_urls.push(u),
                Err(e) => warn!("Ignoring unsafe webhook URL '{}': {}", u, e),
            }
        }
        Self {
            urls: valid_urls,
            allow_private,
            client,
        }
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
                    .map(|d| {
                        format!(
                            "{} (+{})",
                            d.name,
                            d.current_unread.saturating_sub(d.previous_unread)
                        )
                    })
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
                (format!("WeChat: {}", chat_name), preview, "new_messages")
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
            let allow_private = self.allow_private;
            tokio::spawn(async move {
                let (host, port) = match validate_webhook_url(&url, allow_private) {
                    Ok(hp) => hp,
                    Err(e) => {
                        metrics
                            .webhook_failures_total
                            .fetch_add(1, Ordering::Relaxed);
                        warn!("Webhook {} blocked: {}", url, e);
                        return;
                    }
                };
                let pinned_addrs = if !allow_private {
                    let h = host.clone();
                    let dns_ok =
                        tokio::task::spawn_blocking(move || check_webhook_dns(&h, port, false))
                            .await
                            .unwrap_or_else(|e| Err(format!("DNS task error: {}", e)));
                    match dns_ok {
                        Ok(addrs) => Some(addrs),
                        Err(e) => {
                            metrics
                                .webhook_failures_total
                                .fetch_add(1, Ordering::Relaxed);
                            warn!("Webhook {} blocked: {}", url, e);
                            return;
                        }
                    }
                } else {
                    None
                };

                // Pin the validated DNS addresses to prevent DNS rebinding SSRF between check and request
                let pinned_client = if let Some(addrs) = pinned_addrs.filter(|a| !a.is_empty()) {
                    reqwest::Client::builder()
                        .timeout(Duration::from_secs(8))
                        .redirect(reqwest::redirect::Policy::none())
                        .resolve_to_addrs(&host, &addrs)
                        .build()
                        .unwrap_or(client)
                } else {
                    client
                };

                let req = if url.contains("ntfy.sh") || url.contains("/ntfy/") {
                    let safe_title = sanitize_http_header_ascii(&title);
                    pinned_client
                        .post(&url)
                        .header("Title", &safe_title)
                        .header("Tags", "speech_balloon")
                        .body(body)
                } else {
                    pinned_client.post(&url).json(&payload)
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
/// Returns the child handle with `kill_on_drop(true)` so `dns-sd` terminates cleanly when the relay exits.
pub fn spawn_bonjour_advertiser(
    host_name: &str,
    port: u16,
    tls_enabled: bool,
) -> Option<tokio::process::Child> {
    let service_name = format!("WeChat Relay ({})", host_name);
    let port_str = port.to_string();
    let tls_txt = format!("tls={}", if tls_enabled { "1" } else { "0" });
    let ver_txt = format!("version={}", env!("CARGO_PKG_VERSION"));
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
        .kill_on_drop(true)
        .spawn()
    {
        Ok(child) => {
            info!(
                "Bonjour mDNS advertising '{}' as _wechat-relay._tcp on port {}",
                service_name, port_str
            );
            Some(child)
        }
        Err(e) => {
            warn!("Bonjour mDNS advertisement unavailable: {}", e);
            None
        }
    }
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

    #[test]
    fn webhook_ssrf_blocks_private_and_non_http_urls() {
        assert!(validate_webhook_url("ftp://example.com/hook", false).is_err());
        assert!(validate_webhook_url("file:///etc/passwd", false).is_err());
        assert!(validate_webhook_url("http://127.0.0.1:8765/hook", false).is_err());
        assert!(validate_webhook_url("http://localhost:3000/hook", false).is_err());
        assert!(validate_webhook_url("http://10.0.0.1/hook", false).is_err());
        assert!(validate_webhook_url("http://172.16.5.4/hook", false).is_err());
        assert!(validate_webhook_url("http://192.168.1.1/hook", false).is_err());
        assert!(validate_webhook_url("http://169.254.169.254/latest/meta-data", false).is_err());
        assert!(validate_webhook_url("http://100.64.0.1/hook", false).is_err());
        assert!(validate_webhook_url("http://[::1]:8080/hook", false).is_err());
        assert!(validate_webhook_url("http://[fc00::1]/hook", false).is_err());
        assert!(validate_webhook_url("http://[fe80::1]/hook", false).is_err());
        // Public URLs allowed
        assert!(validate_webhook_url("https://ntfy.sh/my-topic", false).is_ok());
        assert!(validate_webhook_url("https://discord.com/api/webhooks/123/abc", false).is_ok());
        // Private URLs allowed when explicitly opted in
        assert!(validate_webhook_url("http://127.0.0.1:9000/hook", true).is_ok());
    }

    #[test]
    fn ntfy_header_sanitizes_unicode_and_control_chars() {
        assert_eq!(
            sanitize_http_header_ascii("WeChat: 张三 (Alice)\r\nInjected"),
            "WeChat: (Alice) Injected"
        );
        assert_eq!(sanitize_http_header_ascii("微信群"), "WeChat Notification");
    }
}
