mod cache;
mod integrations;
mod sync;
mod tls;
mod updater;

use integrations::{
    AuditEntry, AuditLogger, AuthScope, RelayMetrics, WebhookDispatcher, parse_tool_allowlist,
    spawn_bonjour_advertiser,
};

use std::collections::{HashMap, HashSet};
use std::convert::Infallible;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant, SystemTime};

use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{
    ConnectInfo, DefaultBodyLimit, FromRequestParts, Path as AxumPath, Query, State,
};
use axum::http::request::Parts;
use axum::http::{HeaderMap, HeaderName, HeaderValue, StatusCode, header};
use axum::response::sse::{Event as SseEvent, KeepAlive, Sse};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use chrono::Utc;
use clap::Parser;
use futures_util::stream;
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::broadcast;
use tower_http::cors::{AllowOrigin, Any, CorsLayer};
use tracing::{info, warn};
use uuid::Uuid;
use wechat_core::WeChatEngine;
use wechat_protocol::{
    ChatMessage, ChatSession, InvokeRequest, RELAY_PROTOCOL_VERSION, RelayEvent, SequencedEvent,
    ToolResponse, UnreadDelta, WeChatCommand, WsClientMessage, WsServerMessage,
};

use crate::cache::RelayCache;
use crate::sync::{EventLog, IdempotencyCache, ReplayOutcome, detect_network_ips};

const DESKTOP_UI_HTML: &str = include_str!("../web/index.html");
const MEDIA_DIR: &str = "/tmp/wechat-mcp-media";
const MAX_UPLOAD_DIR_BYTES: u64 = 500 * 1024 * 1024;
const MCP_SESSION_TTL: Duration = Duration::from_secs(24 * 60 * 60);
const MCP_SESSION_MAX_ENTRIES: usize = 1000;
const CACHE_MAX_MESSAGES_PER_CHAT: usize = 5000;

fn default_upload_dir() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
    PathBuf::from(home)
        .join("Library")
        .join("Application Support")
        .join("WeChatRelay")
        .join("uploads")
}

fn ensure_upload_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

struct PeerAddr(Option<SocketAddr>);

impl<S: Send + Sync> FromRequestParts<S> for PeerAddr {
    type Rejection = Infallible;

    async fn from_request_parts(parts: &mut Parts, _state: &S) -> Result<Self, Self::Rejection> {
        Ok(PeerAddr(
            parts
                .extensions
                .get::<ConnectInfo<SocketAddr>>()
                .map(|ci| ci.0),
        ))
    }
}

#[derive(Parser, Debug)]
#[command(
    name = "wechat-relay",
    version,
    about = "2-way HTTP + WebSocket WeChat relay server for WeChat Desktop clones & MCP servers"
)]
struct Args {
    /// Address to bind (use 0.0.0.0:8765 for LAN / Tailscale multi-computer access)
    #[arg(long, default_value = "127.0.0.1:8765", env = "WECHAT_RELAY_BIND")]
    bind: SocketAddr,

    /// Optional shared secret token (sent via Authorization: Bearer <token> or ?token=<token>)
    #[arg(long, env = "WECHAT_RELAY_TOKEN")]
    token: Option<String>,

    /// Optional read-only Bearer token (allows reading chats/messages/status/cache, blocks sending/deleting/recalling)
    #[arg(long, env = "WECHAT_RELAY_READONLY_TOKEN")]
    readonly_token: Option<String>,

    /// Optional comma-separated tool allowlist (e.g. "wechat_status,list_recent_chats,fetch_messages_by_chat")
    #[arg(long, env = "WECHAT_RELAY_ALLOWED_TOOLS")]
    allowed_tools: Option<String>,

    /// Outbound webhook URL(s) for push notifications (ntfy.sh, Discord, Slack, or generic JSON; comma-separated or repeatable)
    #[arg(
        long = "webhook-url",
        env = "WECHAT_RELAY_WEBHOOK_URLS",
        value_delimiter = ','
    )]
    webhook_urls: Vec<String>,

    /// Disable local Bonjour (_wechat-relay._tcp) mDNS advertisement
    #[arg(long, default_value_t = false, env = "WECHAT_RELAY_NO_BONJOUR")]
    no_bonjour: bool,

    /// Unread polling interval in milliseconds (0 disables background polling)
    #[arg(long, default_value_t = 3500, env = "WECHAT_RELAY_POLL_MS")]
    poll_interval_ms: u64,

    /// SQLite cache database path for chats & message history
    #[arg(long, env = "WECHAT_RELAY_DB")]
    db_path: Option<PathBuf>,

    /// TTL in hours for temporary uploaded/exported media files (0 disables cleanup)
    #[arg(long, default_value_t = 24, env = "WECHAT_RELAY_MEDIA_TTL_HOURS")]
    media_ttl_hours: u64,

    /// WebSocket & SSE keep-alive heartbeat interval in seconds (keeps Cloudflare Tunnel / NAT alive)
    #[arg(long, default_value_t = 25, env = "WECHAT_RELAY_HEARTBEAT_SECS")]
    heartbeat_secs: u64,

    /// Optional public tunnel/reverse-proxy URL (e.g. https://wechat.example.com) advertised in /health
    #[arg(long, env = "WECHAT_RELAY_PUBLIC_URL")]
    public_url: Option<String>,

    /// Enable native TLS 1.3 encryption (https:// and wss://). Auto-generates a persisted self-signed cert if --tls-cert/--tls-key are omitted
    #[arg(long, env = "WECHAT_RELAY_TLS", default_value_t = false)]
    tls: bool,

    /// Path to PEM TLS certificate (used with --tls-key; implies --tls)
    #[arg(long, env = "WECHAT_RELAY_TLS_CERT")]
    tls_cert: Option<PathBuf>,

    /// Path to PEM TLS private key (used with --tls-cert; implies --tls)
    #[arg(long, env = "WECHAT_RELAY_TLS_KEY")]
    tls_key: Option<PathBuf>,

    /// Enable automatic background self-updates from GitHub Releases (exits cleanly so launchd restarts on new version)
    #[arg(long, env = "WECHAT_RELAY_AUTO_UPDATE", default_value_t = false)]
    auto_update: bool,

    /// Auto-update check interval in minutes (minimum 5, default 60)
    #[arg(long, env = "WECHAT_RELAY_UPDATE_INTERVAL_MINS", default_value_t = 60)]
    update_interval_mins: u64,

    /// GitHub repository for release updates (owner/repo)
    #[arg(long, env = "WECHAT_RELAY_UPDATE_REPO", default_value = updater::DEFAULT_UPDATE_REPO)]
    update_repo: String,

    /// Check for a newer release once, install if available, and exit
    #[arg(long, default_value_t = false)]
    self_update: bool,
}

struct AppState {
    engine: Arc<WeChatEngine>,
    cache: RelayCache,
    event_log: EventLog,
    idempotency: IdempotencyCache,
    events_tx: broadcast::Sender<SequencedEvent>,
    token: Option<String>,
    readonly_token: Option<String>,
    allowed_tools: Option<HashSet<String>>,
    host_name: String,
    started_at: Instant,
    heartbeat_secs: u64,
    public_url: Option<String>,
    tls_enabled: bool,
    tls_fingerprint_sha256: Option<String>,
    auth_limiter: tls::AuthRateLimiter,
    audit: AuditLogger,
    webhooks: WebhookDispatcher,
    metrics: Arc<RelayMetrics>,
    last_http_activity: AtomicU64,
    mcp_sessions: Arc<RwLock<HashMap<String, Instant>>>,
    upload_dir: PathBuf,
    updater: updater::AutoUpdater,
}

impl AppState {
    fn insert_mcp_session(&self, sid: String) {
        let now = Instant::now();
        let mut guard = self.mcp_sessions.write().unwrap_or_else(|e| e.into_inner());
        guard.retain(|_, ts| now.saturating_duration_since(*ts) <= MCP_SESSION_TTL);
        while guard.len() >= MCP_SESSION_MAX_ENTRIES {
            if let Some(oldest_key) = guard
                .iter()
                .min_by_key(|(_, ts)| **ts)
                .map(|(k, _)| k.clone())
            {
                guard.remove(&oldest_key);
            } else {
                break;
            }
        }
        guard.insert(sid, now);
    }

    fn validate_mcp_session(&self, sid: &str) -> bool {
        let now = Instant::now();
        let expired = {
            let guard = self.mcp_sessions.read().unwrap_or_else(|e| e.into_inner());
            match guard.get(sid) {
                Some(ts) => {
                    if now.saturating_duration_since(*ts) <= MCP_SESSION_TTL {
                        return true;
                    }
                    true
                }
                None => return false,
            }
        };
        if expired {
            let mut guard = self.mcp_sessions.write().unwrap_or_else(|e| e.into_inner());
            guard.remove(sid);
        }
        false
    }

    fn remove_mcp_session(&self, sid: &str) {
        let mut guard = self.mcp_sessions.write().unwrap_or_else(|e| e.into_inner());
        guard.remove(sid);
    }
}

#[derive(Deserialize)]
struct TokenQuery {
    token: Option<String>,
}

#[derive(Deserialize)]
struct UpdateCheckQuery {
    apply: Option<bool>,
    force: Option<bool>,
    token: Option<String>,
}

#[derive(Deserialize)]
struct AvatarQuery {
    name: String,
    token: Option<String>,
}

#[derive(Deserialize)]
struct PidTokenQuery {
    pid: Option<i32>,
    token: Option<String>,
}

#[derive(Deserialize)]
struct WsConnectQuery {
    pid: Option<i32>,
    active_chat: Option<String>,
    last_seq: Option<u64>,
    token: Option<String>,
}

#[derive(Deserialize)]
struct SyncQuery {
    pid: Option<i32>,
    active_chat: Option<String>,
    since_seq: Option<u64>,
    force_refresh: Option<bool>,
    token: Option<String>,
}

#[derive(Deserialize)]
struct ChatsQuery {
    limit: Option<usize>,
    unread_only: Option<bool>,
    pid: Option<i32>,
    token: Option<String>,
}

#[derive(Deserialize)]
struct MessagesQuery {
    chat_name: String,
    limit: Option<usize>,
    offset: Option<usize>,
    pid: Option<i32>,
    token: Option<String>,
}

#[derive(Deserialize)]
struct MediaUploadQuery {
    filename: Option<String>,
    token: Option<String>,
}

#[derive(Deserialize)]
struct MediaFileQuery {
    path: String,
    token: Option<String>,
}

#[derive(Deserialize)]
struct CacheSearchQuery {
    q: String,
    pid: Option<i32>,
    limit: Option<usize>,
    token: Option<String>,
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    use sha2::{Digest, Sha256};
    let ha = Sha256::digest(a);
    let hb = Sha256::digest(b);
    let mut diff = 0u8;
    for (x, y) in ha.iter().zip(hb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn extract_client_key(peer: Option<SocketAddr>, headers: &HeaderMap) -> String {
    let allow_proxy_headers = peer.map(|p| p.ip().is_loopback()).unwrap_or(false);
    if allow_proxy_headers {
        for hdr in ["cf-connecting-ip", "x-forwarded-for", "x-real-ip"] {
            if let Some(val) = headers.get(hdr).and_then(|v| v.to_str().ok())
                && let Some(first) = val
                    .split(',')
                    .next()
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty())
            {
                return first.to_string();
            }
        }
    }
    peer.map(|p| p.ip().to_string())
        .unwrap_or_else(|| "direct".to_string())
}

fn is_local_cors_origin(origin: &HeaderValue) -> bool {
    let Ok(s) = origin.to_str() else {
        return false;
    };
    let rest = if let Some(r) = s.strip_prefix("http://") {
        r
    } else if let Some(r) = s.strip_prefix("https://") {
        r
    } else {
        return false;
    };
    let host = match rest.split_once(':') {
        Some((h, port)) => {
            if port.is_empty() || !port.chars().all(|c| c.is_ascii_digit()) {
                return false;
            }
            h
        }
        None => rest,
    };
    host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1"
}

/// Resolve the AuthScope (`Full` or `ReadOnly`) for a request.
/// If neither `--token` nor `--readonly-token` is configured, grants `Full` access.
fn resolve_auth_scope(
    state: &AppState,
    headers: &HeaderMap,
    query_token: Option<&str>,
) -> Option<AuthScope> {
    if state.token.is_none() && state.readonly_token.is_none() {
        return Some(AuthScope::Full);
    }
    if state.token.is_some() && check_auth(&state.token, headers, query_token) {
        return Some(AuthScope::Full);
    }
    if state.readonly_token.is_some() && check_auth(&state.readonly_token, headers, query_token) {
        return Some(AuthScope::ReadOnly);
    }
    None
}

fn check_auth_rate_limited(
    state: &AppState,
    peer: Option<SocketAddr>,
    headers: &HeaderMap,
    query_token: Option<&str>,
) -> Result<AuthScope, StatusCode> {
    if state.token.is_none() && state.readonly_token.is_none() {
        return Ok(AuthScope::Full);
    }
    let client_key = extract_client_key(peer, headers);
    if state.auth_limiter.check_locked(&client_key).is_some() {
        state
            .metrics
            .auth_failures_total
            .fetch_add(1, Ordering::Relaxed);
        return Err(StatusCode::TOO_MANY_REQUESTS);
    }
    if let Some(scope) = resolve_auth_scope(state, headers, query_token) {
        state.auth_limiter.record_success(&client_key);
        Ok(scope)
    } else {
        state
            .metrics
            .auth_failures_total
            .fetch_add(1, Ordering::Relaxed);
        if state.auth_limiter.record_failure(&client_key) {
            warn!(
                "Auth rate limit triggered: temporarily locked out client '{}'",
                client_key
            );
        }
        Err(StatusCode::UNAUTHORIZED)
    }
}

fn check_command_allowed(
    state: &AppState,
    scope: AuthScope,
    cmd: &WeChatCommand,
) -> Result<(), ToolResponse> {
    let tool_name = cmd.tool_name();
    if scope == AuthScope::ReadOnly && !cmd.is_read_only() {
        return Err(ToolResponse::err(
            "forbidden_readonly",
            format!(
                "Tool '{}' is blocked for read-only tokens. Use a full-access token to mutate or send.",
                tool_name
            ),
        ));
    }
    if let Some(ref allowlist) = state.allowed_tools
        && !allowlist.contains(tool_name)
    {
        return Err(ToolResponse::err(
            "forbidden_tool_not_allowed",
            format!(
                "Tool '{}' is not in WECHAT_RELAY_ALLOWED_TOOLS allowlist.",
                tool_name
            ),
        ));
    }
    Ok(())
}

fn check_auth(expected: &Option<String>, headers: &HeaderMap, query_token: Option<&str>) -> bool {
    let Some(secret) = expected else {
        return true;
    };
    if let Some(qt) = query_token
        && constant_time_eq(qt.as_bytes(), secret.as_bytes())
    {
        return true;
    }
    if let Some(hdr_tok) = headers.get("x-relay-token").and_then(|v| v.to_str().ok())
        && constant_time_eq(hdr_tok.trim().as_bytes(), secret.as_bytes())
    {
        return true;
    }
    if let Some(auth) = headers.get("authorization").and_then(|v| v.to_str().ok()) {
        let mut parts = auth.splitn(2, ' ');
        if let (Some(scheme), Some(bearer)) = (parts.next(), parts.next())
            && scheme.eq_ignore_ascii_case("bearer")
            && constant_time_eq(bearer.trim().as_bytes(), secret.as_bytes())
        {
            return true;
        }
    }
    false
}

fn publish_event(state: &AppState, event: RelayEvent) -> SequencedEvent {
    state
        .webhooks
        .dispatch_event(&event, &state.host_name, &state.metrics);
    let sequenced = state.event_log.record(event);
    let _ = state.events_tx.send(sequenced.clone());
    sequenced
}

fn touch_http_activity(state: &AppState) {
    let secs = state.started_at.elapsed().as_secs().max(1);
    state.last_http_activity.store(secs, Ordering::Relaxed);
}

fn has_recent_http_activity(state: &AppState, window_secs: u64) -> bool {
    let last = state.last_http_activity.load(Ordering::Relaxed);
    if last == 0 {
        return false;
    }
    state.started_at.elapsed().as_secs().saturating_sub(last) <= window_secs
}

async fn build_sync_snapshot(
    state: &Arc<AppState>,
    pid: Option<i32>,
    active_chat: Option<String>,
    force_refresh: bool,
    replayed_from_gap: bool,
) -> RelayEvent {
    let instances =
        tokio::task::spawn_blocking(|| wechat_core::vision::find_wechat_instances_enriched(None))
            .await
            .unwrap_or_default();

    let resolved_pid = pid.or_else(|| instances.first().map(|i| i.pid));

    if force_refresh && let Some(target_pid) = resolved_pid {
        let eng = state.engine.clone();
        let res = tokio::task::spawn_blocking(move || {
            eng.execute(WeChatCommand::ListRecentChats {
                limit: 40,
                unread_only: false,
                pid: Some(target_pid),
            })
        })
        .await;
        if let Ok(resp) = res {
            cache_response(&state.cache, "list_recent_chats", Some(target_pid), &resp);
        }
        if let Some(ref chat_name) = active_chat {
            let eng2 = state.engine.clone();
            let chat_clone = chat_name.clone();
            let mres = tokio::task::spawn_blocking(move || {
                eng2.execute(WeChatCommand::FetchMessagesByChat {
                    chat_name: chat_clone,
                    limit: 30,
                    offset: 0,
                    expand_forwarded: false,
                    transcribe_voice: false,
                    pid: Some(target_pid),
                })
            })
            .await;
            if let Ok(mresp) = mres {
                cache_response(
                    &state.cache,
                    "fetch_messages_by_chat",
                    Some(target_pid),
                    &mresp,
                );
            }
        }
    }

    let chats = state.cache.get_chats(resolved_pid).unwrap_or_default();
    let total_unread: u32 = chats
        .iter()
        .filter(|c| c.unread)
        .map(|c| c.unread_count.unwrap_or(1))
        .sum();

    let resolved_chat = active_chat.or_else(|| {
        instances
            .iter()
            .find(|i| Some(i.pid) == resolved_pid)
            .and_then(|i| i.active_chat.clone())
    });

    let messages = if let Some(ref chat_name) = resolved_chat {
        state
            .cache
            .get_messages(resolved_pid, chat_name, 50, 0)
            .unwrap_or_default()
    } else {
        Vec::new()
    };

    RelayEvent::SyncSnapshot {
        pid: resolved_pid,
        instances,
        chats,
        active_chat: resolved_chat,
        messages,
        total_unread,
        latest_seq: state.event_log.latest_seq(),
        replayed_from_gap,
        timestamp: Utc::now(),
    }
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "wechat_relay=info,wechat_core=info".into()),
        )
        .init();

    let args = Args::parse();

    let updater = updater::AutoUpdater::new(updater::UpdateConfig {
        enabled: args.auto_update,
        interval_mins: args.update_interval_mins,
        repo: args.update_repo.clone(),
    });

    if args.self_update {
        match updater.apply_latest_update(false).await {
            Ok(Some(new_ver)) => {
                println!(
                    "Updated wechat-relay from v{} to v{}.",
                    updater::CURRENT_VERSION,
                    new_ver
                );
                std::process::exit(0);
            }
            Ok(None) => {
                println!(
                    "wechat-relay v{} is already up to date.",
                    updater::CURRENT_VERSION
                );
                std::process::exit(0);
            }
            Err(e) => {
                eprintln!("Self-update failed: {}", e);
                std::process::exit(1);
            }
        }
    }

    let engine = Arc::new(WeChatEngine::new());
    let (events_tx, _) = broadcast::channel::<SequencedEvent>(512);
    let heartbeat_secs = args.heartbeat_secs.clamp(5, 90);

    let host_name = std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("USER"))
        .unwrap_or_else(|_| "macos-host".to_string());

    let db_path = args.db_path.unwrap_or_else(|| {
        let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("WeChatRelay")
            .join("cache.db")
    });
    let cache = RelayCache::open(&db_path).expect("Failed to open SQLite relay cache");
    info!("SQLite cache initialized at {}", db_path.display());

    let (lan_ip, tailscale_ip) = detect_network_ips();
    let tls_requested = args.tls || args.tls_cert.is_some() || args.tls_key.is_some();
    let loaded_tls = if tls_requested {
        let mut extra_ips = Vec::new();
        if let Some(ip) = lan_ip.as_deref().and_then(|s| s.parse().ok()) {
            extra_ips.push(ip);
        }
        if let Some(ip) = tailscale_ip.as_deref().and_then(|s| s.parse().ok()) {
            extra_ips.push(ip);
        }
        match tls::load_or_generate_tls(
            args.tls_cert.clone(),
            args.tls_key.clone(),
            &extra_ips,
            &host_name,
        )
        .await
        {
            Ok(t) => Some(t),
            Err(e) => {
                panic!("Failed to initialize TLS: {}", e);
            }
        }
    } else {
        None
    };

    let audit_path = db_path
        .parent()
        .map(|p| p.join("audit.jsonl"))
        .unwrap_or_else(|| PathBuf::from("/tmp/wechat-relay-audit.jsonl"));
    let upload_dir = default_upload_dir();
    let _ = ensure_upload_dir(&upload_dir);
    let audit = AuditLogger::open(audit_path);
    let webhooks = WebhookDispatcher::new(args.webhook_urls.clone());
    let metrics = Arc::new(RelayMetrics::default());
    let allowed_tools = parse_tool_allowlist(args.allowed_tools.as_deref());
    let bonjour_host = host_name.clone();

    let state = Arc::new(AppState {
        engine: engine.clone(),
        cache,
        event_log: EventLog::default(),
        idempotency: IdempotencyCache::default(),
        events_tx: events_tx.clone(),
        token: args.token.clone(),
        readonly_token: args.readonly_token.clone(),
        allowed_tools,
        host_name,
        started_at: Instant::now(),
        heartbeat_secs,
        public_url: args.public_url.clone(),
        tls_enabled: loaded_tls.is_some(),
        tls_fingerprint_sha256: loaded_tls.as_ref().map(|t| t.fingerprint_sha256.clone()),
        auth_limiter: tls::AuthRateLimiter::new(
            10,
            Duration::from_secs(60),
            Duration::from_secs(60),
        ),
        audit,
        webhooks,
        metrics,
        last_http_activity: AtomicU64::new(0),
        mcp_sessions: Arc::new(RwLock::new(HashMap::new())),
        upload_dir: upload_dir.clone(),
        updater: updater.clone(),
    });

    updater.spawn_background_loop();

    let _bonjour_child = if !args.no_bonjour {
        spawn_bonjour_advertiser(&bonjour_host, args.bind.port(), loaded_tls.is_some())
    } else {
        None
    };

    // Spawn periodic heartbeat broadcaster (keeps Cloudflare Tunnel / Tailscale / NAT alive)
    {
        let hb_state = state.clone();
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(hb_state.heartbeat_secs));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                ticker.tick().await;
                if hb_state.events_tx.receiver_count() == 0 {
                    continue;
                }
                let latest_seq = hb_state.event_log.latest_seq();
                let uptime_secs = hb_state.started_at.elapsed().as_secs();
                let _ = hb_state.events_tx.send(SequencedEvent {
                    seq: latest_seq,
                    event: RelayEvent::Heartbeat {
                        latest_seq,
                        uptime_secs,
                        timestamp: Utc::now(),
                    },
                });
            }
        });
    }

    // Spawn periodic TTL cleanup task for uploaded & exported media directories + SQLite cache retention
    {
        let cleanup_state = state.clone();
        let media_ttl_hours = args.media_ttl_hours;
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(15 * 60));
            loop {
                ticker.tick().await;
                let _ = cleanup_state
                    .cache
                    .prune_old_messages(CACHE_MAX_MESSAGES_PER_CHAT);
                if media_ttl_hours > 0 {
                    let ttl = Duration::from_secs(media_ttl_hours.saturating_mul(3600));
                    let now = SystemTime::now();
                    for dir in [cleanup_state.upload_dir.as_path(), Path::new(MEDIA_DIR)] {
                        if let Ok(mut rd) = tokio::fs::read_dir(dir).await {
                            while let Ok(Some(entry)) = rd.next_entry().await {
                                if let Ok(meta) = entry.metadata().await
                                    && meta.is_file()
                                    && let Ok(modified) = meta.modified()
                                    && now.duration_since(modified).unwrap_or_default() > ttl
                                {
                                    let _ = tokio::fs::remove_file(entry.path()).await;
                                }
                            }
                        }
                    }
                }
            }
        });
    }

    // Spawn background multi-instance unread poller + instance watcher + heartbeat broadcaster
    if args.poll_interval_ms > 0 {
        let poll_state = state.clone();
        let interval = Duration::from_millis(args.poll_interval_ms.max(1000));
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(interval);
            let mut tick_count: u64 = 0;
            let mut last_pids: Vec<i32> = Vec::new();
            loop {
                ticker.tick().await;
                tick_count += 1;
                if poll_state.events_tx.receiver_count() == 0
                    && !has_recent_http_activity(&poll_state, 30)
                    && !poll_state.webhooks.is_enabled()
                {
                    continue;
                }

                // Discover all running WeChat instances
                let instances = tokio::task::spawn_blocking(|| {
                    wechat_core::vision::find_wechat_instances(None)
                })
                .await
                .unwrap_or_default();

                let mut current_pids: Vec<i32> = instances.iter().map(|i| i.pid).collect();
                current_pids.sort_unstable();

                // Broadcast StatusChanged whenever instances are added or removed
                if current_pids != last_pids {
                    last_pids = current_pids.clone();
                    let enriched = tokio::task::spawn_blocking(|| {
                        let insts = wechat_core::vision::find_wechat_instances_enriched(None);
                        let locked = wechat_core::ffi::is_screen_locked();
                        (insts, locked)
                    })
                    .await;
                    if let Ok((insts, screen_locked)) = enriched {
                        let active_chat = insts.first().and_then(|i| i.active_chat.clone());
                        publish_event(
                            &poll_state,
                            RelayEvent::StatusChanged {
                                active_chat,
                                screen_locked,
                                instances: insts,
                                timestamp: Utc::now(),
                            },
                        );
                    }
                }

                // Poll unread updates for EVERY running WeChat instance independently
                for inst in &instances {
                    let target_pid = inst.pid;
                    let eng = poll_state.engine.clone();
                    let res = tokio::task::spawn_blocking(move || {
                        eng.execute(WeChatCommand::PollUnreadUpdates {
                            reset_baseline: false,
                            pid: Some(target_pid),
                        })
                    })
                    .await;

                    if let Ok(resp) = res
                        && resp.ok
                    {
                        let has_updates = resp
                            .fields
                            .get("has_updates")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        if has_updates || tick_count.is_multiple_of(5) {
                            let chats: Vec<ChatSession> = resp
                                .fields
                                .get("chats")
                                .and_then(|v| serde_json::from_value(v.clone()).ok())
                                .unwrap_or_default();
                            let deltas: Vec<UnreadDelta> = resp
                                .fields
                                .get("deltas")
                                .and_then(|v| serde_json::from_value(v.clone()).ok())
                                .unwrap_or_default();
                            let total_unread = resp
                                .fields
                                .get("total_unread")
                                .and_then(|v| v.as_u64())
                                .unwrap_or(0) as u32;
                            let active_chat = resp
                                .fields
                                .get("active_chat")
                                .and_then(|v| v.as_str())
                                .map(|s| s.to_string())
                                .or_else(|| {
                                    chats.iter().find(|c| c.is_active).map(|c| c.name.clone())
                                });

                            let _ = poll_state.cache.upsert_chats(target_pid, &chats);

                            publish_event(
                                &poll_state,
                                RelayEvent::UnreadUpdate {
                                    pid: Some(target_pid),
                                    chats,
                                    deltas: deltas.clone(),
                                    total_unread,
                                    timestamp: Utc::now(),
                                },
                            );

                            // Active-chat live message diff push:
                            // On unread deltas or every 3rd tick, passively snapshot the active chat's
                            // visible messages (never triggering disruptive Cmd+F GUI searches),
                            // persist to SQLite, and broadcast RelayEvent::NewMessages if any new bubbles appeared.
                            if let Some(active_name) = active_chat
                                && !active_name.trim().is_empty()
                                && (has_updates || tick_count.is_multiple_of(3))
                            {
                                let eng_msg = poll_state.engine.clone();
                                let chat_for_fetch = active_name.clone();
                                let msg_res = tokio::task::spawn_blocking(move || {
                                    eng_msg.snapshot_active_chat_messages(
                                        Some(chat_for_fetch.as_str()),
                                        20,
                                        Some(target_pid),
                                    )
                                })
                                .await;
                                if let Ok(Ok(Some((opened_chat, fetched)))) = msg_res
                                    && let Ok(newly_added) = poll_state.cache.upsert_messages(
                                        target_pid,
                                        &opened_chat,
                                        &fetched,
                                    )
                                    && !newly_added.is_empty()
                                {
                                    publish_event(
                                        &poll_state,
                                        RelayEvent::NewMessages {
                                            pid: Some(target_pid),
                                            chat_name: opened_chat,
                                            messages: newly_added,
                                            timestamp: Utc::now(),
                                        },
                                    );
                                }
                            }
                        }
                    }
                }
            }
        });
    }

    let auth_configured = args.token.is_some() || args.readonly_token.is_some();
    let cors = if auth_configured {
        CorsLayer::new()
            .allow_origin(Any)
            .allow_methods(Any)
            .allow_headers(Any)
            .expose_headers([
                HeaderName::from_static("mcp-session-id"),
                HeaderName::from_static("x-relay-protocol-version"),
            ])
    } else {
        CorsLayer::new()
            .allow_origin(AllowOrigin::predicate(|origin, _| {
                is_local_cors_origin(origin)
            }))
            .allow_methods(Any)
            .allow_headers(Any)
            .expose_headers([
                HeaderName::from_static("mcp-session-id"),
                HeaderName::from_static("x-relay-protocol-version"),
            ])
    };

    let metrics_for_mw = state.metrics.clone();
    let app = Router::new()
        .route("/", get(serve_desktop_ui))
        .route("/manifest.webmanifest", get(serve_pwa_manifest))
        .route("/sw.js", get(serve_pwa_sw))
        .route("/health", get(health_handler))
        .route("/metrics", get(metrics_handler))
        .route("/api/v1/update/status", get(update_status_handler))
        .route("/api/v1/update/check", post(update_check_handler))
        .route("/api/v1/audit", get(audit_handler))
        .route("/api/v1/status", get(status_handler))
        .route("/api/v1/instances", get(instances_handler))
        .route("/api/v1/chats", get(chats_handler))
        .route("/api/v1/messages", get(messages_handler))
        .route("/api/v1/sync", get(sync_handler))
        .route("/api/v1/cache/chats", get(cache_chats_handler))
        .route("/api/v1/cache/messages", get(cache_messages_handler))
        .route("/api/v1/cache/search", get(cache_search_handler))
        .route("/api/v1/cache/stats", get(cache_stats_handler))
        .route("/api/v1/invoke", post(invoke_handler))
        .route(
            "/api/v1/media/upload",
            post(media_upload_handler).layer(DefaultBodyLimit::max(64 * 1024 * 1024)),
        )
        .route("/api/v1/media/file", get(media_file_handler))
        .route("/api/v1/media/{id}", get(media_by_id_handler))
        .route("/api/v1/avatars", get(avatar_handler))
        .route(
            "/mcp",
            post(mcp_http_handler)
                .get(mcp_sse_handler)
                .delete(mcp_delete_handler),
        )
        .route("/ws", get(ws_handler))
        .layer(DefaultBodyLimit::max(4 * 1024 * 1024))
        .layer(cors)
        .with_state(state);

    let tls_enabled_flag = loaded_tls.is_some();
    let app = app.layer(axum::middleware::from_fn(
        move |req: axum::extract::Request, next: axum::middleware::Next| {
            let m = metrics_for_mw.clone();
            async move {
                m.http_requests_total.fetch_add(1, Ordering::Relaxed);
                let mut resp = next.run(req).await;
                let hdrs = resp.headers_mut();
                hdrs.insert(
                    header::X_CONTENT_TYPE_OPTIONS,
                    HeaderValue::from_static("nosniff"),
                );
                hdrs.insert(
                    HeaderName::from_static("x-frame-options"),
                    HeaderValue::from_static("DENY"),
                );
                hdrs.insert(
                    HeaderName::from_static("referrer-policy"),
                    HeaderValue::from_static("no-referrer"),
                );
                hdrs.insert(
                    header::CONTENT_SECURITY_POLICY,
                    HeaderValue::from_static("default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' data: blob:; connect-src 'self' ws: wss:; frame-ancestors 'none'"),
                );
                if tls_enabled_flag {
                    hdrs.insert(
                        header::STRICT_TRANSPORT_SECURITY,
                        HeaderValue::from_static("max-age=31536000; includeSubDomains"),
                    );
                }
                resp
            }
        },
    ));

    let port = args.bind.port();
    let scheme = if loaded_tls.is_some() {
        "https"
    } else {
        "http"
    };
    info!(
        "wechat-relay v{} (protocol v{}) listening on {}://{} (heartbeat: {}s, tls: {})",
        env!("CARGO_PKG_VERSION"),
        RELAY_PROTOCOL_VERSION,
        scheme,
        args.bind,
        heartbeat_secs,
        loaded_tls.is_some()
    );
    if let Some(ref t) = loaded_tls {
        info!(
            "  TLS 1.3 ENABLED ({}, cert: {})",
            if t.self_signed {
                "self-signed"
            } else {
                "custom CA"
            },
            t.cert_path.display()
        );
        info!("  TLS SHA-256 Fingerprint: {}", t.fingerprint_sha256);
    }
    if !args.bind.ip().is_loopback() {
        if let Some(ip) = lan_ip {
            info!(
                "  LAN URL:       {}://{}:{} (Web UI / WS / MCP)",
                scheme, ip, port
            );
        }
        if let Some(ts) = tailscale_ip {
            info!(
                "  Tailscale URL: {}://{}:{} (MagicDNS / Tailnet)",
                scheme, ts, port
            );
        }
    }
    if let Some(ref pub_url) = args.public_url {
        info!("  Public URL:    {}", pub_url);
    } else {
        info!(
            "  Cloudflare Tunnel: cloudflared tunnel --url {}://127.0.0.1:{}",
            scheme, port
        );
    }
    if args.token.is_some() {
        info!(
            "Bearer / X-Relay-Token authentication is ENABLED (brute-force rate limiting active)"
        );
    } else if !args.bind.ip().is_loopback() {
        warn!(
            "Listening on non-loopback address WITHOUT --token! Set --token for LAN/Tailscale/Cloudflare Tunnel."
        );
    }

    if let Some(t) = loaded_tls {
        axum_server::bind_rustls(args.bind, t.config)
            .serve(app.into_make_service_with_connect_info::<SocketAddr>())
            .await
            .expect("TLS relay server error");
    } else {
        let listener = tokio::net::TcpListener::bind(args.bind)
            .await
            .expect("Failed to bind relay address");
        axum::serve(
            listener,
            app.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .await
        .expect("Relay server error");
    }
}

async fn serve_desktop_ui() -> Html<&'static str> {
    Html(DESKTOP_UI_HTML)
}

async fn serve_pwa_manifest() -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "application/manifest+json; charset=utf-8"),
            (header::CACHE_CONTROL, "public, max-age=300"),
        ],
        serde_json::json!({
            "name": "WeChat Relay",
            "short_name": "WeChat Relay",
            "description": "Remote macOS WeChat client powered by WeChat Relay",
            "start_url": "/",
            "display": "standalone",
            "background_color": "#191919",
            "theme_color": "#07C160",
            "icons": [
                {
                    "src": "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 128 128'%3E%3Crect width='128' height='128' rx='28' fill='%2307C160'/%3E%3Ccircle cx='50' cy='58' r='22' fill='%23fff'/%3E%3Ccircle cx='80' cy='74' r='18' fill='%23e8f8ee'/%3E%3C/svg%3E",
                    "sizes": "128x128",
                    "type": "image/svg+xml",
                    "purpose": "any maskable"
                }
            ]
        })
        .to_string(),
    )
}

async fn serve_pwa_sw() -> impl IntoResponse {
    let sw = r#"
const CACHE = 'wechat-relay-v1';
self.addEventListener('install', (e) => { self.skipWaiting(); });
self.addEventListener('activate', (e) => { e.waitUntil(self.clients.claim()); });
self.addEventListener('fetch', (e) => {
  if (e.request.method !== 'GET') return;
  const url = new URL(e.request.url);
  if (url.pathname === '/' || url.pathname === '/manifest.webmanifest') {
    e.respondWith(fetch(e.request).catch(() => caches.match(e.request)));
  }
});
"#;
    (
        [
            (
                header::CONTENT_TYPE,
                "application/javascript; charset=utf-8",
            ),
            (header::CACHE_CONTROL, "no-cache"),
        ],
        sw,
    )
}

async fn metrics_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> Response {
    match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(AuthScope::Full) => {}
        Ok(AuthScope::ReadOnly) => return (StatusCode::FORBIDDEN, "Forbidden").into_response(),
        Err(code) => return (code, "Unauthorized").into_response(),
    }
    let stats = state.cache.stats().ok();
    let cached_chats = stats.as_ref().map(|s| s.total_chats).unwrap_or(0);
    let cached_messages = stats.as_ref().map(|s| s.total_messages).unwrap_or(0);
    let body = state.metrics.render_prometheus(
        state.started_at.elapsed().as_secs(),
        state.events_tx.receiver_count(),
        state.event_log.latest_seq(),
        cached_chats,
        cached_messages,
    );
    (
        [(
            header::CONTENT_TYPE,
            "text/plain; version=0.0.4; charset=utf-8",
        )],
        body,
    )
        .into_response()
}

async fn audit_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> Response {
    match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(AuthScope::Full) => {}
        Ok(AuthScope::ReadOnly) => return (StatusCode::FORBIDDEN, "Forbidden").into_response(),
        Err(code) => return (code, "Unauthorized").into_response(),
    }
    let entries = state.audit.tail(200);
    (
        StatusCode::OK,
        Json(ToolResponse::ok_value(json!({
            "count": entries.len(),
            "entries": entries,
        }))),
    )
        .into_response()
}

async fn health_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    let upd = state.updater.snapshot();
    let auth_required = state.token.is_some() || state.readonly_token.is_some();
    let supplied_creds = q.token.is_some()
        || headers.contains_key("x-relay-token")
        || headers.contains_key("authorization");
    let is_authed = if !auth_required {
        true
    } else if supplied_creds {
        check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()).is_ok()
    } else {
        false
    };
    let tls_fp = if is_authed {
        state.tls_fingerprint_sha256.clone()
    } else {
        None
    };
    let pub_url = if is_authed {
        state.public_url.clone()
    } else {
        None
    };
    (
        [
            (header::CACHE_CONTROL, "no-store"),
            (HeaderName::from_static("x-relay-protocol-version"), "2"),
        ],
        Json(serde_json::json!({
            "ok": true,
            "service": "wechat-relay",
            "version": env!("CARGO_PKG_VERSION"),
            "protocol_version": RELAY_PROTOCOL_VERSION,
            "host": state.host_name,
            "subscribers": state.events_tx.receiver_count(),
            "latest_seq": state.event_log.latest_seq(),
            "heartbeat_secs": state.heartbeat_secs,
            "uptime_secs": state.started_at.elapsed().as_secs(),
            "auth_required": auth_required,
            "tls_enabled": state.tls_enabled,
            "tls_fingerprint_sha256": tls_fp,
            "public_url": pub_url,
            "auto_update": upd.auto_update_enabled,
            "latest_version": upd.latest_version,
            "update_available": upd.update_available,
            "timestamp": Utc::now(),
        })),
    )
}

async fn update_status_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(AuthScope::Full) => {}
        Ok(AuthScope::ReadOnly) => {
            return (
                StatusCode::FORBIDDEN,
                Json(json!({ "ok": false, "error": "Full-access token required" })),
            );
        }
        Err(code) => return (code, Json(json!({ "ok": false, "error": "Unauthorized" }))),
    }
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "update": state.updater.snapshot(),
        })),
    )
}

async fn update_check_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<UpdateCheckQuery>,
) -> impl IntoResponse {
    match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(AuthScope::Full) => {}
        Ok(AuthScope::ReadOnly) => {
            return (
                StatusCode::FORBIDDEN,
                Json(json!({ "ok": false, "error": "Full-access token required" })),
            );
        }
        Err(code) => {
            return (code, Json(json!({ "ok": false, "error": "Unauthorized" })));
        }
    }
    let apply = q.apply.unwrap_or(false);
    let force = q.force.unwrap_or(false);
    if apply {
        match state.updater.apply_latest_update(force).await {
            Ok(Some(new_ver)) => {
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(750)).await;
                    std::process::exit(0);
                });
                (
                    StatusCode::OK,
                    Json(json!({
                        "ok": true,
                        "restarting": true,
                        "updated_to": new_ver,
                        "update": state.updater.snapshot(),
                    })),
                )
            }
            Ok(None) => (
                StatusCode::OK,
                Json(json!({
                    "ok": true,
                    "restarting": false,
                    "message": "Already up to date",
                    "update": state.updater.snapshot(),
                })),
            ),
            Err(e) => (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({
                    "ok": false,
                    "error": e,
                    "update": state.updater.snapshot(),
                })),
            ),
        }
    } else {
        match state.updater.check_for_update().await {
            Ok(st) => (StatusCode::OK, Json(json!({ "ok": true, "update": st }))),
            Err(e) => (
                StatusCode::BAD_GATEWAY,
                Json(json!({
                    "ok": false,
                    "error": e,
                    "update": state.updater.snapshot(),
                })),
            ),
        }
    }
}

async fn sync_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<SyncQuery>,
) -> impl IntoResponse {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (
            code,
            Json(ToolResponse::err(
                "unauthorized",
                "Invalid or missing bearer token.",
            )),
        );
    }
    touch_http_activity(&state);

    let latest_seq = state.event_log.latest_seq();
    let force_refresh = q.force_refresh.unwrap_or(false);

    if let Some(since_seq) = q.since_seq
        && !force_refresh
        && let ReplayOutcome::Events(events) = state.event_log.replay_since(since_seq, q.pid)
    {
        return (
            StatusCode::OK,
            Json(ToolResponse::ok_value(json!({
                "mode": "replay",
                "latest_seq": latest_seq,
                "since_seq": since_seq,
                "events": events,
            }))),
        );
    }

    let snapshot = build_sync_snapshot(
        &state,
        q.pid,
        q.active_chat,
        force_refresh,
        q.since_seq.is_some(),
    )
    .await;

    (
        StatusCode::OK,
        Json(ToolResponse::ok_value(json!({
            "mode": "snapshot",
            "latest_seq": state.event_log.latest_seq(),
            "snapshot": snapshot,
        }))),
    )
}

async fn status_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<PidTokenQuery>,
) -> impl IntoResponse {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => {
            return (
                code,
                Json(ToolResponse::err(
                    "unauthorized",
                    "Invalid or missing bearer token.",
                )),
            );
        }
    };
    let cmd = WeChatCommand::WechatStatus { pid: q.pid };
    if let Err(denied) = check_command_allowed(&state, scope, &cmd) {
        return (StatusCode::FORBIDDEN, Json(denied));
    }
    let eng = state.engine.clone();
    let resp = tokio::task::spawn_blocking(move || eng.execute(cmd))
        .await
        .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    (StatusCode::OK, Json(resp))
}

async fn instances_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => {
            return (
                code,
                Json(ToolResponse::err(
                    "unauthorized",
                    "Invalid or missing bearer token.",
                )),
            );
        }
    };
    let cmd = WeChatCommand::ListWechatInstances {};
    if let Err(denied) = check_command_allowed(&state, scope, &cmd) {
        return (StatusCode::FORBIDDEN, Json(denied));
    }
    let eng = state.engine.clone();
    let resp = tokio::task::spawn_blocking(move || eng.execute(cmd))
        .await
        .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    (StatusCode::OK, Json(resp))
}

async fn chats_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<ChatsQuery>,
) -> impl IntoResponse {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => {
            return (
                code,
                Json(ToolResponse::err(
                    "unauthorized",
                    "Invalid or missing bearer token.",
                )),
            );
        }
    };
    let cmd = WeChatCommand::ListRecentChats {
        limit: q.limit.unwrap_or(20),
        unread_only: q.unread_only.unwrap_or(false),
        pid: q.pid,
    };
    if let Err(denied) = check_command_allowed(&state, scope, &cmd) {
        return (StatusCode::FORBIDDEN, Json(denied));
    }
    let eng = state.engine.clone();
    let resp = tokio::task::spawn_blocking(move || eng.execute(cmd))
        .await
        .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    cache_response(&state.cache, "list_recent_chats", q.pid, &resp);
    (StatusCode::OK, Json(resp))
}

async fn messages_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<MessagesQuery>,
) -> impl IntoResponse {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => {
            return (
                code,
                Json(ToolResponse::err(
                    "unauthorized",
                    "Invalid or missing bearer token.",
                )),
            );
        }
    };
    let cmd = WeChatCommand::FetchMessagesByChat {
        chat_name: q.chat_name,
        limit: q.limit.unwrap_or(20),
        offset: q.offset.unwrap_or(0),
        expand_forwarded: true,
        transcribe_voice: true,
        pid: q.pid,
    };
    if let Err(denied) = check_command_allowed(&state, scope, &cmd) {
        return (StatusCode::FORBIDDEN, Json(denied));
    }
    let eng = state.engine.clone();
    let resp = tokio::task::spawn_blocking(move || eng.execute(cmd))
        .await
        .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    cache_response(&state.cache, "fetch_messages_by_chat", q.pid, &resp);
    (StatusCode::OK, Json(resp))
}

fn cache_response(cache: &RelayCache, tool: &str, requested_pid: Option<i32>, resp: &ToolResponse) {
    if !resp.ok {
        return;
    }
    let pid = resp
        .fields
        .get("pid")
        .and_then(|v| v.as_i64())
        .map(|p| p as i32)
        .or(requested_pid)
        .unwrap_or(0);
    match tool {
        "list_recent_chats" | "poll_unread_updates" => {
            if let Some(chats) = resp
                .fields
                .get("chats")
                .and_then(|v| serde_json::from_value::<Vec<ChatSession>>(v.clone()).ok())
            {
                let _ = cache.upsert_chats(pid, &chats);
            }
        }
        "fetch_messages_by_chat" => {
            if let Some(chat_name) = resp.fields.get("chat_name").and_then(|v| v.as_str())
                && let Some(msgs) = resp
                    .fields
                    .get("messages")
                    .and_then(|v| serde_json::from_value::<Vec<ChatMessage>>(v.clone()).ok())
            {
                let _ = cache.upsert_messages(pid, chat_name, &msgs);
            }
        }
        _ => {}
    }
}

async fn avatar_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<AvatarQuery>,
) -> Response {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (code, "Unauthorized").into_response();
    }
    let trimmed = q.name.trim();
    if trimmed.is_empty() {
        return (StatusCode::BAD_REQUEST, "Missing name").into_response();
    }
    let path = wechat_core::vision::avatar_path(trimmed);
    match tokio::fs::read(&path).await {
        Ok(bytes) => (
            StatusCode::OK,
            [
                (axum::http::header::CONTENT_TYPE, "image/png"),
                (axum::http::header::CACHE_CONTROL, "public, max-age=300"),
            ],
            bytes,
        )
            .into_response(),
        Err(_) => (StatusCode::NOT_FOUND, "Avatar not cached yet").into_response(),
    }
}

async fn cache_chats_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<PidTokenQuery>,
) -> impl IntoResponse {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (
            code,
            Json(ToolResponse::err(
                "unauthorized",
                "Invalid or missing bearer token.",
            )),
        );
    }
    match state.cache.get_chats(q.pid) {
        Ok(chats) => (
            StatusCode::OK,
            Json(ToolResponse::ok_value(json!({
                "cached": true,
                "pid": q.pid,
                "count": chats.len(),
                "chats": chats,
            }))),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ToolResponse::err("cache_error", e.to_string())),
        ),
    }
}

async fn cache_messages_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<MessagesQuery>,
) -> impl IntoResponse {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (
            code,
            Json(ToolResponse::err(
                "unauthorized",
                "Invalid or missing bearer token.",
            )),
        );
    }
    let limit = q.limit.unwrap_or(50);
    let offset = q.offset.unwrap_or(0);
    match state.cache.get_messages(q.pid, &q.chat_name, limit, offset) {
        Ok(messages) => (
            StatusCode::OK,
            Json(ToolResponse::ok_value(json!({
                "cached": true,
                "pid": q.pid,
                "chat_name": q.chat_name,
                "count": messages.len(),
                "messages": messages,
            }))),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ToolResponse::err("cache_error", e.to_string())),
        ),
    }
}

async fn cache_search_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<CacheSearchQuery>,
) -> impl IntoResponse {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (
            code,
            Json(ToolResponse::err(
                "unauthorized",
                "Invalid or missing bearer token.",
            )),
        );
    }
    let limit = q.limit.unwrap_or(50);
    match state.cache.search_messages(q.pid, &q.q, limit) {
        Ok(hits) => (
            StatusCode::OK,
            Json(ToolResponse::ok_value(json!({
                "cached": true,
                "pid": q.pid,
                "query": q.q,
                "count": hits.len(),
                "hits": hits,
            }))),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ToolResponse::err("cache_error", e.to_string())),
        ),
    }
}

async fn cache_stats_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (
            code,
            Json(ToolResponse::err(
                "unauthorized",
                "Invalid or missing bearer token.",
            )),
        );
    }
    match state.cache.stats() {
        Ok(stats) => (
            StatusCode::OK,
            Json(ToolResponse::ok_value(serde_json::to_value(stats).unwrap())),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ToolResponse::err("cache_error", e.to_string())),
        ),
    }
}

async fn invoke_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
    Json(req): Json<InvokeRequest>,
) -> impl IntoResponse {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => {
            return (
                code,
                Json(ToolResponse::err(
                    "unauthorized",
                    "Invalid or missing bearer token (or temporarily rate-limited).",
                )),
            );
        }
    };
    let client_key = extract_client_key(peer.0, &headers);
    if let Err(denied) = check_command_allowed(&state, scope, &req.command) {
        state.audit.record(&AuditEntry {
            timestamp: Utc::now(),
            client: client_key,
            scope,
            tool: req.command.tool_name().to_string(),
            read_only: req.command.is_read_only(),
            ok: false,
            error_code: denied.error_code.clone(),
            pid: req.command.pid(),
        });
        return (StatusCode::FORBIDDEN, Json(denied));
    }
    touch_http_activity(&state);

    let request_id = req.request_id.unwrap_or_else(|| Uuid::new_v4().to_string());
    let idempotency_key = req.idempotency_key.or_else(|| {
        headers
            .get("idempotency-key")
            .and_then(|v| v.to_str().ok())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    });
    let resp = execute_and_broadcast(
        &state,
        request_id,
        idempotency_key,
        req.command,
        scope,
        client_key,
    )
    .await;
    (StatusCode::OK, Json(resp))
}

async fn execute_and_broadcast(
    state: &Arc<AppState>,
    request_id: String,
    idempotency_key: Option<String>,
    command: WeChatCommand,
    scope: AuthScope,
    client_key: String,
) -> ToolResponse {
    state
        .metrics
        .tool_invocations_total
        .fetch_add(1, Ordering::Relaxed);
    if let Some(ref key) = idempotency_key
        && let Some(cached) = state.idempotency.get(key)
    {
        return cached;
    }

    let tool_name = command.tool_name().to_string();
    let is_ro = command.is_read_only();
    let requested_pid = command.pid();
    let sent_info = match &command {
        WeChatCommand::ReplyToMessagesByChat {
            chat_name,
            messages,
            file_paths,
            ..
        } => Some((chat_name.clone(), messages.clone(), file_paths.len())),
        _ => None,
    };

    let eng = state.engine.clone();
    let resp = tokio::task::spawn_blocking(move || eng.execute(command))
        .await
        .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    if !resp.ok {
        state
            .metrics
            .tool_errors_total
            .fetch_add(1, Ordering::Relaxed);
    }
    state.audit.record(&AuditEntry {
        timestamp: Utc::now(),
        client: client_key,
        scope,
        tool: tool_name.clone(),
        read_only: is_ro,
        ok: resp.ok,
        error_code: resp.error_code.clone(),
        pid: requested_pid,
    });

    let resolved_pid = resp
        .fields
        .get("pid")
        .and_then(|v| v.as_i64())
        .map(|p| p as i32)
        .or(requested_pid);

    cache_response(&state.cache, &tool_name, resolved_pid, &resp);

    if let Some(key) = idempotency_key
        && resp.ok
    {
        state.idempotency.insert(key, resp.clone());
    }

    publish_event(
        state,
        RelayEvent::ToolExecuted {
            request_id,
            tool: tool_name,
            pid: resolved_pid,
            ok: resp.ok,
            timestamp: Utc::now(),
        },
    );

    if resp.ok
        && let Some((chat_name, messages, file_count)) = sent_info
    {
        publish_event(
            state,
            RelayEvent::MessageSent {
                pid: resolved_pid,
                chat_name,
                messages,
                file_count,
                timestamp: Utc::now(),
            },
        );
    }

    resp
}

async fn ws_handler(
    ws: WebSocketUpgrade,
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<WsConnectQuery>,
) -> impl IntoResponse {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => return code.into_response(),
    };
    let client_key = extract_client_key(peer.0, &headers);
    let initial_pid = q.pid;
    let initial_chat = q.active_chat;
    let initial_last_seq = q.last_seq;
    ws.on_upgrade(move |socket| {
        handle_ws_client(
            socket,
            state,
            initial_pid,
            initial_chat,
            initial_last_seq,
            scope,
            client_key,
        )
    })
}

async fn send_replay_or_snapshot(
    state: &Arc<AppState>,
    reply_tx: &tokio::sync::mpsc::Sender<WsServerMessage>,
    pid: Option<i32>,
    active_chat: Option<String>,
    since_seq: Option<u64>,
    force_refresh: bool,
) {
    if let Some(seq) = since_seq
        && !force_refresh
    {
        match state.event_log.replay_since(seq, pid) {
            ReplayOutcome::Events(events) => {
                for ev in events {
                    let _ = reply_tx
                        .send(WsServerMessage::Event {
                            seq: ev.seq,
                            event: ev.event,
                        })
                        .await;
                }
                return;
            }
            ReplayOutcome::Gap { .. } => {}
        }
    }

    let snapshot =
        build_sync_snapshot(state, pid, active_chat, force_refresh, since_seq.is_some()).await;
    let latest_seq = state.event_log.latest_seq();
    let _ = reply_tx
        .send(WsServerMessage::Event {
            seq: latest_seq,
            event: snapshot,
        })
        .await;
}

async fn handle_ws_client(
    socket: WebSocket,
    state: Arc<AppState>,
    initial_pid: Option<i32>,
    initial_chat: Option<String>,
    initial_last_seq: Option<u64>,
    scope: AuthScope,
    client_key: String,
) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let mut events_rx = state.events_tx.subscribe();
    let subscribed_pid = Arc::new(std::sync::Mutex::new(initial_pid));
    let subscribed_chat = Arc::new(std::sync::Mutex::new(initial_chat.clone()));

    // Send initial Connected event with enriched instances + v2 protocol metadata
    let instances =
        tokio::task::spawn_blocking(|| wechat_core::vision::find_wechat_instances_enriched(None))
            .await
            .unwrap_or_default();

    let latest_seq = state.event_log.latest_seq();
    let welcome = WsServerMessage::Event {
        seq: latest_seq,
        event: RelayEvent::Connected {
            relay_version: env!("CARGO_PKG_VERSION").to_string(),
            protocol_version: RELAY_PROTOCOL_VERSION,
            host_name: state.host_name.clone(),
            instances,
            latest_seq,
            heartbeat_interval_ms: state.heartbeat_secs * 1000,
            timestamp: Utc::now(),
        },
    };
    if let Ok(txt) = serde_json::to_string(&welcome) {
        let _ = ws_tx.send(Message::Text(txt.into())).await;
    }

    let (reply_tx, mut reply_rx) = tokio::sync::mpsc::channel::<WsServerMessage>(128);

    // If client reconnected with ?last_seq=N, immediately replay missed events or push SyncSnapshot
    if let Some(last_seq) = initial_last_seq {
        let st = state.clone();
        let tx = reply_tx.clone();
        let chat = initial_chat.clone();
        tokio::spawn(async move {
            send_replay_or_snapshot(&st, &tx, initial_pid, chat, Some(last_seq), false).await;
        });
    }

    // Writer task: forwards broadcast events (filtered by subscribed_pid), direct RPC results,
    // protocol-level WS Ping keep-alives (for Cloudflare Tunnel / NAT), and auto-heals on lag.
    let sub_pid_writer = subscribed_pid.clone();
    let sub_chat_writer = subscribed_chat.clone();
    let writer_state = state.clone();
    let ping_interval_secs = state.heartbeat_secs;
    let write_task = tokio::spawn(async move {
        let mut ping_ticker = tokio::time::interval(Duration::from_secs(ping_interval_secs));
        ping_ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        // Consume first immediate tick
        ping_ticker.tick().await;

        loop {
            tokio::select! {
                _ = ping_ticker.tick() => {
                    // Protocol-level WebSocket Ping keeps Cloudflare Tunnel & Tailscale NATs open
                    if ws_tx.send(Message::Ping(Vec::new().into())).await.is_err() {
                        break;
                    }
                }
                recv_res = events_rx.recv() => {
                    match recv_res {
                        Ok(seq_ev) => {
                            let filter_pid = *sub_pid_writer.lock().unwrap_or_else(|e| e.into_inner());
                            if let (Some(target), Some(ev_pid)) = (filter_pid, seq_ev.event.pid())
                                && ev_pid != target {
                                    continue;
                                }
                            let msg = WsServerMessage::Event {
                                seq: seq_ev.seq,
                                event: seq_ev.event,
                            };
                            if let Ok(txt) = serde_json::to_string(&msg)
                                && ws_tx.send(Message::Text(txt.into())).await.is_err() {
                                    break;
                                }
                        }
                        Err(broadcast::error::RecvError::Lagged(skipped)) => {
                            warn!("WebSocket client lagged by {} events; sending self-healing SyncSnapshot", skipped);
                            let filter_pid = *sub_pid_writer.lock().unwrap_or_else(|e| e.into_inner());
                            let active_chat = sub_chat_writer.lock().unwrap_or_else(|e| e.into_inner()).clone();
                            let snapshot = build_sync_snapshot(&writer_state, filter_pid, active_chat, false, true).await;
                            let msg = WsServerMessage::Event {
                                seq: writer_state.event_log.latest_seq(),
                                event: snapshot,
                            };
                            if let Ok(txt) = serde_json::to_string(&msg)
                                && ws_tx.send(Message::Text(txt.into())).await.is_err() {
                                    break;
                                }
                        }
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                }
                direct = reply_rx.recv() => {
                    match direct {
                        Some(direct) => {
                            if let Ok(txt) = serde_json::to_string(&direct)
                                && ws_tx.send(Message::Text(txt.into())).await.is_err() {
                                    break;
                                }
                        }
                        None => break,
                    }
                }
            }
        }
    });

    // Reader loop: handles client Invoke / Subscribe / Sync / Ping frames
    while let Some(Ok(frame)) = ws_rx.next().await {
        match frame {
            Message::Text(txt) => match serde_json::from_str::<WsClientMessage>(&txt) {
                Ok(WsClientMessage::Ping) => {
                    let _ = reply_tx
                        .send(WsServerMessage::Pong {
                            server_time: Some(Utc::now()),
                            latest_seq: state.event_log.latest_seq(),
                        })
                        .await;
                }
                Ok(WsClientMessage::Subscribe {
                    pid,
                    active_chat,
                    last_seq,
                }) => {
                    *subscribed_pid.lock().unwrap_or_else(|e| e.into_inner()) = pid;
                    if active_chat.is_some() {
                        *subscribed_chat.lock().unwrap_or_else(|e| e.into_inner()) =
                            active_chat.clone();
                    }
                    let current_chat = subscribed_chat
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .clone();
                    let latest = state.event_log.latest_seq();
                    let _ = reply_tx
                        .send(WsServerMessage::Event {
                            seq: latest,
                            event: RelayEvent::Subscribed {
                                pid,
                                active_chat: current_chat.clone(),
                                latest_seq: latest,
                                timestamp: Utc::now(),
                            },
                        })
                        .await;
                    if let Some(seq) = last_seq {
                        let st = state.clone();
                        let tx = reply_tx.clone();
                        tokio::spawn(async move {
                            send_replay_or_snapshot(&st, &tx, pid, current_chat, Some(seq), false)
                                .await;
                        });
                    }
                }
                Ok(WsClientMessage::Sync {
                    request_id,
                    pid,
                    active_chat,
                    since_seq,
                    force_refresh,
                }) => {
                    let effective_pid =
                        pid.or_else(|| *subscribed_pid.lock().unwrap_or_else(|e| e.into_inner()));
                    let effective_chat = active_chat.or_else(|| {
                        subscribed_chat
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .clone()
                    });
                    let st = state.clone();
                    let tx = reply_tx.clone();
                    tokio::spawn(async move {
                        send_replay_or_snapshot(
                            &st,
                            &tx,
                            effective_pid,
                            effective_chat,
                            since_seq,
                            force_refresh,
                        )
                        .await;
                        if let Some(req_id) = request_id {
                            let _ = tx
                                .send(WsServerMessage::Result {
                                    request_id: req_id,
                                    response: ToolResponse::ok_value(json!({
                                        "synced": true,
                                        "latest_seq": st.event_log.latest_seq(),
                                    })),
                                })
                                .await;
                        }
                    });
                }
                Ok(WsClientMessage::Invoke {
                    request_id,
                    idempotency_key,
                    mut command,
                }) => {
                    if let Some(sub_pid) = *subscribed_pid.lock().unwrap_or_else(|e| e.into_inner())
                    {
                        command.set_default_pid(sub_pid);
                    }
                    let st = state.clone();
                    let tx = reply_tx.clone();
                    let ck = client_key.clone();
                    tokio::spawn(async move {
                        let response = match check_command_allowed(&st, scope, &command) {
                            Ok(()) => {
                                execute_and_broadcast(
                                    &st,
                                    request_id.clone(),
                                    idempotency_key,
                                    command,
                                    scope,
                                    ck,
                                )
                                .await
                            }
                            Err(denied) => denied,
                        };
                        let _ = tx
                            .send(WsServerMessage::Result {
                                request_id,
                                response,
                            })
                            .await;
                    });
                }
                Err(err) => {
                    let _ = reply_tx
                        .send(WsServerMessage::Error {
                            request_id: None,
                            message: format!("Invalid WS message: {}", err),
                        })
                        .await;
                }
            },
            Message::Close(_) => break,
            _ => {}
        }
    }

    write_task.abort();
}

// ─────────────────────────────────────────────────────────────────────────────
// Media Upload / Download Endpoints (for remote Swift Desktop & MCP clients)
// ─────────────────────────────────────────────────────────────────────────────

fn sanitize_filename(name: &str) -> String {
    let base = Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("upload.bin");
    let clean: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    if clean.is_empty() {
        "upload.bin".to_string()
    } else {
        clean
    }
}

fn guess_content_type(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "m4a" => "audio/mp4",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "ogg" => "audio/ogg",
        "mp4" => "video/mp4",
        "mov" => "video/quicktime",
        "pdf" => "application/pdf",
        "txt" | "md" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

fn validate_upload_extension_and_mime(filename: &str, headers: &HeaderMap) -> Result<(), String> {
    let ext = Path::new(filename)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let allowed_ext = matches!(
        ext.as_str(),
        "png"
            | "jpg"
            | "jpeg"
            | "gif"
            | "webp"
            | "bmp"
            | "heic"
            | "m4a"
            | "mp3"
            | "wav"
            | "ogg"
            | "aac"
            | "flac"
            | "mp4"
            | "mov"
            | "webm"
            | "mkv"
            | "pdf"
            | "txt"
            | "md"
            | "csv"
            | "json"
            | "doc"
            | "docx"
            | "xls"
            | "xlsx"
            | "ppt"
            | "pptx"
            | "zip"
            | "tar"
            | "gz"
            | "bin"
    );
    if !allowed_ext {
        return Err(format!(
            "Unsupported or disallowed file extension '.{}'",
            ext
        ));
    }
    if let Some(ct) = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
    {
        let mime = ct
            .split(';')
            .next()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if matches!(
            mime.as_str(),
            "text/html"
                | "application/xhtml+xml"
                | "image/svg+xml"
                | "application/javascript"
                | "text/javascript"
                | "application/x-sh"
                | "application/x-executable"
        ) {
            return Err(format!("Disallowed upload Content-Type '{}'", mime));
        }
    }
    Ok(())
}

fn enforce_upload_quota(upload_dir: &Path, incoming_bytes: u64, max_bytes: u64) {
    let Ok(rd) = std::fs::read_dir(upload_dir) else {
        return;
    };
    let mut entries: Vec<(PathBuf, u64, SystemTime)> = Vec::new();
    let mut total: u64 = 0;
    for entry in rd.flatten() {
        if let Ok(meta) = entry.metadata()
            && meta.is_file()
        {
            let len = meta.len();
            let mtime = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
            total = total.saturating_add(len);
            entries.push((entry.path(), len, mtime));
        }
    }
    if total.saturating_add(incoming_bytes) <= max_bytes {
        return;
    }
    entries.sort_by_key(|(_, _, mtime)| *mtime);
    for (path, len, _) in entries {
        if total.saturating_add(incoming_bytes) <= max_bytes {
            break;
        }
        if std::fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(len);
        }
    }
}

async fn media_upload_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<MediaUploadQuery>,
    body: Bytes,
) -> impl IntoResponse {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => {
            return (
                code,
                Json(
                    json!({"ok": false, "error_code": "unauthorized", "error": "Invalid or missing bearer token."}),
                ),
            );
        }
    };
    if scope == AuthScope::ReadOnly {
        return (
            StatusCode::FORBIDDEN,
            Json(
                json!({"ok": false, "error_code": "forbidden_readonly", "error": "Media upload requires a full-access token."}),
            ),
        );
    }
    if body.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(
                json!({"ok": false, "error_code": "empty_body", "error": "Upload body is empty."}),
            ),
        );
    }

    let safe_name = sanitize_filename(q.filename.as_deref().unwrap_or("upload.bin"));
    if let Err(msg) = validate_upload_extension_and_mime(&safe_name, &headers) {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error_code": "invalid_file_type", "error": msg})),
        );
    }

    if let Err(e) = ensure_upload_dir(&state.upload_dir) {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error_code": "io_error", "error": e.to_string()})),
        );
    }

    let quota_dir = state.upload_dir.clone();
    let incoming_len = body.len() as u64;
    let _ = tokio::task::spawn_blocking(move || {
        enforce_upload_quota(&quota_dir, incoming_len, MAX_UPLOAD_DIR_BYTES);
    })
    .await;

    let id = Uuid::new_v4().to_string();
    let stored_name = format!("{}_{}", id, safe_name);
    let dest = state.upload_dir.join(&stored_name);

    if let Err(e) = tokio::fs::write(&dest, &body).await {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error_code": "io_error", "error": e.to_string()})),
        );
    }

    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "id": stored_name,
            "filename": safe_name,
            "path": dest.to_string_lossy(),
            "size": body.len(),
            "url": format!("/api/v1/media/{}", stored_name),
        })),
    )
}

async fn media_by_id_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (code, "Unauthorized").into_response();
    }
    let safe = sanitize_filename(&id);
    let candidate = state.upload_dir.join(&safe);
    let canon = match tokio::fs::canonicalize(&candidate).await {
        Ok(p) => p,
        Err(_) => return (StatusCode::NOT_FOUND, "File not found").into_response(),
    };
    let root = match tokio::fs::canonicalize(&state.upload_dir).await {
        Ok(r) => r,
        Err(_) => return (StatusCode::NOT_FOUND, "File not found").into_response(),
    };
    if !canon.starts_with(&root) {
        return (StatusCode::FORBIDDEN, "Invalid media path").into_response();
    }
    serve_local_file(&canon).await
}

async fn media_file_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<MediaFileQuery>,
) -> Response {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (code, "Unauthorized").into_response();
    }
    let requested = PathBuf::from(&q.path);
    let canon = match tokio::fs::canonicalize(&requested).await {
        Ok(p) => p,
        Err(_) => return (StatusCode::NOT_FOUND, "File not found").into_response(),
    };
    let mut allowed_roots = vec![state.upload_dir.clone()];
    // Only allow MEDIA_DIR (/tmp/wechat-mcp-media) if it is a real directory and NOT a symlink
    if let Ok(meta) = std::fs::symlink_metadata(MEDIA_DIR)
        && !meta.file_type().is_symlink()
        && meta.is_dir()
    {
        allowed_roots.push(PathBuf::from(MEDIA_DIR));
    }
    let is_allowed = allowed_roots.iter().any(|root| {
        std::fs::canonicalize(root)
            .map(|r| canon.starts_with(r))
            .unwrap_or(false)
    });
    if !is_allowed {
        return (
            StatusCode::FORBIDDEN,
            "Path outside allowed media directories",
        )
            .into_response();
    }
    serve_local_file(&canon).await
}

async fn serve_local_file(path: &Path) -> Response {
    match tokio::fs::read(path).await {
        Ok(bytes) => {
            let ct = guess_content_type(path);
            (
                [
                    (header::CONTENT_TYPE, ct),
                    (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
                ],
                bytes,
            )
                .into_response()
        }
        Err(_) => (StatusCode::NOT_FOUND, "File not found").into_response(),
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Direct MCP Streamable HTTP JSON-RPC Endpoint (/mcp)
// ─────────────────────────────────────────────────────────────────────────────

async fn handle_mcp_single_request(
    state: &Arc<AppState>,
    peer: Option<SocketAddr>,
    headers: &HeaderMap,
    scope: AuthScope,
    req: &Value,
) -> (Option<Value>, Option<String>) {
    // JSON-RPC notifications (e.g. notifications/initialized) omit `id` and expect no response body
    let Some(id) = req.get("id").cloned() else {
        return (None, None);
    };
    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = req.get("params").cloned().unwrap_or_else(|| json!({}));

    let mut new_session_id: Option<String> = None;
    let resp = match method {
        "initialize" => {
            let sid = Uuid::new_v4().to_string();
            state.insert_mcp_session(sid.clone());
            new_session_id = Some(sid);
            let requested_ver = params.get("protocolVersion").and_then(|v| v.as_str());
            let negotiated = wechat_protocol::negotiate_mcp_protocol_version(requested_ver);
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": negotiated,
                    "capabilities": {
                        "tools": { "listChanged": false },
                        "resources": { "subscribe": false, "listChanged": false },
                        "prompts": { "listChanged": false }
                    },
                    "serverInfo": { "name": "wechat-relay-mcp", "version": env!("CARGO_PKG_VERSION") },
                    "instructions": "WeChat Relay Streamable HTTP MCP endpoint. Supports all 32 live WeChat tools, 3 instant SQLite cache tools (list_cached_chats, get_cached_messages, search_cached_messages), MCP resources (wechat://...), and workflow prompts."
                }
            })
        }
        "ping" => json!({ "jsonrpc": "2.0", "id": id, "result": {} }),
        "tools/list" => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "tools": wechat_protocol::all_mcp_tools()
            }
        }),
        "resources/list" => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "resources": wechat_protocol::all_mcp_resources()
            }
        }),
        "resources/templates/list" => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "resourceTemplates": wechat_protocol::all_mcp_resource_templates()
            }
        }),
        "resources/read" => {
            let uri = params.get("uri").and_then(|v| v.as_str()).unwrap_or("");
            match read_mcp_resource(state, uri).await {
                Ok(text) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "contents": [{
                            "uri": uri,
                            "mimeType": "application/json",
                            "text": text
                        }]
                    }
                }),
                Err(msg) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": { "code": -32002, "message": msg }
                }),
            }
        }
        "prompts/list" => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "prompts": wechat_protocol::all_mcp_prompts()
            }
        }),
        "prompts/get" => {
            let name = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let args = params
                .get("arguments")
                .cloned()
                .unwrap_or_else(|| json!({}));
            match wechat_protocol::render_mcp_prompt(name, &args) {
                Some(rendered) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": rendered
                }),
                None => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": { "code": -32602, "message": format!("Unknown prompt: {}", name) }
                }),
            }
        }
        "tools/call" => {
            let tool_name = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let arguments = params
                .get("arguments")
                .cloned()
                .unwrap_or_else(|| json!({}));
            touch_http_activity(state);

            // Instant zero-GUI SQLite cache tools (still subject to WECHAT_RELAY_ALLOWED_TOOLS)
            if matches!(
                tool_name,
                "list_cached_chats" | "get_cached_messages" | "search_cached_messages"
            ) && let Some(ref allowlist) = state.allowed_tools
                && !allowlist.contains(tool_name)
            {
                let denied = ToolResponse::err(
                    "forbidden_tool_not_allowed",
                    format!(
                        "Tool '{}' is not in WECHAT_RELAY_ALLOWED_TOOLS allowlist.",
                        tool_name
                    ),
                );
                let result_val = wechat_protocol::build_mcp_tool_result(&denied);
                return (
                    Some(json!({ "jsonrpc": "2.0", "id": id, "result": result_val })),
                    new_session_id,
                );
            }
            if let Some(cache_resp) = execute_cache_mcp_tool(state, tool_name, &arguments) {
                let result_val = wechat_protocol::build_mcp_tool_result(&cache_resp);
                json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": result_val
                })
            } else {
                let tagged = json!({ "tool": tool_name, "args": arguments });
                match serde_json::from_value::<WeChatCommand>(tagged) {
                    Ok(cmd) => {
                        let req_id = Uuid::new_v4().to_string();
                        let idem_key = headers
                            .get("idempotency-key")
                            .and_then(|v| v.to_str().ok())
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty());
                        let client_key = extract_client_key(peer, headers);
                        let tool_resp = match check_command_allowed(state, scope, &cmd) {
                            Ok(()) => {
                                execute_and_broadcast(
                                    state, req_id, idem_key, cmd, scope, client_key,
                                )
                                .await
                            }
                            Err(denied) => denied,
                        };
                        let result_val = wechat_protocol::build_mcp_tool_result(&tool_resp);
                        json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "result": result_val
                        })
                    }
                    Err(e) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "error": { "code": -32602, "message": format!("Invalid arguments for '{}': {}", tool_name, e) }
                    }),
                }
            }
        }
        other => json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": -32601, "message": format!("Method not found: {}", other) }
        }),
    };

    (Some(resp), new_session_id)
}

fn execute_cache_mcp_tool(
    state: &AppState,
    tool_name: &str,
    arguments: &Value,
) -> Option<ToolResponse> {
    match tool_name {
        "list_cached_chats" => {
            let pid = arguments
                .get("pid")
                .and_then(|v| v.as_i64())
                .map(|n| n as i32);
            let unread_only = arguments
                .get("unread_only")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let limit = arguments
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(50) as usize;
            match state.cache.get_chats(pid) {
                Ok(mut chats) => {
                    if unread_only {
                        chats.retain(|c| c.unread || c.unread_count.unwrap_or(0) > 0);
                    }
                    chats.truncate(limit);
                    Some(ToolResponse::ok_value(json!({
                        "source": "sqlite_cache",
                        "count": chats.len(),
                        "chats": chats,
                    })))
                }
                Err(e) => Some(ToolResponse::err("cache_error", e.to_string())),
            }
        }
        "get_cached_messages" => {
            let chat_name = match arguments.get("chat_name").and_then(|v| v.as_str()) {
                Some(s) if !s.trim().is_empty() => s,
                _ => {
                    return Some(ToolResponse::err(
                        "invalid_arguments",
                        "Missing required 'chat_name' string",
                    ));
                }
            };
            let pid = arguments
                .get("pid")
                .and_then(|v| v.as_i64())
                .map(|n| n as i32);
            let limit = arguments
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(50) as usize;
            let offset = arguments
                .get("offset")
                .and_then(|v| v.as_u64())
                .unwrap_or(0) as usize;
            match state.cache.get_messages(pid, chat_name, limit, offset) {
                Ok(messages) => Some(ToolResponse::ok_value(json!({
                    "source": "sqlite_cache",
                    "chat_name": chat_name,
                    "count": messages.len(),
                    "messages": messages,
                }))),
                Err(e) => Some(ToolResponse::err("cache_error", e.to_string())),
            }
        }
        "search_cached_messages" => {
            let query = match arguments.get("query").and_then(|v| v.as_str()) {
                Some(s) if !s.trim().is_empty() => s,
                _ => {
                    return Some(ToolResponse::err(
                        "invalid_arguments",
                        "Missing required 'query' string",
                    ));
                }
            };
            let pid = arguments
                .get("pid")
                .and_then(|v| v.as_i64())
                .map(|n| n as i32);
            let limit = arguments
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(30) as usize;
            match state.cache.search_messages(pid, query, limit) {
                Ok(hits) => Some(ToolResponse::ok_value(json!({
                    "source": "sqlite_cache",
                    "query": query,
                    "count": hits.len(),
                    "hits": hits,
                }))),
                Err(e) => Some(ToolResponse::err("cache_error", e.to_string())),
            }
        }
        _ => None,
    }
}

async fn read_mcp_resource(state: &Arc<AppState>, uri: &str) -> Result<String, String> {
    if uri == "wechat://status" {
        let stats = state.cache.stats().ok();
        let payload = json!({
            "service": "wechat-relay",
            "version": env!("CARGO_PKG_VERSION"),
            "protocol_version": RELAY_PROTOCOL_VERSION,
            "host": state.host_name,
            "tls_enabled": state.tls_enabled,
            "latest_seq": state.event_log.latest_seq(),
            "uptime_secs": state.started_at.elapsed().as_secs(),
            "cache": stats,
        });
        return serde_json::to_string_pretty(&payload).map_err(|e| e.to_string());
    }
    if uri == "wechat://chats" {
        let chats = state.cache.get_chats(None).map_err(|e| e.to_string())?;
        return serde_json::to_string_pretty(&json!({ "count": chats.len(), "chats": chats }))
            .map_err(|e| e.to_string());
    }
    if uri == "wechat://cache/stats" {
        let stats = state.cache.stats().map_err(|e| e.to_string())?;
        return serde_json::to_string_pretty(&stats).map_err(|e| e.to_string());
    }
    if let Some(rest) = uri.strip_prefix("wechat://chats/")
        && let Some(encoded_name) = rest.strip_suffix("/messages")
    {
        let chat_name = wechat_protocol::percent_decode(encoded_name);
        let messages = state
            .cache
            .get_messages(None, &chat_name, 100, 0)
            .map_err(|e| e.to_string())?;
        return serde_json::to_string_pretty(&json!({
            "chat_name": chat_name,
            "count": messages.len(),
            "messages": messages,
        }))
        .map_err(|e| e.to_string());
    }
    if let Some(encoded_q) = uri.strip_prefix("wechat://search/") {
        let query = wechat_protocol::percent_decode(encoded_q);
        let hits = state
            .cache
            .search_messages(None, &query, 50)
            .map_err(|e| e.to_string())?;
        return serde_json::to_string_pretty(&json!({
            "query": query,
            "count": hits.len(),
            "hits": hits,
        }))
        .map_err(|e| e.to_string());
    }
    Err(format!("Unknown WeChat MCP resource URI: {}", uri))
}

async fn mcp_http_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
    Json(payload): Json<Value>,
) -> Response {
    let scope = match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(s) => s,
        Err(code) => {
            return (
                code,
                Json(json!({
                    "jsonrpc": "2.0",
                    "id": payload.get("id").cloned().unwrap_or(Value::Null),
                    "error": {
                        "code": if code == StatusCode::TOO_MANY_REQUESTS { -32003 } else { -32001 },
                        "message": if code == StatusCode::TOO_MANY_REQUESTS { "Too many failed auth attempts; try again later" } else { "Unauthorized" }
                    }
                })),
            )
                .into_response();
        }
    };

    // Validate existing Mcp-Session-Id if present and not an initialize request (single or batch)
    if let Some(sid) = headers.get("mcp-session-id").and_then(|v| v.to_str().ok()) {
        let is_init = if let Some(arr) = payload.as_array() {
            arr.iter().any(|item| {
                item.get("method")
                    .and_then(|v| v.as_str())
                    .map(|m| m == "initialize")
                    .unwrap_or(false)
            })
        } else {
            payload
                .get("method")
                .and_then(|v| v.as_str())
                .map(|m| m == "initialize")
                .unwrap_or(false)
        };
        if !is_init && !state.validate_mcp_session(sid) {
            return (
                StatusCode::NOT_FOUND,
                Json(json!({
                    "jsonrpc": "2.0",
                    "id": payload.get("id").cloned().unwrap_or(Value::Null),
                    "error": { "code": -32004, "message": "Unknown or expired MCP session; call initialize again." }
                })),
            )
                .into_response();
        }
    }

    // Support JSON-RPC 2.0 batching (array of requests) as well as single request objects
    let (body_opt, new_session_id) = if let Some(arr) = payload.as_array() {
        let mut responses = Vec::new();
        let mut init_sid = None;
        for item in arr {
            let (resp_opt, sid) =
                handle_mcp_single_request(&state, peer.0, &headers, scope, item).await;
            if sid.is_some() {
                init_sid = sid;
            }
            if let Some(r) = resp_opt {
                responses.push(r);
            }
        }
        if responses.is_empty() {
            (None, init_sid)
        } else {
            (Some(Value::Array(responses)), init_sid)
        }
    } else {
        handle_mcp_single_request(&state, peer.0, &headers, scope, &payload).await
    };

    let mut response = match body_opt {
        Some(body) => (StatusCode::OK, Json(body)).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    };

    let session_hdr = new_session_id.or_else(|| {
        headers
            .get("mcp-session-id")
            .and_then(|v| v.to_str().ok())
            .map(|s| s.to_string())
    });
    if let Some(sid) = session_hdr
        && let Ok(val) = HeaderValue::from_str(&sid)
    {
        response
            .headers_mut()
            .insert(HeaderName::from_static("mcp-session-id"), val);
    }
    response
}

async fn mcp_sse_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> Response {
    if let Err(code) = check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        return (code, "Unauthorized").into_response();
    }
    if let Some(sid) = headers.get("mcp-session-id").and_then(|v| v.to_str().ok())
        && !state.validate_mcp_session(sid)
    {
        return (StatusCode::NOT_FOUND, "Unknown MCP session").into_response();
    }

    let last_event_id = headers
        .get("last-event-id")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<u64>().ok());

    let backlog: std::collections::VecDeque<SequencedEvent> = match last_event_id {
        Some(since_seq) => match state.event_log.replay_since(since_seq, None) {
            ReplayOutcome::Events(evs) => evs.into(),
            ReplayOutcome::Gap { .. } => std::collections::VecDeque::new(),
        },
        None => std::collections::VecDeque::new(),
    };

    let rx = state.events_tx.subscribe();
    let event_stream = stream::unfold((backlog, rx), |(mut backlog, mut rx)| async move {
        if let Some(ev) = backlog.pop_front() {
            let payload = json!({
                "jsonrpc": "2.0",
                "method": "notifications/wechat/event",
                "params": ev
            });
            let data = serde_json::to_string(&payload).unwrap_or_default();
            return Some((
                Ok::<SseEvent, Infallible>(SseEvent::default().id(ev.seq.to_string()).data(data)),
                (backlog, rx),
            ));
        }
        loop {
            match rx.recv().await {
                Ok(ev) => {
                    let payload = json!({
                        "jsonrpc": "2.0",
                        "method": "notifications/wechat/event",
                        "params": ev
                    });
                    let data = serde_json::to_string(&payload).unwrap_or_default();
                    return Some((
                        Ok::<SseEvent, Infallible>(
                            SseEvent::default().id(ev.seq.to_string()).data(data),
                        ),
                        (backlog, rx),
                    ));
                }
                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                Err(broadcast::error::RecvError::Closed) => return None,
            }
        }
    });

    let mut response = Sse::new(event_stream)
        .keep_alive(
            KeepAlive::new()
                .interval(Duration::from_secs(20))
                .text("keep-alive"),
        )
        .into_response();
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("no-cache, no-transform"),
    );
    response.headers_mut().insert(
        HeaderName::from_static("x-accel-buffering"),
        HeaderValue::from_static("no"),
    );
    response
}

async fn mcp_delete_handler(
    State(state): State<Arc<AppState>>,
    peer: PeerAddr,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> Response {
    match check_auth_rate_limited(&state, peer.0, &headers, q.token.as_deref()) {
        Ok(AuthScope::Full) => {}
        Ok(AuthScope::ReadOnly) => return (StatusCode::FORBIDDEN, "Forbidden").into_response(),
        Err(code) => return (code, "Unauthorized").into_response(),
    }
    if let Some(sid) = headers.get("mcp-session-id").and_then(|v| v.to_str().ok()) {
        state.remove_mcp_session(sid);
    }
    StatusCode::NO_CONTENT.into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_test_state(token: Option<&str>, readonly_token: Option<&str>) -> Arc<AppState> {
        let tmp_dir = std::env::temp_dir().join(format!("wechat-relay-test-{}", Uuid::new_v4()));
        let _ = std::fs::create_dir_all(&tmp_dir);
        let cache = RelayCache::open(tmp_dir.join("cache.db")).unwrap();
        let (events_tx, _) = broadcast::channel::<SequencedEvent>(16);
        let updater = updater::AutoUpdater::new(updater::UpdateConfig {
            enabled: false,
            interval_mins: 60,
            repo: updater::DEFAULT_UPDATE_REPO.to_string(),
        });
        Arc::new(AppState {
            engine: Arc::new(WeChatEngine::new()),
            cache,
            event_log: EventLog::default(),
            idempotency: IdempotencyCache::default(),
            events_tx,
            token: token.map(|s| s.to_string()),
            readonly_token: readonly_token.map(|s| s.to_string()),
            allowed_tools: None,
            host_name: "test-host".to_string(),
            started_at: Instant::now(),
            heartbeat_secs: 25,
            public_url: Some("https://relay.example.com".to_string()),
            tls_enabled: true,
            tls_fingerprint_sha256: Some("aa:bb:cc".to_string()),
            auth_limiter: tls::AuthRateLimiter::new(
                2,
                Duration::from_secs(60),
                Duration::from_secs(60),
            ),
            audit: AuditLogger::open(tmp_dir.join("audit.jsonl")),
            webhooks: WebhookDispatcher::new(vec![]),
            metrics: Arc::new(RelayMetrics::default()),
            last_http_activity: AtomicU64::new(0),
            mcp_sessions: Arc::new(RwLock::new(HashMap::new())),
            upload_dir: tmp_dir.join("uploads"),
            updater,
        })
    }

    #[tokio::test]
    async fn mcp_query_readonly_token_cannot_escalate_to_full() {
        let state = build_test_state(Some("full-secret"), Some("ro-secret"));
        let headers = HeaderMap::new();
        let payload = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "reply_to_messages_by_chat",
                "arguments": {
                    "chat_name": "Emily",
                    "messages": ["should be blocked"]
                }
            }
        });
        let resp = mcp_http_handler(
            State(state),
            PeerAddr(Some("127.0.0.1:12345".parse().unwrap())),
            headers,
            Query(TokenQuery {
                token: Some("ro-secret".to_string()),
            }),
            Json(payload),
        )
        .await;
        assert_eq!(resp.status(), StatusCode::OK);
        let bytes = axum::body::to_bytes(resp.into_body(), 64 * 1024)
            .await
            .unwrap();
        let v: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(v["result"]["isError"], Value::Bool(true));
        let text = v["result"]["content"][0]["text"].as_str().unwrap_or("");
        assert!(text.contains("forbidden_readonly"), "got: {}", text);
    }

    #[tokio::test]
    async fn health_hides_sensitive_fields_when_unauthenticated() {
        let state = build_test_state(None, Some("ro-only"));
        let peer = std::net::SocketAddr::from(([127, 0, 0, 1], 12345));
        let resp = health_handler(
            State(state.clone()),
            PeerAddr(Some(peer)),
            HeaderMap::new(),
            Query(TokenQuery { token: None }),
        )
        .await
        .into_response();
        let bytes = axum::body::to_bytes(resp.into_body(), 64 * 1024)
            .await
            .unwrap();
        let v: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(v["auth_required"], Value::Bool(true));
        assert!(v["tls_fingerprint_sha256"].is_null());
        assert!(v["public_url"].is_null());

        let authed = health_handler(
            State(state),
            PeerAddr(Some(peer)),
            HeaderMap::new(),
            Query(TokenQuery {
                token: Some("ro-only".to_string()),
            }),
        )
        .await
        .into_response();
        let bytes2 = axum::body::to_bytes(authed.into_body(), 64 * 1024)
            .await
            .unwrap();
        let v2: Value = serde_json::from_slice(&bytes2).unwrap();
        assert_eq!(v2["tls_fingerprint_sha256"], json!("aa:bb:cc"));
        assert_eq!(v2["public_url"], json!("https://relay.example.com"));
    }

    #[test]
    fn extract_client_key_blocks_remote_spoofing() {
        let mut headers = HeaderMap::new();
        headers.insert("x-forwarded-for", HeaderValue::from_static("1.2.3.4"));
        let remote: SocketAddr = "203.0.113.9:5555".parse().unwrap();
        assert_eq!(extract_client_key(Some(remote), &headers), "203.0.113.9");
        let loopback: SocketAddr = "127.0.0.1:5555".parse().unwrap();
        assert_eq!(extract_client_key(Some(loopback), &headers), "1.2.3.4");
    }

    #[test]
    fn local_cors_origin_allows_localhost_only() {
        assert!(is_local_cors_origin(&HeaderValue::from_static(
            "http://127.0.0.1:8765"
        )));
        assert!(is_local_cors_origin(&HeaderValue::from_static(
            "https://localhost:3000"
        )));
        assert!(is_local_cors_origin(&HeaderValue::from_static(
            "http://localhost"
        )));
        assert!(!is_local_cors_origin(&HeaderValue::from_static(
            "https://evil.example.com"
        )));
        assert!(!is_local_cors_origin(&HeaderValue::from_static(
            "http://localhost.evil.com"
        )));
    }

    #[test]
    fn mcp_sessions_bounded_to_max_entries() {
        let state = build_test_state(None, None);
        for i in 0..(MCP_SESSION_MAX_ENTRIES + 25) {
            state.insert_mcp_session(format!("sid-{}", i));
        }
        let len = state.mcp_sessions.read().unwrap().len();
        assert!(len <= MCP_SESSION_MAX_ENTRIES);
        assert!(state.validate_mcp_session(&format!("sid-{}", MCP_SESSION_MAX_ENTRIES + 24)));
    }

    #[test]
    fn upload_validation_and_quota_work() {
        let headers = HeaderMap::new();
        assert!(validate_upload_extension_and_mime("photo.png", &headers).is_ok());
        assert!(validate_upload_extension_and_mime("payload.html", &headers).is_err());
        assert!(validate_upload_extension_and_mime("evil.sh", &headers).is_err());

        let mut bad_ct = HeaderMap::new();
        bad_ct.insert(header::CONTENT_TYPE, HeaderValue::from_static("text/html"));
        assert!(validate_upload_extension_and_mime("note.txt", &bad_ct).is_err());

        let dir = std::env::temp_dir().join(format!("wechat-quota-test-{}", Uuid::new_v4()));
        ensure_upload_dir(&dir).unwrap();
        std::fs::write(dir.join("a.bin"), vec![1u8; 60]).unwrap();
        std::thread::sleep(Duration::from_millis(15));
        std::fs::write(dir.join("b.bin"), vec![2u8; 60]).unwrap();
        enforce_upload_quota(&dir, 30, 100);
        assert!(!dir.join("a.bin").exists());
        assert!(dir.join("b.bin").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
