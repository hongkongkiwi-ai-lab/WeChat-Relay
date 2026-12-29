use std::sync::Arc;

use clap::Parser;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use wechat_core::WeChatEngine;
use wechat_protocol::{InvokeRequest, ToolResponse, WeChatCommand};

#[derive(Parser, Debug)]
#[command(
    name = "wechat-mcp",
    version,
    about = "Rust MCP server for WeChat (31 tools). Runs locally on macOS or proxies to a remote wechat-relay."
)]
struct Args {
    /// Optional remote wechat-relay URL (e.g. http://192.168.1.50:8765). If omitted, runs locally on this Mac.
    #[arg(long, env = "WECHAT_RELAY_URL")]
    relay: Option<String>,

    /// Bearer token for authenticating with wechat-relay
    #[arg(long, env = "WECHAT_RELAY_TOKEN")]
    token: Option<String>,

    /// Optional default WeChat PID to target when a tool call omits `pid`
    #[arg(long, env = "WECHAT_PID")]
    pid: Option<i32>,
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
    },
}

impl Backend {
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
            } => {
                let url = format!("{}/api/v1/invoke", base_url.trim_end_matches('/'));
                // Generate a stable request + idempotency key so retries over Cloudflare Tunnel /
                // Tailscale / flaky Wi-Fi never double-send messages.
                let req_id = format!(
                    "mcp-{}",
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_nanos())
                        .unwrap_or(0)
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
                    if let Some(t) = token {
                        req = req.bearer_auth(t);
                    }
                    match req.send().await {
                        Ok(resp) => {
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
                            let retryable = matches!(status.as_u16(), 429 | 502 | 503 | 504 | 520..=526);
                            let err_resp = ToolResponse::err(
                                "relay_http_error",
                                format!("wechat-relay returned HTTP {}: {}", status, body),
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
                                "Ensure wechat-relay is running on the host Mac and reachable over LAN, Tailscale, or Cloudflare Tunnel.",
                            );
                            if attempt < max_attempts && (e.is_connect() || e.is_timeout() || e.is_request()) {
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
    let backend = match args.relay {
        Some(base_url) => {
            let client = reqwest::Client::builder()
                .connect_timeout(std::time::Duration::from_secs(10))
                .timeout(std::time::Duration::from_secs(90))
                .build()
                .expect("failed to build HTTP client");
            Backend::Remote {
                client,
                base_url,
                token: args.token,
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
                let err_resp = JsonRpcResponse {
                    jsonrpc: "2.0",
                    id: Value::Null,
                    result: None,
                    error: Some(json!({ "code": -32700, "message": format!("Parse error: {}", e) })),
                };
                write_json(&mut stdout, &err_resp).await;
                continue;
            }
        };

        // JSON-RPC notifications have no id and expect no response
        let Some(id) = req.id else {
            continue;
        };

        let resp = match req.method.as_str() {
            "initialize" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({
                    "protocolVersion": "2024-11-05",
                    "capabilities": {
                        "tools": {}
                    },
                    "serverInfo": {
                        "name": "wechat-mcp",
                        "version": env!("CARGO_PKG_VERSION")
                    },
                    "instructions": "Rust WeChat MCP server (31 tools). Supports local macOS WeChat automation and remote wechat-relay mode. Always dry-run destructive actions first."
                })),
                error: None,
            },
            "ping" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({})),
                error: None,
            },
            "tools/list" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({ "tools": wechat_protocol::all_mcp_tools() })),
                error: None,
            },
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

                let tagged = json!({
                    "tool": tool_name,
                    "args": arguments,
                });

                let tool_resp = match serde_json::from_value::<WeChatCommand>(tagged) {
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
                };

                let text = serde_json::to_string_pretty(&tool_resp).unwrap_or_default();
                JsonRpcResponse {
                    jsonrpc: "2.0",
                    id,
                    result: Some(json!({
                        "content": [{ "type": "text", "text": text }],
                        "isError": !tool_resp.ok
                    })),
                    error: None,
                }
            }
            other => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: None,
                error: Some(json!({
                    "code": -32601,
                    "message": format!("Method not found: {}", other)
                })),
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
