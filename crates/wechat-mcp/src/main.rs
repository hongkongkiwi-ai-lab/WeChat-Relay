use std::path::{Path, PathBuf};
use std::sync::Arc;

use clap::{Parser, Subcommand};
use rusqlite::{Connection, OpenFlags, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use wechat_core::WeChatEngine;
use wechat_protocol::{
    ChatMessage, ChatSession, InvokeRequest, MessageSender, SearchHit, ToolResponse, WeChatCommand,
};

#[derive(Parser, Debug)]
#[command(
    name = "wechat-mcp",
    version,
    about = "Rust MCP server for WeChat (34 tools, resources, prompts). Runs locally on macOS or proxies securely over TLS/HTTP to a remote wechat-relay."
)]
struct Args {
    /// Optional remote wechat-relay URL (e.g. https://192.168.1.50:8765 or https://wechat.example.com).
    /// When omitted, runs directly against local macOS WeChat via wechat-core.
    #[arg(long, global = true, env = "WECHAT_RELAY_URL")]
    relay: Option<String>,

    /// Optional bearer token for authenticating against a remote wechat-relay.
    #[arg(long, global = true, env = "WECHAT_RELAY_TOKEN")]
    token: Option<String>,

    /// Optional PEM certificate file to trust/pin for self-signed https:// wechat-relay connections.
    #[arg(long, global = true, env = "WECHAT_RELAY_TLS_CA")]
    tls_ca: Option<PathBuf>,

    /// Optional SHA-256 hex fingerprint of the remote wechat-relay TLS certificate to pin.
    #[arg(long, global = true, env = "WECHAT_RELAY_TLS_PIN")]
    tls_pin: Option<String>,

    /// Accept self-signed TLS certificates when connecting to a LAN/Tailscale https:// wechat-relay.
    #[arg(
        long,
        global = true,
        env = "WECHAT_RELAY_TLS_INSECURE",
        default_value_t = false
    )]
    tls_insecure: bool,

    /// Optional default WeChat PID to target when a tool call omits `pid`.
    #[arg(long, global = true, env = "WECHAT_PID")]
    pid: Option<i32>,

    /// Print ready-to-paste MCP client configuration snippets for Claude Desktop, Cursor, and Codex, then exit.
    #[arg(long, default_value_t = false)]
    print_config: bool,

    #[command(subcommand)]
    command: Option<CliCommand>,
}

#[derive(Subcommand, Debug)]
enum CliCommand {
    /// Auto-install the `wechat` MCP server entry into Claude Desktop, Cursor, and/or Windsurf config files.
    Install {
        /// Install into Claude Desktop (~/Library/Application Support/Claude/claude_desktop_config.json)
        #[arg(long, default_value_t = false)]
        claude: bool,
        /// Install into Cursor (~/.cursor/mcp.json)
        #[arg(long, default_value_t = false)]
        cursor: bool,
        /// Install into Windsurf (~/.codeium/windsurf/mcp_config.json)
        #[arg(long, default_value_t = false)]
        windsurf: bool,
        /// Install into all supported MCP clients (Claude Desktop, Cursor, Windsurf)
        #[arg(long, default_value_t = false)]
        all: bool,
        /// Print what would be written without modifying any files
        #[arg(long, default_value_t = false)]
        dry_run: bool,
    },
}

#[derive(Deserialize)]
struct JsonRpcRequest {
    #[allow(dead_code)]
    jsonrpc: Option<String>,
    id: Option<Value>,
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Serialize)]
struct JsonRpcResponse {
    jsonrpc: &'static str,
    id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<Value>,
}

enum Backend {
    Local(Arc<WeChatEngine>),
    Remote {
        client: reqwest::Client,
        base_url: String,
        token: Option<String>,
        tls_pin: Option<String>,
    },
}

fn normalize_tls_pin(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    let stripped = trimmed
        .strip_prefix("sha256:")
        .or_else(|| trimmed.strip_prefix("SHA256:"))
        .unwrap_or(trimmed);
    let hex: String = stripped
        .chars()
        .filter(|c| !matches!(c, ':' | '-' | ' '))
        .collect::<String>()
        .to_lowercase();
    if hex.len() != 64 || !hex.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(
            "Invalid --tls-pin value: expected 64 hex characters (SHA-256 fingerprint)".to_string(),
        );
    }
    Ok(hex)
}

fn verify_response_tls_pin(
    resp: &reqwest::Response,
    expected_pin: Option<&str>,
) -> Result<(), String> {
    let Some(expected) = expected_pin else {
        return Ok(());
    };
    let tls_info = resp
        .extensions()
        .get::<reqwest::tls::TlsInfo>()
        .ok_or_else(|| {
            "TLS certificate pinning requires an https:// relay URL with TLS peer info".to_string()
        })?;
    let der = tls_info.peer_certificate().ok_or_else(|| {
        "Remote server did not provide a peer TLS certificate for --tls-pin verification"
            .to_string()
    })?;
    let digest = Sha256::digest(der);
    let actual: String = digest.iter().map(|b| format!("{:02x}", b)).collect();
    if actual != expected {
        return Err(format!(
            "TLS certificate pin mismatch: expected {}, got {}",
            expected, actual
        ));
    }
    Ok(())
}

impl Backend {
    fn attach_auth(
        &self,
        req: reqwest::RequestBuilder,
        token: &Option<String>,
    ) -> reqwest::RequestBuilder {
        if let Some(t) = token {
            req.bearer_auth(t).header("X-Relay-Token", t)
        } else {
            req
        }
    }

    async fn execute(&self, command: WeChatCommand) -> ToolResponse {
        match self {
            Backend::Local(engine) => {
                let eng = engine.clone();
                tokio::task::spawn_blocking(move || eng.execute(command))
                    .await
                    .unwrap_or_else(|e| ToolResponse::err("internal_error", e.to_string()))
            }
            Backend::Remote {
                client,
                base_url,
                token,
                tls_pin,
            } => {
                let url = format!("{}/api/v1/invoke", base_url.trim_end_matches('/'));
                // Generate a unique request_id + idempotency key so retries over Cloudflare Tunnel / Tailscale / flaky Wi-Fi never double-send messages.
                static REQ_COUNTER: std::sync::atomic::AtomicU64 =
                    std::sync::atomic::AtomicU64::new(1);
                let seq = REQ_COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let req_id = format!(
                    "mcp-{}-{}-{}",
                    std::process::id(),
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_nanos())
                        .unwrap_or(0),
                    seq
                );
                let req_body = InvokeRequest {
                    request_id: Some(req_id.clone()),
                    idempotency_key: Some(req_id.clone()),
                    command,
                };
                let max_attempts = 3u32;
                let mut last_err: Option<ToolResponse> = None;
                for attempt in 1..=max_attempts {
                    let mut req = client
                        .post(&url)
                        .header("Idempotency-Key", &req_id)
                        .json(&req_body);
                    req = self.attach_auth(req, token);
                    match req.send().await {
                        Ok(resp) => {
                            if let Err(pin_err) = verify_response_tls_pin(&resp, tls_pin.as_deref())
                            {
                                return ToolResponse::err("tls_pin_mismatch", pin_err);
                            }
                            let status = resp.status();
                            if status.is_success() {
                                return match resp.json::<ToolResponse>().await {
                                    Ok(tr) => tr,
                                    Err(e) => ToolResponse::err(
                                        "relay_decode_error",
                                        format!("Failed to decode relay response: {}", e),
                                    ),
                                };
                            }
                            let body = resp.text().await.unwrap_or_default();
                            let retryable =
                                matches!(status.as_u16(), 429 | 502 | 503 | 504 | 520..=526);
                            let err_resp = ToolResponse::err(
                                "relay_http_error",
                                format!("WeChat-relay returned HTTP {}: {}", status, body),
                            );
                            if retryable && attempt < max_attempts {
                                last_err = Some(err_resp);
                                tokio::time::sleep(std::time::Duration::from_millis(
                                    350 * (1 << (attempt - 1)),
                                ))
                                .await;
                                continue;
                            }
                            return err_resp;
                        }
                        Err(e) => {
                            let err_resp = ToolResponse::err(
                                "relay_unreachable",
                                format!("Failed to reach wechat-relay at {}: {}", url, e),
                            )
                            .with_hint(
                                "Ensure wechat-relay is running on the host Mac and reachable over LAN, Tailscale, or Cloudflare Tunnel. For self-signed HTTPS, pass --tls-ca <cert.pem> or --tls-insecure.",
                            );
                            if attempt < max_attempts
                                && (e.is_connect() || e.is_timeout() || e.is_request())
                            {
                                last_err = Some(err_resp);
                                tokio::time::sleep(std::time::Duration::from_millis(
                                    350 * (1 << (attempt - 1)),
                                ))
                                .await;
                                continue;
                            }
                            return err_resp;
                        }
                    }
                }
                last_err.unwrap_or_else(|| {
                    ToolResponse::err("relay_unreachable", "Failed to reach wechat-relay.")
                })
            }
        }
    }

    async fn fetch_remote_json(&self, path: &str) -> Result<Value, String> {
        match self {
            Backend::Remote {
                client,
                base_url,
                token,
                tls_pin,
            } => {
                let url = format!("{}{}", base_url.trim_end_matches('/'), path);
                let req = self.attach_auth(client.get(&url), token);
                let resp = req
                    .send()
                    .await
                    .map_err(|e| format!("Failed to reach relay {}: {}", url, e))?;
                verify_response_tls_pin(&resp, tls_pin.as_deref())?;
                if !resp.status().is_success() {
                    let status = resp.status();
                    let body = resp.text().await.unwrap_or_default();
                    return Err(format!("Relay returned HTTP {}: {}", status, body));
                }
                resp.json::<Value>()
                    .await
                    .map_err(|e| format!("Invalid JSON from relay: {}", e))
            }
            Backend::Local(_) => Err(
                "SQLite cache endpoints require --relay mode (or run wechat-relay).".to_string(),
            ),
        }
    }

    async fn execute_cache_tool(
        &self,
        tool_name: &str,
        args: &Value,
        default_pid: Option<i32>,
    ) -> Option<ToolResponse> {
        match tool_name {
            "list_cached_chats" => {
                let pid = args
                    .get("pid")
                    .and_then(|v| v.as_i64())
                    .map(|n| n as i32)
                    .or(default_pid);
                let unread_only = args
                    .get("unread_only")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let limit = args.get("limit").and_then(|v| v.as_u64()).unwrap_or(50) as usize;
                match self {
                    Backend::Remote { .. } => {
                        let mut path = format!("/api/v1/cache/chats?limit={}", limit);
                        if unread_only {
                            path.push_str("&unread_only=true");
                        }
                        if let Some(p) = pid {
                            path.push_str(&format!("&pid={}", p));
                        }
                        match self.fetch_remote_json(&path).await {
                            Ok(val) => Some(ToolResponse::ok_value(val)),
                            Err(e) => Some(ToolResponse::err("cache_error", e)),
                        }
                    }
                    Backend::Local(_) => {
                        let db_path = default_local_cache_path();
                        if db_path.exists() {
                            let res = tokio::task::spawn_blocking(move || {
                                local_cache_list_chats(&db_path, pid, unread_only, limit)
                            })
                            .await
                            .unwrap_or_else(|e| Err(e.to_string()));
                            return Some(match res {
                                Ok(chats) => ToolResponse::ok_value(json!({
                                    "source": "sqlite_cache",
                                    "count": chats.len(),
                                    "chats": chats,
                                })),
                                Err(e) => ToolResponse::err("cache_error", e),
                            });
                        }
                        // Fallback to live sidebar scan only if local SQLite cache DB does not exist
                        let mut cmd = WeChatCommand::ListRecentChats {
                            limit,
                            unread_only,
                            pid,
                        };
                        if let Some(p) = default_pid {
                            cmd.set_default_pid(p);
                        }
                        Some(self.execute(cmd).await)
                    }
                }
            }
            "get_cached_messages" => {
                let chat_name = match args.get("chat_name").and_then(|v| v.as_str()) {
                    Some(s) if !s.trim().is_empty() => s.to_string(),
                    _ => {
                        return Some(ToolResponse::err(
                            "invalid_arguments",
                            "Missing required 'chat_name'",
                        ));
                    }
                };
                let pid = args
                    .get("pid")
                    .and_then(|v| v.as_i64())
                    .map(|n| n as i32)
                    .or(default_pid);
                let limit = args.get("limit").and_then(|v| v.as_u64()).unwrap_or(50) as usize;
                let offset = args.get("offset").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
                match self {
                    Backend::Remote { .. } => {
                        let encoded = url_encode(&chat_name);
                        let mut path = format!(
                            "/api/v1/cache/messages?chat_name={}&limit={}&offset={}",
                            encoded, limit, offset
                        );
                        if let Some(p) = pid {
                            path.push_str(&format!("&pid={}", p));
                        }
                        match self.fetch_remote_json(&path).await {
                            Ok(val) => Some(ToolResponse::ok_value(val)),
                            Err(e) => Some(ToolResponse::err("cache_error", e)),
                        }
                    }
                    Backend::Local(_) => {
                        let db_path = default_local_cache_path();
                        if db_path.exists() {
                            let cname = chat_name.clone();
                            let res = tokio::task::spawn_blocking(move || {
                                local_cache_get_messages(&db_path, pid, &cname, limit, offset)
                            })
                            .await
                            .unwrap_or_else(|e| Err(e.to_string()));
                            return Some(match res {
                                Ok(messages) => ToolResponse::ok_value(json!({
                                    "source": "sqlite_cache",
                                    "chat_name": chat_name,
                                    "count": messages.len(),
                                    "messages": messages,
                                })),
                                Err(e) => ToolResponse::err("cache_error", e),
                            });
                        }
                        let mut cmd = WeChatCommand::FetchMessagesByChat {
                            chat_name,
                            limit,
                            offset,
                            expand_forwarded: false,
                            transcribe_voice: false,
                            pid,
                        };
                        if let Some(p) = default_pid {
                            cmd.set_default_pid(p);
                        }
                        Some(self.execute(cmd).await)
                    }
                }
            }
            "search_cached_messages" => {
                let query = match args.get("query").and_then(|v| v.as_str()) {
                    Some(s) if !s.trim().is_empty() => s.to_string(),
                    _ => {
                        return Some(ToolResponse::err(
                            "invalid_arguments",
                            "Missing required 'query'",
                        ));
                    }
                };
                let pid = args
                    .get("pid")
                    .and_then(|v| v.as_i64())
                    .map(|n| n as i32)
                    .or(default_pid);
                let limit = args.get("limit").and_then(|v| v.as_u64()).unwrap_or(30) as usize;
                match self {
                    Backend::Remote { .. } => {
                        let encoded = url_encode(&query);
                        let mut path =
                            format!("/api/v1/cache/search?q={}&limit={}", encoded, limit);
                        if let Some(p) = pid {
                            path.push_str(&format!("&pid={}", p));
                        }
                        match self.fetch_remote_json(&path).await {
                            Ok(val) => Some(ToolResponse::ok_value(val)),
                            Err(e) => Some(ToolResponse::err("cache_error", e)),
                        }
                    }
                    Backend::Local(_) => {
                        let db_path = default_local_cache_path();
                        if db_path.exists() {
                            let q = query.clone();
                            let res = tokio::task::spawn_blocking(move || {
                                local_cache_search_messages(&db_path, pid, &q, limit)
                            })
                            .await
                            .unwrap_or_else(|e| Err(e.to_string()));
                            return Some(match res {
                                Ok(hits) => ToolResponse::ok_value(json!({
                                    "source": "sqlite_cache",
                                    "query": query,
                                    "count": hits.len(),
                                    "hits": hits,
                                })),
                                Err(e) => ToolResponse::err("cache_error", e),
                            });
                        }
                        let mut cmd = WeChatCommand::SearchChatMessages {
                            query,
                            chat_name: None,
                            limit,
                            offset: 0,
                            max_chats: 5,
                            pid,
                        };
                        if let Some(p) = default_pid {
                            cmd.set_default_pid(p);
                        }
                        Some(self.execute(cmd).await)
                    }
                }
            }
            _ => None,
        }
    }

    async fn read_resource(&self, uri: &str) -> Result<String, String> {
        if uri == "wechat://status" {
            return match self {
                Backend::Remote { .. } => {
                    let val = self.fetch_remote_json("/health").await?;
                    serde_json::to_string_pretty(&val).map_err(|e| e.to_string())
                }
                Backend::Local(_) => {
                    let tr = self
                        .execute(WeChatCommand::WechatStatus { pid: None })
                        .await;
                    serde_json::to_string_pretty(&tr).map_err(|e| e.to_string())
                }
            };
        }
        if uri == "wechat://chats" {
            let tr = self
                .execute_cache_tool("list_cached_chats", &json!({ "limit": 100 }), None)
                .await
                .unwrap_or_else(|| ToolResponse::err("resource_error", "Failed to list chats"));
            return serde_json::to_string_pretty(&tr).map_err(|e| e.to_string());
        }
        if uri == "wechat://cache/stats" {
            return match self {
                Backend::Remote { .. } => {
                    let val = self.fetch_remote_json("/api/v1/cache/stats").await?;
                    serde_json::to_string_pretty(&val).map_err(|e| e.to_string())
                }
                Backend::Local(_) => {
                    let db_path = default_local_cache_path();
                    if db_path.exists() {
                        let val = tokio::task::spawn_blocking(move || local_cache_stats(&db_path))
                            .await
                            .unwrap_or_else(|e| Err(e.to_string()))?;
                        return serde_json::to_string_pretty(&val).map_err(|e| e.to_string());
                    }
                    Ok(json!({ "mode": "local", "note": "Run wechat-relay for persistent SQLite FTS5 cache stats." }).to_string())
                }
            };
        }
        if let Some(rest) = uri.strip_prefix("wechat://chats/")
            && let Some(encoded_name) = rest.strip_suffix("/messages")
        {
            let chat_name = wechat_protocol::percent_decode(encoded_name);
            let tr = self
                .execute_cache_tool(
                    "get_cached_messages",
                    &json!({ "chat_name": chat_name, "limit": 100 }),
                    None,
                )
                .await
                .unwrap_or_else(|| ToolResponse::err("resource_error", "Failed to read messages"));
            return serde_json::to_string_pretty(&tr).map_err(|e| e.to_string());
        }
        if let Some(encoded_q) = uri.strip_prefix("wechat://search/") {
            let query = wechat_protocol::percent_decode(encoded_q);
            let tr = self
                .execute_cache_tool(
                    "search_cached_messages",
                    &json!({ "query": query, "limit": 50 }),
                    None,
                )
                .await
                .unwrap_or_else(|| {
                    ToolResponse::err("resource_error", "Failed to search messages")
                });
            return serde_json::to_string_pretty(&tr).map_err(|e| e.to_string());
        }
        Err(format!("Unknown WeChat MCP resource URI: {}", uri))
    }
}

fn url_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            _ => {
                out.push_str(&format!("%{:02X}", b));
            }
        }
    }
    out
}

fn print_client_configs(args: &Args) {
    let relay_url = args
        .relay
        .clone()
        .unwrap_or_else(|| "https://127.0.0.1:8765".to_string());
    let token_placeholder = args
        .token
        .clone()
        .unwrap_or_else(|| "YOUR_RELAY_TOKEN".to_string());
    let bin_path = std::env::current_exe()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| "/usr/local/bin/wechat-mcp".to_string());

    println!("=== 1. Claude Desktop (claude_desktop_config.json) — Stdio via Encrypted Relay ===");
    println!(
        "{}\n",
        serde_json::to_string_pretty(&json!({
            "mcpServers": {
                "wechat": {
                    "command": bin_path,
                    "args": ["--relay", relay_url, "--token", token_placeholder]
                }
            }
        }))
        .unwrap()
    );

    println!("=== 2. Cursor (.cursor/mcp.json) — Direct Streamable HTTP MCP over TLS ===");
    println!(
        "{}\n",
        serde_json::to_string_pretty(&json!({
            "mcpServers": {
                "wechat-relay": {
                    "url": format!("{}/mcp", relay_url.trim_end_matches('/')),
                    "headers": {
                        "Authorization": format!("Bearer {}", token_placeholder),
                        "X-Relay-Token": token_placeholder
                    }
                }
            }
        }))
        .unwrap()
    );

    println!("=== 3. OpenAI Codex (~/.codex/config.toml) ===");
    println!("[mcp_servers.wechat]");
    println!("url = \"{}/mcp\"", relay_url.trim_end_matches('/'));
    println!("bearer_token_env_var = \"WECHAT_RELAY_TOKEN\"");
}

fn build_stdio_mcp_entry(args: &Args) -> Value {
    let bin_path = std::env::current_exe()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| "/usr/local/bin/wechat-mcp".to_string());
    let mut cli_args: Vec<String> = Vec::new();
    if let Some(ref relay) = args.relay {
        cli_args.push("--relay".to_string());
        cli_args.push(relay.clone());
    }
    if let Some(ref token) = args.token {
        cli_args.push("--token".to_string());
        cli_args.push(token.clone());
    }
    if let Some(ref ca) = args.tls_ca {
        cli_args.push("--tls-ca".to_string());
        cli_args.push(ca.display().to_string());
    }
    if let Some(ref pin) = args.tls_pin {
        cli_args.push("--tls-pin".to_string());
        cli_args.push(pin.clone());
    }
    if args.tls_insecure {
        cli_args.push("--tls-insecure".to_string());
    }
    if let Some(pid) = args.pid {
        cli_args.push("--pid".to_string());
        cli_args.push(pid.to_string());
    }
    json!({
        "command": bin_path,
        "args": cli_args
    })
}

fn install_mcp_config(path: &PathBuf, entry: &Value, dry_run: bool) -> Result<(), String> {
    let mut root: Value = if path.exists() {
        let raw = std::fs::read_to_string(path)
            .map_err(|e| format!("Failed to read {}: {}", path.display(), e))?;
        if raw.trim().is_empty() {
            json!({})
        } else {
            serde_json::from_str(&raw)
                .map_err(|e| format!("Invalid JSON in {}: {}", path.display(), e))?
        }
    } else {
        json!({})
    };

    let obj = root
        .as_object_mut()
        .ok_or_else(|| format!("Root JSON in {} is not an object", path.display()))?;
    let servers = obj
        .entry("mcpServers".to_string())
        .or_insert_with(|| json!({}));
    let servers_obj = servers
        .as_object_mut()
        .ok_or_else(|| format!("`mcpServers` in {} is not an object", path.display()))?;
    servers_obj.insert("wechat".to_string(), entry.clone());

    let rendered = serde_json::to_string_pretty(&root)
        .map_err(|e| format!("JSON serialization error: {}", e))?;

    if dry_run {
        println!("[dry-run] Would write {}:\n{}\n", path.display(), rendered);
        return Ok(());
    }

    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("Failed to create directory {}: {}", parent.display(), e))?;
    }
    std::fs::write(path, format!("{}\n", rendered))
        .map_err(|e| format!("Failed to write {}: {}", path.display(), e))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).map_err(|e| {
            format!(
                "Failed to set 0600 permissions on {}: {}",
                path.display(),
                e
            )
        })?;
    }
    println!("✅ Installed `wechat` MCP server into {}", path.display());
    Ok(())
}

fn run_install(args: &Args, claude: bool, cursor: bool, windsurf: bool, all: bool, dry_run: bool) {
    let home = std::env::var("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("."));

    let do_claude = all || claude || (!cursor && !windsurf);
    let do_cursor = all || cursor;
    let do_windsurf = all || windsurf;

    let entry = build_stdio_mcp_entry(args);
    let mut targets: Vec<(&str, PathBuf)> = Vec::new();
    if do_claude {
        targets.push((
            "Claude Desktop",
            home.join("Library")
                .join("Application Support")
                .join("Claude")
                .join("claude_desktop_config.json"),
        ));
    }
    if do_cursor {
        targets.push(("Cursor", home.join(".cursor").join("mcp.json")));
    }
    if do_windsurf {
        targets.push((
            "Windsurf",
            home.join(".codeium")
                .join("windsurf")
                .join("mcp_config.json"),
        ));
    }

    let mut had_err = false;
    for (label, path) in targets {
        if let Err(e) = install_mcp_config(&path, &entry, dry_run) {
            eprintln!("❌ {} ({}): {}", label, path.display(), e);
            had_err = true;
        }
    }
    if had_err {
        std::process::exit(1);
    }
}

#[tokio::main]
async fn main() {
    // Log exclusively to stderr so stdout remains clean JSON-RPC
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "wechat_mcp=warn".into()),
        )
        .init();

    let args = Args::parse();
    if let Some(CliCommand::Install {
        claude,
        cursor,
        windsurf,
        all,
        dry_run,
    }) = args.command
    {
        run_install(&args, claude, cursor, windsurf, all, dry_run);
        return;
    }
    if args.print_config {
        print_client_configs(&args);
        return;
    }

    let backend = match args.relay {
        Some(base_url) => {
            let tls_pin = args.tls_pin.as_deref().map(|raw| {
                normalize_tls_pin(raw).unwrap_or_else(|e| {
                    eprintln!("Error: {}", e);
                    std::process::exit(2);
                })
            });
            let mut builder = reqwest::Client::builder()
                .connect_timeout(std::time::Duration::from_secs(10))
                .timeout(std::time::Duration::from_secs(90));
            if tls_pin.is_some() {
                builder = builder.tls_info(true);
            }
            if let Some(ref ca_path) = args.tls_ca {
                let pem = std::fs::read(ca_path).unwrap_or_else(|e| {
                    panic!("Failed to read --tls-ca file {}: {}", ca_path.display(), e)
                });
                let cert = reqwest::Certificate::from_pem(&pem).unwrap_or_else(|e| {
                    panic!("Invalid PEM certificate in {}: {}", ca_path.display(), e)
                });
                builder = builder.add_root_certificate(cert);
            }
            if args.tls_insecure || (tls_pin.is_some() && args.tls_ca.is_none()) {
                builder = builder.danger_accept_invalid_certs(true);
            }
            let client = builder.build().expect("Failed to build HTTP/TLS client");
            // When --tls-pin is set, verify the peer certificate on unauthenticated /health
            // before sending any bearer tokens (fail closed).
            if let Some(ref pin) = tls_pin {
                let health_url = format!("{}/health", base_url.trim_end_matches('/'));
                match client.get(&health_url).send().await {
                    Ok(resp) => {
                        if let Err(e) = verify_response_tls_pin(&resp, Some(pin.as_str())) {
                            eprintln!("Error: {}", e);
                            std::process::exit(2);
                        }
                    }
                    Err(e) => {
                        eprintln!(
                            "Error: initial --tls-pin probe to {} failed: {}. Refusing to send bearer tokens to an unverified peer.",
                            health_url, e
                        );
                        std::process::exit(2);
                    }
                }
            }
            Backend::Remote {
                client,
                base_url,
                token: args.token,
                tls_pin,
            }
        }
        None => Backend::Local(Arc::new(WeChatEngine::new())),
    };

    let stdin = tokio::io::stdin();
    let mut stdout = tokio::io::stdout();
    let mut lines = BufReader::new(stdin).lines();

    while let Ok(Some(line)) = lines.next_line().await {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let req: JsonRpcRequest = match serde_json::from_str(trimmed) {
            Ok(r) => r,
            Err(e) => {
                let err = JsonRpcResponse {
                    jsonrpc: "2.0",
                    id: Value::Null,
                    result: None,
                    error: Some(
                        json!({ "code": -32700, "message": format!("Parse error: {}", e) }),
                    ),
                };
                write_json(&mut stdout, &err).await;
                continue;
            }
        };

        // JSON-RPC notifications have no id and expect no response
        let Some(id) = req.id else {
            continue;
        };

        let resp = match req.method.as_str() {
            "initialize" => {
                let requested_ver = req.params.get("protocolVersion").and_then(|v| v.as_str());
                let negotiated = wechat_protocol::negotiate_mcp_protocol_version(requested_ver);
                JsonRpcResponse {
                    jsonrpc: "2.0",
                    id,
                    result: Some(json!({
                        "protocolVersion": negotiated,
                        "capabilities": {
                            "tools": { "listChanged": false },
                            "resources": { "subscribe": false, "listChanged": false },
                            "prompts": { "listChanged": false }
                        },
                        "serverInfo": {
                            "name": "wechat-mcp",
                            "version": env!("CARGO_PKG_VERSION")
                        },
                        "instructions": "Rust WeChat MCP server (34 tools: 31 live macOS WeChat tools + 3 instant SQLite cache tools, plus wechat:// resources and workflow prompts). Always dry-run destructive actions first."
                    })),
                    error: None,
                }
            }
            "ping" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({})),
                error: None,
            },
            "tools/list" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({
                    "tools": wechat_protocol::all_mcp_tools()
                })),
                error: None,
            },
            "resources/list" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({
                    "resources": wechat_protocol::all_mcp_resources()
                })),
                error: None,
            },
            "resources/templates/list" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({
                    "resourceTemplates": wechat_protocol::all_mcp_resource_templates()
                })),
                error: None,
            },
            "resources/read" => {
                let uri = req.params.get("uri").and_then(|v| v.as_str()).unwrap_or("");
                match backend.read_resource(uri).await {
                    Ok(text) => JsonRpcResponse {
                        jsonrpc: "2.0",
                        id,
                        result: Some(json!({
                            "contents": [{
                                "uri": uri,
                                "mimeType": "application/json",
                                "text": text
                            }]
                        })),
                        error: None,
                    },
                    Err(msg) => JsonRpcResponse {
                        jsonrpc: "2.0",
                        id,
                        result: None,
                        error: Some(json!({ "code": -32002, "message": msg })),
                    },
                }
            }
            "prompts/list" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({
                    "prompts": wechat_protocol::all_mcp_prompts()
                })),
                error: None,
            },
            "prompts/get" => {
                let name = req
                    .params
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let p_args = req
                    .params
                    .get("arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                match wechat_protocol::render_mcp_prompt(name, &p_args) {
                    Some(rendered) => JsonRpcResponse {
                        jsonrpc: "2.0",
                        id,
                        result: Some(rendered),
                        error: None,
                    },
                    None => JsonRpcResponse {
                        jsonrpc: "2.0",
                        id,
                        result: None,
                        error: Some(
                            json!({ "code": -32602, "message": format!("Unknown prompt: {}", name) }),
                        ),
                    },
                }
            }
            "tools/call" => {
                let tool_name = req
                    .params
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let arguments = req
                    .params
                    .get("arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));

                let tool_resp = if let Some(cache_tr) = backend
                    .execute_cache_tool(tool_name, &arguments, args.pid)
                    .await
                {
                    cache_tr
                } else {
                    let tagged = json!({
                        "tool": tool_name,
                        "args": arguments,
                    });
                    match serde_json::from_value::<WeChatCommand>(tagged) {
                        Ok(mut cmd) => {
                            if let Some(default_pid) = args.pid {
                                cmd.set_default_pid(default_pid);
                            }
                            backend.execute(cmd).await
                        }
                        Err(e) => ToolResponse::err(
                            "invalid_tool_arguments",
                            format!("Invalid arguments for tool '{}': {}", tool_name, e),
                        ),
                    }
                };

                let result_val = wechat_protocol::build_mcp_tool_result(&tool_resp);
                JsonRpcResponse {
                    jsonrpc: "2.0",
                    id,
                    result: Some(result_val),
                    error: None,
                }
            }
            other => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: None,
                error: Some(
                    json!({ "code": -32601, "message": format!("Method not found: {}", other) }),
                ),
            },
        };

        write_json(&mut stdout, &resp).await;
    }
}

async fn write_json(stdout: &mut tokio::io::Stdout, resp: &JsonRpcResponse) {
    if let Ok(mut s) = serde_json::to_string(resp) {
        s.push('\n');
        let _ = stdout.write_all(s.as_bytes()).await;
        let _ = stdout.flush().await;
    }
}

fn default_local_cache_path() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
    PathBuf::from(home)
        .join("Library")
        .join("Application Support")
        .join("WeChatRelay")
        .join("cache.db")
}

fn open_local_cache_ro(path: &Path) -> Result<Connection, String> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| {
        format!(
            "Failed to open local SQLite cache {}: {}",
            path.display(),
            e
        )
    })?;
    let _ = conn.busy_timeout(std::time::Duration::from_millis(2000));
    Ok(conn)
}

fn map_chat_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ChatSession> {
    Ok(ChatSession {
        name: row.get(0)?,
        unread: row.get::<_, i32>(1)? != 0,
        unread_count: row.get::<_, Option<i64>>(2)?.map(|v| v as u32),
        muted: row.get::<_, i32>(3)? != 0,
        pinned: row.get::<_, i32>(4)? != 0,
        mentioned_me: row.get::<_, i32>(5)? != 0,
        has_draft: row.get::<_, i32>(6)? != 0,
        time: row.get(7)?,
        preview: row.get(8)?,
        is_active: row.get::<_, i32>(9)? != 0,
    })
}

fn map_msg_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ChatMessage> {
    let sender_str: String = row.get(0)?;
    let sender = match sender_str.as_str() {
        "SELF" => MessageSender::SelfUser,
        "SYSTEM" => MessageSender::System,
        _ => MessageSender::Other,
    };
    Ok(ChatMessage {
        sender,
        sender_name: row.get(1)?,
        text: row.get(2)?,
        msg_type: row.get(3)?,
        time: row.get(4)?,
        is_voice: Some(row.get::<_, i32>(5)? != 0),
        voice_transcribed: Some(row.get::<_, i32>(6)? != 0),
        voice_duration_sec: row.get::<_, Option<i64>>(7)?.map(|v| v as u32),
        quoted_text: row.get(8)?,
        forwarded_messages: None,
    })
}

fn map_search_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<SearchHit> {
    let sender: String = row.get(1)?;
    let sender_name: Option<String> = row.get(2)?;
    Ok(SearchHit {
        chat_name: row.get(0)?,
        sender: Some(sender_name.unwrap_or(sender)),
        text: row.get(3)?,
        time: row.get(4)?,
        category: row.get(5)?,
    })
}

fn local_cache_list_chats(
    path: &Path,
    pid: Option<i32>,
    unread_only: bool,
    limit: usize,
) -> Result<Vec<ChatSession>, String> {
    let conn = open_local_cache_ro(path)?;
    let mut out = Vec::new();
    if let Some(p) = pid {
        let mut stmt = conn
            .prepare(
                "SELECT name, unread, unread_count, muted, pinned, mentioned_me, has_draft, time, preview, is_active
                 FROM cached_chats WHERE pid = ?1 ORDER BY sort_order ASC, updated_at DESC",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![p], map_chat_row)
            .map_err(|e| e.to_string())?;
        for r in rows {
            out.push(r.map_err(|e| e.to_string())?);
        }
    } else {
        let mut stmt = conn
            .prepare(
                "SELECT name, unread, unread_count, muted, pinned, mentioned_me, has_draft, time, preview, is_active
                 FROM cached_chats ORDER BY updated_at DESC, sort_order ASC LIMIT 200",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], map_chat_row)
            .map_err(|e| e.to_string())?;
        for r in rows {
            out.push(r.map_err(|e| e.to_string())?);
        }
    }
    if unread_only {
        out.retain(|c| c.unread || c.unread_count.unwrap_or(0) > 0);
    }
    out.truncate(limit);
    Ok(out)
}

fn local_cache_get_messages(
    path: &Path,
    pid: Option<i32>,
    chat_name: &str,
    limit: usize,
    offset: usize,
) -> Result<Vec<ChatMessage>, String> {
    let conn = open_local_cache_ro(path)?;
    let mut rows_vec = Vec::new();
    if let Some(p) = pid {
        let mut stmt = conn
            .prepare(
                "SELECT sender, sender_name, text, msg_type, time, is_voice, voice_transcribed, voice_duration_sec, quoted_text
                 FROM cached_messages
                 WHERE pid = ?1 AND chat_name = ?2
                 ORDER BY id DESC
                 LIMIT ?3 OFFSET ?4",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(
                params![p, chat_name, limit as i64, offset as i64],
                map_msg_row,
            )
            .map_err(|e| e.to_string())?;
        for r in rows {
            rows_vec.push(r.map_err(|e| e.to_string())?);
        }
    } else {
        let mut stmt = conn
            .prepare(
                "SELECT sender, sender_name, text, msg_type, time, is_voice, voice_transcribed, voice_duration_sec, quoted_text
                 FROM cached_messages
                 WHERE chat_name = ?1
                 ORDER BY id DESC
                 LIMIT ?2 OFFSET ?3",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![chat_name, limit as i64, offset as i64], map_msg_row)
            .map_err(|e| e.to_string())?;
        for r in rows {
            rows_vec.push(r.map_err(|e| e.to_string())?);
        }
    }
    rows_vec.reverse();
    Ok(rows_vec)
}

fn local_cache_search_messages(
    path: &Path,
    pid: Option<i32>,
    query: &str,
    limit: usize,
) -> Result<Vec<SearchHit>, String> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    let conn = open_local_cache_ro(path)?;

    // Try FTS5 prefix search first
    let fts_terms: Vec<String> = trimmed
        .split_whitespace()
        .filter(|t| !t.is_empty())
        .map(|t| format!("\"{}\"*", t.replace('"', "\"\"")))
        .collect();
    if !fts_terms.is_empty() {
        let fts_query = fts_terms.join(" ");
        let fts_res = if let Some(p) = pid {
            conn.prepare(
                "SELECT m.chat_name, m.sender, m.sender_name, m.text, m.time, m.msg_type
                 FROM cached_messages_fts f
                 JOIN cached_messages m ON m.id = f.rowid
                 WHERE m.pid = ?1 AND cached_messages_fts MATCH ?2
                 ORDER BY m.id DESC LIMIT ?3",
            )
            .and_then(|mut stmt| {
                let rows = stmt.query_map(params![p, fts_query, limit as i64], map_search_row)?;
                rows.collect::<rusqlite::Result<Vec<_>>>()
            })
        } else {
            conn.prepare(
                "SELECT m.chat_name, m.sender, m.sender_name, m.text, m.time, m.msg_type
                 FROM cached_messages_fts f
                 JOIN cached_messages m ON m.id = f.rowid
                 WHERE cached_messages_fts MATCH ?1
                 ORDER BY m.id DESC LIMIT ?2",
            )
            .and_then(|mut stmt| {
                let rows = stmt.query_map(params![fts_query, limit as i64], map_search_row)?;
                rows.collect::<rusqlite::Result<Vec<_>>>()
            })
        };
        if let Ok(hits) = fts_res
            && !hits.is_empty()
        {
            return Ok(hits);
        }
    }

    // Fallback to escaped LIKE search
    let escaped = trimmed
        .replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_");
    let pattern = format!("%{}%", escaped);
    let mut out = Vec::new();
    if let Some(p) = pid {
        let mut stmt = conn
            .prepare(
                "SELECT chat_name, sender, sender_name, text, time, msg_type
                 FROM cached_messages
                 WHERE pid = ?1 AND (text LIKE ?2 ESCAPE '\\' OR chat_name LIKE ?2 ESCAPE '\\')
                 ORDER BY id DESC LIMIT ?3",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![p, pattern, limit as i64], map_search_row)
            .map_err(|e| e.to_string())?;
        for r in rows {
            out.push(r.map_err(|e| e.to_string())?);
        }
    } else {
        let mut stmt = conn
            .prepare(
                "SELECT chat_name, sender, sender_name, text, time, msg_type
                 FROM cached_messages
                 WHERE text LIKE ?1 ESCAPE '\\' OR chat_name LIKE ?1 ESCAPE '\\'
                 ORDER BY id DESC LIMIT ?2",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map(params![pattern, limit as i64], map_search_row)
            .map_err(|e| e.to_string())?;
        for r in rows {
            out.push(r.map_err(|e| e.to_string())?);
        }
    }
    Ok(out)
}

fn local_cache_stats(path: &Path) -> Result<Value, String> {
    let conn = open_local_cache_ro(path)?;
    let total_chats: i64 = conn
        .query_row("SELECT COUNT(*) FROM cached_chats", [], |r| r.get(0))
        .unwrap_or(0);
    let total_messages: i64 = conn
        .query_row("SELECT COUNT(*) FROM cached_messages", [], |r| r.get(0))
        .unwrap_or(0);
    Ok(json!({
        "mode": "local",
        "db_path": path.to_string_lossy(),
        "total_chats": total_chats,
        "total_messages": total_messages,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_and_validates_tls_pin() {
        let raw = "SHA256:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99";
        let norm = normalize_tls_pin(raw).unwrap();
        assert_eq!(norm.len(), 64);
        assert_eq!(
            norm,
            "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899"
        );
        assert!(normalize_tls_pin("not-valid-hex").is_err());
        assert!(normalize_tls_pin("abcd").is_err());
    }

    #[test]
    fn install_mcp_config_sets_0600_permissions() {
        let tmp = std::env::temp_dir().join(format!(
            "wechat-mcp-install-test-{}.json",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&tmp);
        let entry = json!({
            "command": "/usr/local/bin/wechat-mcp",
            "args": ["--relay", "https://127.0.0.1:8765", "--token", "secret"]
        });
        install_mcp_config(&tmp, &entry, false).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&tmp).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        let _ = std::fs::remove_file(&tmp);
    }

    #[test]
    fn local_sqlite_cache_reads_chats_and_messages() {
        let tmp =
            std::env::temp_dir().join(format!("wechat-mcp-local-cache-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&tmp);
        {
            let conn = Connection::open(&tmp).unwrap();
            conn.execute_batch(
                "CREATE TABLE cached_chats (
                    pid INTEGER NOT NULL,
                    name TEXT NOT NULL,
                    unread INTEGER NOT NULL DEFAULT 0,
                    unread_count INTEGER,
                    muted INTEGER NOT NULL DEFAULT 0,
                    pinned INTEGER NOT NULL DEFAULT 0,
                    mentioned_me INTEGER NOT NULL DEFAULT 0,
                    has_draft INTEGER NOT NULL DEFAULT 0,
                    time TEXT,
                    preview TEXT,
                    is_active INTEGER NOT NULL DEFAULT 0,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (pid, name)
                );
                CREATE TABLE cached_messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    pid INTEGER NOT NULL,
                    chat_name TEXT NOT NULL,
                    dedup_key TEXT NOT NULL,
                    sender TEXT NOT NULL,
                    sender_name TEXT,
                    text TEXT NOT NULL,
                    msg_type TEXT,
                    time TEXT,
                    is_voice INTEGER NOT NULL DEFAULT 0,
                    voice_transcribed INTEGER NOT NULL DEFAULT 0,
                    voice_duration_sec INTEGER,
                    quoted_text TEXT,
                    created_at TEXT NOT NULL
                );
                INSERT INTO cached_chats VALUES (720, 'Emily', 1, 2, 0, 0, 0, 0, '12:30', 'Hi', 1, 0, '2026-01-01T00:00:00Z');
                INSERT INTO cached_chats VALUES (720, 'Bob', 0, 0, 0, 0, 0, 0, '12:00', 'Old', 0, 1, '2026-01-01T00:00:00Z');
                INSERT INTO cached_messages (pid, chat_name, dedup_key, sender, sender_name, text, msg_type, time, created_at)
                VALUES (720, 'Emily', 'k1', 'OTHER', 'Emily', 'Hello from local cache', 'text', '12:30', '2026-01-01T00:00:00Z');",
            )
            .unwrap();
        }
        let all_chats = local_cache_list_chats(&tmp, Some(720), false, 50).unwrap();
        assert_eq!(all_chats.len(), 2);
        let unread_chats = local_cache_list_chats(&tmp, Some(720), true, 50).unwrap();
        assert_eq!(unread_chats.len(), 1);
        assert_eq!(unread_chats[0].name, "Emily");

        let msgs = local_cache_get_messages(&tmp, Some(720), "Emily", 20, 0).unwrap();
        assert_eq!(msgs.len(), 1);
        assert_eq!(msgs[0].text, "Hello from local cache");

        let hits = local_cache_search_messages(&tmp, Some(720), "local cache", 10).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].chat_name, "Emily");

        let _ = std::fs::remove_file(&tmp);
    }
}
