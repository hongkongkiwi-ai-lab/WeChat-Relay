mod cache;

use std::collections::HashSet;
use std::convert::Infallible;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{DefaultBodyLimit, Path as AxumPath, Query, State};
use axum::http::{header, HeaderMap, HeaderName, HeaderValue, StatusCode};
use axum::response::sse::{Event as SseEvent, KeepAlive, Sse};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use chrono::Utc;
use clap::Parser;
use futures_util::stream;
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::sync::broadcast;
use tower_http::cors::{Any, CorsLayer};
use tracing::{info, warn};
use uuid::Uuid;
use wechat_core::WeChatEngine;
use wechat_protocol::{
    ChatMessage, ChatSession, InvokeRequest, RelayEvent, ToolResponse, UnreadDelta, WeChatCommand,
    WsClientMessage, WsServerMessage,
};

use crate::cache::RelayCache;

const DESKTOP_UI_HTML: &str = include_str!("../web/index.html");
const UPLOAD_DIR: &str = "/tmp/wechat-relay-uploads";
const MEDIA_DIR: &str = "/tmp/wechat-mcp-media";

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

    /// Unread polling interval in milliseconds (0 disables background polling)
    #[arg(long, default_value_t = 3500, env = "WECHAT_RELAY_POLL_MS")]
    poll_interval_ms: u64,

    /// SQLite cache database path for chats & message history
    #[arg(long, env = "WECHAT_RELAY_DB")]
    db_path: Option<PathBuf>,

    /// TTL in hours for temporary uploaded/exported media files (0 disables cleanup)
    #[arg(long, default_value_t = 24, env = "WECHAT_RELAY_MEDIA_TTL_HOURS")]
    media_ttl_hours: u64,
}

struct AppState {
    engine: Arc<WeChatEngine>,
    cache: RelayCache,
    events_tx: broadcast::Sender<RelayEvent>,
    token: Option<String>,
    host_name: String,
    mcp_sessions: Arc<std::sync::Mutex<HashSet<String>>>,
}

#[derive(Deserialize)]
struct TokenQuery {
    token: Option<String>,
}

#[derive(Deserialize)]
struct PidTokenQuery {
    pid: Option<i32>,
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
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn check_auth(expected: &Option<String>, headers: &HeaderMap, query_token: Option<&str>) -> bool {
    let Some(secret) = expected else {
        return true;
    };
    if let Some(qt) = query_token {
        if constant_time_eq(qt.as_bytes(), secret.as_bytes()) {
            return true;
        }
    }
    if let Some(auth) = headers.get("authorization").and_then(|v| v.to_str().ok()) {
        let mut parts = auth.splitn(2, ' ');
        if let (Some(scheme), Some(bearer)) = (parts.next(), parts.next()) {
            if scheme.eq_ignore_ascii_case("bearer")
                && constant_time_eq(bearer.trim().as_bytes(), secret.as_bytes())
            {
                return true;
            }
        }
    }
    false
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
    let engine = Arc::new(WeChatEngine::new());
    let (events_tx, _) = broadcast::channel::<RelayEvent>(256);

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

    let state = Arc::new(AppState {
        engine: engine.clone(),
        cache,
        events_tx: events_tx.clone(),
        token: args.token.clone(),
        host_name,
        mcp_sessions: Arc::new(std::sync::Mutex::new(HashSet::new())),
    });

    // Spawn periodic TTL cleanup task for uploaded & exported media directories
    if args.media_ttl_hours > 0 {
        let ttl = Duration::from_secs(args.media_ttl_hours.saturating_mul(3600));
        tokio::spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(15 * 60));
            loop {
                ticker.tick().await;
                let now = SystemTime::now();
                for dir in [UPLOAD_DIR, MEDIA_DIR] {
                    if let Ok(mut rd) = tokio::fs::read_dir(dir).await {
                        while let Ok(Some(entry)) = rd.next_entry().await {
                            if let Ok(meta) = entry.metadata().await {
                                if meta.is_file() {
                                    if let Ok(modified) = meta.modified() {
                                        if now.duration_since(modified).unwrap_or_default() > ttl {
                                            let _ = tokio::fs::remove_file(entry.path()).await;
                                        }
                                    }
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
                if poll_state.events_tx.receiver_count() == 0 {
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
                        let _ = poll_state.events_tx.send(RelayEvent::StatusChanged {
                            active_chat,
                            screen_locked,
                            instances: insts,
                            timestamp: Utc::now(),
                        });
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

                    if let Ok(resp) = res {
                        if resp.ok {
                            let has_updates = resp
                                .fields
                                .get("has_updates")
                                .and_then(|v| v.as_bool())
                                .unwrap_or(false);
                            if has_updates || tick_count % 5 == 0 {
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
                                        chats
                                            .iter()
                                            .find(|c| c.is_active)
                                            .map(|c| c.name.clone())
                                    });

                                let _ = poll_state.cache.upsert_chats(target_pid, &chats);

                                let _ = poll_state.events_tx.send(RelayEvent::UnreadUpdate {
                                    pid: Some(target_pid),
                                    chats,
                                    deltas: deltas.clone(),
                                    total_unread,
                                    timestamp: Utc::now(),
                                });

                                // Active-chat live message diff push:
                                // On unread deltas or every 3rd tick, capture the active chat's visible messages,
                                // persist to SQLite, and broadcast RelayEvent::NewMessages if any new bubbles appeared.
                                if let Some(active_name) = active_chat {
                                    if has_updates || tick_count % 3 == 0 {
                                        let eng_msg = poll_state.engine.clone();
                                        let chat_for_fetch = active_name.clone();
                                        let msg_res = tokio::task::spawn_blocking(move || {
                                            eng_msg.execute(WeChatCommand::FetchMessagesByChat {
                                                chat_name: chat_for_fetch,
                                                limit: 20,
                                                offset: 0,
                                                expand_forwarded: false,
                                                transcribe_voice: false,
                                                pid: Some(target_pid),
                                            })
                                        })
                                        .await;
                                        if let Ok(mresp) = msg_res {
                                            if mresp.ok {
                                                let fetched: Vec<ChatMessage> = mresp
                                                    .fields
                                                    .get("messages")
                                                    .and_then(|v| serde_json::from_value(v.clone()).ok())
                                                    .unwrap_or_default();
                                                if let Ok(newly_added) = poll_state.cache.upsert_messages(
                                                    target_pid,
                                                    &active_name,
                                                    &fetched,
                                                ) {
                                                    if !newly_added.is_empty() {
                                                        let _ = poll_state.events_tx.send(
                                                            RelayEvent::NewMessages {
                                                                pid: Some(target_pid),
                                                                chat_name: active_name,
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
                            }
                        }
                    }
                }
            }
        });
    }

    let cors = CorsLayer::new()
        .allow_origin(Any)
        .allow_methods(Any)
        .allow_headers(Any)
        .expose_headers([HeaderName::from_static("mcp-session-id")]);

    let app = Router::new()
        .route("/", get(serve_desktop_ui))
        .route("/health", get(health_handler))
        .route("/api/v1/status", get(status_handler))
        .route("/api/v1/instances", get(instances_handler))
        .route("/api/v1/chats", get(chats_handler))
        .route("/api/v1/messages", get(messages_handler))
        .route("/api/v1/cache/chats", get(cache_chats_handler))
        .route("/api/v1/cache/messages", get(cache_messages_handler))
        .route("/api/v1/cache/search", get(cache_search_handler))
        .route("/api/v1/cache/stats", get(cache_stats_handler))
        .route("/api/v1/invoke", post(invoke_handler))
        .route("/api/v1/media/upload", post(media_upload_handler))
        .route("/api/v1/media/file", get(media_file_handler))
        .route("/api/v1/media/{id}", get(media_by_id_handler))
        .route(
            "/mcp",
            post(mcp_http_handler)
                .get(mcp_sse_handler)
                .delete(mcp_delete_handler),
        )
        .route("/ws", get(ws_handler))
        .layer(DefaultBodyLimit::max(64 * 1024 * 1024))
        .layer(cors)
        .with_state(state);

    info!(
        "wechat-relay listening on http://{} (WebSocket: ws://{}/ws, MCP HTTP: http://{}/mcp, Web UI: http://{}/)",
        args.bind, args.bind, args.bind, args.bind
    );
    if args.token.is_some() {
        info!("Bearer token authentication is ENABLED");
    } else if !args.bind.ip().is_loopback() {
        warn!("Listening on non-loopback address WITHOUT --token! Consider setting --token for LAN/Tailscale.");
    }

    let listener = tokio::net::TcpListener::bind(args.bind)
        .await
        .expect("Failed to bind relay address");
    axum::serve(listener, app).await.expect("Relay server error");
}

async fn serve_desktop_ui() -> Html<&'static str> {
    Html(DESKTOP_UI_HTML)
}

async fn health_handler(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(serde_json::json!({
        "ok": true,
        "service": "wechat-relay",
        "version": env!("CARGO_PKG_VERSION"),
        "host": state.host_name,
        "subscribers": state.events_tx.receiver_count(),
        "timestamp": Utc::now(),
    }))
}

async fn status_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<PidTokenQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
        );
    }
    let eng = state.engine.clone();
    let pid = q.pid;
    let resp = tokio::task::spawn_blocking(move || {
        eng.execute(WeChatCommand::WechatStatus { pid })
    })
    .await
    .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    (StatusCode::OK, Json(resp))
}

async fn instances_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
        );
    }
    let eng = state.engine.clone();
    let resp = tokio::task::spawn_blocking(move || {
        eng.execute(WeChatCommand::ListWechatInstances {})
    })
    .await
    .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    (StatusCode::OK, Json(resp))
}

async fn chats_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<ChatsQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
        );
    }
    let eng = state.engine.clone();
    let cmd = WeChatCommand::ListRecentChats {
        limit: q.limit.unwrap_or(20),
        unread_only: q.unread_only.unwrap_or(false),
        pid: q.pid,
    };
    let resp = tokio::task::spawn_blocking(move || eng.execute(cmd))
        .await
        .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()));
    cache_response(&state.cache, "list_recent_chats", q.pid, &resp);
    (StatusCode::OK, Json(resp))
}

async fn messages_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<MessagesQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
        );
    }
    let eng = state.engine.clone();
    let cmd = WeChatCommand::FetchMessagesByChat {
        chat_name: q.chat_name,
        limit: q.limit.unwrap_or(20),
        offset: q.offset.unwrap_or(0),
        expand_forwarded: true,
        transcribe_voice: true,
        pid: q.pid,
    };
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
            if let Some(chat_name) = resp.fields.get("chat_name").and_then(|v| v.as_str()) {
                if let Some(msgs) = resp
                    .fields
                    .get("messages")
                    .and_then(|v| serde_json::from_value::<Vec<ChatMessage>>(v.clone()).ok())
                {
                    let _ = cache.upsert_messages(pid, chat_name, &msgs);
                }
            }
        }
        _ => {}
    }
}

async fn cache_chats_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<PidTokenQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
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
    headers: HeaderMap,
    Query(q): Query<MessagesQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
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
    headers: HeaderMap,
    Query(q): Query<CacheSearchQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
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
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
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
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
    Json(req): Json<InvokeRequest>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(ToolResponse::err("unauthorized", "Invalid or missing bearer token.")),
        );
    }

    let request_id = req
        .request_id
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let resp = execute_and_broadcast(&state, request_id, req.command).await;
    (StatusCode::OK, Json(resp))
}

async fn execute_and_broadcast(
    state: &Arc<AppState>,
    request_id: String,
    command: WeChatCommand,
) -> ToolResponse {
    let tool_name = command.tool_name().to_string();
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

    let resolved_pid = resp
        .fields
        .get("pid")
        .and_then(|v| v.as_i64())
        .map(|p| p as i32)
        .or(requested_pid);

    cache_response(&state.cache, &tool_name, resolved_pid, &resp);

    let _ = state.events_tx.send(RelayEvent::ToolExecuted {
        request_id,
        tool: tool_name,
        pid: resolved_pid,
        ok: resp.ok,
        timestamp: Utc::now(),
    });

    if resp.ok {
        if let Some((chat_name, messages, file_count)) = sent_info {
            let _ = state.events_tx.send(RelayEvent::MessageSent {
                pid: resolved_pid,
                chat_name,
                messages,
                file_count,
                timestamp: Utc::now(),
            });
        }
    }

    resp
}

async fn ws_handler(
    ws: WebSocketUpgrade,
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<PidTokenQuery>,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    let initial_pid = q.pid;
    ws.on_upgrade(move |socket| handle_ws_client(socket, state, initial_pid))
}

async fn handle_ws_client(socket: WebSocket, state: Arc<AppState>, initial_pid: Option<i32>) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let mut events_rx = state.events_tx.subscribe();
    let subscribed_pid = Arc::new(std::sync::Mutex::new(initial_pid));

    // Send initial Connected event with enriched instances (including active_chat)
    let instances = tokio::task::spawn_blocking(|| {
        wechat_core::vision::find_wechat_instances_enriched(None)
    })
    .await
    .unwrap_or_default();

    let welcome = WsServerMessage::Event(RelayEvent::Connected {
        relay_version: env!("CARGO_PKG_VERSION").to_string(),
        host_name: state.host_name.clone(),
        instances,
        timestamp: Utc::now(),
    });
    if let Ok(txt) = serde_json::to_string(&welcome) {
        let _ = ws_tx.send(Message::Text(txt.into())).await;
    }

    let (reply_tx, mut reply_rx) = tokio::sync::mpsc::channel::<WsServerMessage>(64);

    // Writer task: forwards both broadcast events (filtered by subscribed_pid) and direct RPC results
    let sub_pid_writer = subscribed_pid.clone();
    let write_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                recv_res = events_rx.recv() => {
                    match recv_res {
                        Ok(ev) => {
                            let filter_pid = *sub_pid_writer.lock().unwrap_or_else(|e| e.into_inner());
                            if let (Some(target), Some(ev_pid)) = (filter_pid, ev.pid()) {
                                if ev_pid != target {
                                    continue;
                                }
                            }
                            let msg = WsServerMessage::Event(ev);
                            if let Ok(txt) = serde_json::to_string(&msg) {
                                if ws_tx.send(Message::Text(txt.into())).await.is_err() {
                                    break;
                                }
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(skipped)) => {
                            warn!("WebSocket client lagged behind broadcast by {} events", skipped);
                            continue;
                        }
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                }
                direct = reply_rx.recv() => {
                    match direct {
                        Some(direct) => {
                            if let Ok(txt) = serde_json::to_string(&direct) {
                                if ws_tx.send(Message::Text(txt.into())).await.is_err() {
                                    break;
                                }
                            }
                        }
                        None => break,
                    }
                }
            }
        }
    });

    // Reader loop: handles client Invoke / Subscribe / Ping frames
    while let Some(Ok(frame)) = ws_rx.next().await {
        match frame {
            Message::Text(txt) => match serde_json::from_str::<WsClientMessage>(&txt) {
                Ok(WsClientMessage::Ping) => {
                    let _ = reply_tx.send(WsServerMessage::Pong).await;
                }
                Ok(WsClientMessage::Subscribe { pid }) => {
                    *subscribed_pid.lock().unwrap_or_else(|e| e.into_inner()) = pid;
                }
                Ok(WsClientMessage::Invoke {
                    request_id,
                    mut command,
                }) => {
                    if let Some(sub_pid) = *subscribed_pid.lock().unwrap_or_else(|e| e.into_inner()) {
                        command.set_default_pid(sub_pid);
                    }
                    let st = state.clone();
                    let tx = reply_tx.clone();
                    tokio::spawn(async move {
                        let response =
                            execute_and_broadcast(&st, request_id.clone(), command).await;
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

async fn media_upload_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<MediaUploadQuery>,
    body: Bytes,
) -> impl IntoResponse {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({"ok": false, "error_code": "unauthorized", "error": "Invalid or missing bearer token."})),
        );
    }
    if body.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error_code": "empty_body", "error": "Upload body is empty."})),
        );
    }
    if let Err(e) = std::fs::create_dir_all(UPLOAD_DIR) {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error_code": "io_error", "error": e.to_string()})),
        );
    }

    let id = Uuid::new_v4().to_string();
    let safe_name = sanitize_filename(q.filename.as_deref().unwrap_or("upload.bin"));
    let stored_name = format!("{}_{}", id, safe_name);
    let dest = PathBuf::from(UPLOAD_DIR).join(&stored_name);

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
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    }
    let safe = sanitize_filename(&id);
    let candidate = PathBuf::from(UPLOAD_DIR).join(&safe);
    let canon = match tokio::fs::canonicalize(&candidate).await {
        Ok(p) => p,
        Err(_) => return (StatusCode::NOT_FOUND, "File not found").into_response(),
    };
    let root = match tokio::fs::canonicalize(UPLOAD_DIR).await {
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
    headers: HeaderMap,
    Query(q): Query<MediaFileQuery>,
) -> Response {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    }
    let requested = PathBuf::from(&q.path);
    let canon = match tokio::fs::canonicalize(&requested).await {
        Ok(p) => p,
        Err(_) => return (StatusCode::NOT_FOUND, "File not found").into_response(),
    };
    let allowed_roots = [PathBuf::from(UPLOAD_DIR), PathBuf::from(MEDIA_DIR)];
    let is_allowed = allowed_roots.iter().any(|root| {
        std::fs::canonicalize(root)
            .map(|r| canon.starts_with(r))
            .unwrap_or(false)
    });
    if !is_allowed {
        return (StatusCode::FORBIDDEN, "Path outside allowed media directories").into_response();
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

async fn mcp_http_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
    Json(req): Json<Value>,
) -> Response {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({
                "jsonrpc": "2.0",
                "id": req.get("id").cloned().unwrap_or(Value::Null),
                "error": {"code": -32001, "message": "Unauthorized"}
            })),
        )
            .into_response();
    }

    // JSON-RPC notifications (e.g. notifications/initialized) omit `id` and expect 202 Accepted
    let Some(id) = req.get("id").cloned() else {
        return StatusCode::ACCEPTED.into_response();
    };
    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = req.get("params").cloned().unwrap_or_else(|| json!({}));

    let mut new_session_id: Option<String> = None;
    let resp = match method {
        "initialize" => {
            let sid = Uuid::new_v4().to_string();
            state
                .mcp_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(sid.clone());
            new_session_id = Some(sid);
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": "wechat-relay-mcp", "version": env!("CARGO_PKG_VERSION") },
                    "instructions": "WeChat Relay Streamable HTTP MCP endpoint. All 31 WeChat tools are available over HTTP."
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
        "tools/call" => {
            let tool_name = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let arguments = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
            let tagged = json!({ "tool": tool_name, "args": arguments });
            match serde_json::from_value::<WeChatCommand>(tagged) {
                Ok(cmd) => {
                    let req_id = Uuid::new_v4().to_string();
                    let tool_resp = execute_and_broadcast(&state, req_id, cmd).await;
                    let text = serde_json::to_string_pretty(&tool_resp).unwrap_or_default();
                    json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{ "type": "text", "text": text }],
                            "isError": !tool_resp.ok
                        }
                    })
                }
                Err(e) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": { "code": -32602, "message": format!("Invalid arguments for '{}': {}", tool_name, e) }
                }),
            }
        }
        other => json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": -32601, "message": format!("Method not found: {}", other) }
        }),
    };

    let mut response = (StatusCode::OK, Json(resp)).into_response();
    let session_hdr = new_session_id.or_else(|| {
        headers
            .get("mcp-session-id")
            .and_then(|v| v.to_str().ok())
            .map(|s| s.to_string())
    });
    if let Some(sid) = session_hdr {
        if let Ok(val) = HeaderValue::from_str(&sid) {
            response
                .headers_mut()
                .insert(HeaderName::from_static("mcp-session-id"), val);
        }
    }
    response
}

async fn mcp_sse_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> Response {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    }
    if let Some(sid) = headers.get("mcp-session-id").and_then(|v| v.to_str().ok()) {
        let valid = state
            .mcp_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(sid);
        if !valid {
            return (StatusCode::NOT_FOUND, "Unknown MCP session").into_response();
        }
    }

    let rx = state.events_tx.subscribe();
    let event_stream = stream::unfold(rx, |mut rx| async move {
        loop {
            match rx.recv().await {
                Ok(ev) => {
                    let payload = json!({
                        "jsonrpc": "2.0",
                        "method": "notifications/wechat/event",
                        "params": ev
                    });
                    let data = serde_json::to_string(&payload).unwrap_or_default();
                    return Some((Ok::<SseEvent, Infallible>(SseEvent::default().data(data)), rx));
                }
                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                Err(broadcast::error::RecvError::Closed) => return None,
            }
        }
    });

    Sse::new(event_stream)
        .keep_alive(KeepAlive::default())
        .into_response()
}

async fn mcp_delete_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
) -> Response {
    if !check_auth(&state.token, &headers, q.token.as_deref()) {
        return (StatusCode::UNAUTHORIZED, "Unauthorized").into_response();
    }
    if let Some(sid) = headers.get("mcp-session-id").and_then(|v| v.to_str().ok()) {
        state
            .mcp_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(sid);
    }
    StatusCode::NO_CONTENT.into_response()
}
