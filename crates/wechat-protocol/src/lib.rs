pub mod commands;
pub mod events;
pub mod mcp_tools;
pub mod types;

pub use commands::*;
pub use events::*;
pub use mcp_tools::{
    SUPPORTED_MCP_PROTOCOL_VERSIONS, all_mcp_prompts, all_mcp_resource_templates,
    all_mcp_resources, all_mcp_tools, build_mcp_tool_result, encode_base64,
    negotiate_mcp_protocol_version, percent_decode, render_mcp_prompt,
};
pub use types::*;

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn command_roundtrip_all_variants() {
        let samples = vec![
            json!({"tool": "wechat_status", "args": {}}),
            json!({"tool": "list_wechat_instances", "args": {}}),
            json!({"tool": "list_recent_chats", "args": {"limit": 10, "unread_only": true}}),
            json!({"tool": "poll_unread_updates", "args": {"reset_baseline": false}}),
            json!({"tool": "fetch_messages_by_chat", "args": {"chat_name": "Alice", "limit": 15}}),
            json!({"tool": "search_chat_messages", "args": {"query": "invoice"}}),
            json!({"tool": "search_chat_history", "args": {"chat_name": "Alice", "category": "files"}}),
            json!({"tool": "reply_to_messages_by_chat", "args": {"chat_name": "Alice", "messages": ["hi"], "mention_all": false}}),
            json!({"tool": "forward_message_by_chat", "args": {"to_chat_name": ["Bob"], "confirm_forward": false}}),
            json!({"tool": "recall_message", "args": {"chat_name": "Alice", "confirm": false}}),
            json!({"tool": "delete_message", "args": {"chat_name": "Alice", "query": "test"}}),
            json!({"tool": "download_chat_media", "args": {"chat_name": "Alice"}}),
            json!({"tool": "read_chat_link", "args": {"chat_name": "Alice"}}),
            json!({"tool": "manage_chat_session", "args": {"chat_name": "Alice", "action": "pin"}}),
            json!({"tool": "get_chat_info", "args": {"chat_name": "Alice"}}),
            json!({"tool": "edit_contact_info", "args": {"chat_name": "Alice", "remark": "Boss"}}),
            json!({"tool": "edit_group_chat_info", "args": {"chat_name": "Team", "group_remark": "Eng"}}),
            json!({"tool": "create_group_chat", "args": {"members": ["Alice", "Bob"], "confirm": false}}),
            json!({"tool": "manage_group_chat", "args": {"chat_name": "Team", "action": "rename_group", "new_name": "Core"}}),
            json!({"tool": "add_contact_by_wechat_id", "args": {"wechat_id": "wxid_123"}}),
            json!({"tool": "list_contacts", "args": {"limit": 20}}),
            json!({"tool": "list_friend_requests", "args": {"limit": 5}}),
            json!({"tool": "handle_friend_request", "args": {"name": "Charlie", "action": "accept"}}),
            json!({"tool": "manage_contact", "args": {"chat_name": "Alice", "action": "star"}}),
            json!({"tool": "read_moments", "args": {"scope": "timeline", "limit": 5}}),
            json!({"tool": "interact_moment", "args": {"action": "like", "query": "coffee"}}),
            json!({"tool": "publish_moment", "args": {"content": "hello", "publish": false}}),
            json!({"tool": "favorite_message", "args": {"chat_name": "Alice", "query": "key"}}),
            json!({"tool": "list_favorites", "args": {"limit": 10}}),
            json!({"tool": "send_sticker", "args": {"chat_name": "Alice", "emoji_code": "[Smile]"}}),
            json!({"tool": "transcribe_voice", "args": {"chat_name": "Alice"}}),
        ];

        assert_eq!(samples.len(), 31);
        for sample in samples {
            let expected_name = sample["tool"].as_str().unwrap().to_string();
            let cmd: WeChatCommand = serde_json::from_value(sample).expect("deserialize command");
            assert_eq!(cmd.tool_name(), expected_name);
        }
    }

    #[test]
    fn rect_geometry_and_iou() {
        let a = Rect::new(0.0, 0.0, 100.0, 100.0);
        let b = Rect::new(50.0, 0.0, 100.0, 100.0);
        assert!((a.intersection_area(&b) - 5000.0).abs() < 1e-6);
        assert!((a.iou(&b) - (5000.0 / 15000.0)).abs() < 1e-6);
        assert!(a.contains_point(50.0, 50.0));
        assert!(!a.contains_point(101.0, 50.0));
    }

    #[test]
    fn ws_frame_serialization() {
        let req = WsClientMessage::Invoke {
            request_id: "req-1".into(),
            idempotency_key: Some("idem-42".into()),
            command: WeChatCommand::WechatStatus { pid: None },
        };
        let s = serde_json::to_string(&req).unwrap();
        let parsed: WsClientMessage = serde_json::from_str(&s).unwrap();
        match parsed {
            WsClientMessage::Invoke {
                request_id,
                idempotency_key,
                command,
            } => {
                assert_eq!(request_id, "req-1");
                assert_eq!(idempotency_key.as_deref(), Some("idem-42"));
                assert_eq!(command.tool_name(), "wechat_status");
            }
            _ => panic!("expected Invoke"),
        }

        // Legacy v1 Subscribe JSON without active_chat/last_seq still parses cleanly
        let legacy_sub: WsClientMessage =
            serde_json::from_str(r#"{"kind":"subscribe","pid":1746}"#).unwrap();
        match legacy_sub {
            WsClientMessage::Subscribe {
                pid,
                active_chat,
                last_seq,
            } => {
                assert_eq!(pid, Some(1746));
                assert_eq!(active_chat, None);
                assert_eq!(last_seq, None);
            }
            _ => panic!("expected Subscribe"),
        }

        // v2 Sync frame
        let sync_msg = WsClientMessage::Sync {
            request_id: Some("sync-1".into()),
            pid: Some(728),
            active_chat: Some("Alice".into()),
            since_seq: Some(12),
            force_refresh: true,
        };
        let sync_json = serde_json::to_string(&sync_msg).unwrap();
        let parsed_sync: WsClientMessage = serde_json::from_str(&sync_json).unwrap();
        match parsed_sync {
            WsClientMessage::Sync {
                pid,
                active_chat,
                since_seq,
                force_refresh,
                ..
            } => {
                assert_eq!(pid, Some(728));
                assert_eq!(active_chat.as_deref(), Some("Alice"));
                assert_eq!(since_seq, Some(12));
                assert!(force_refresh);
            }
            _ => panic!("expected Sync"),
        }

        // WsServerMessage::Event flattens type + seq at top level for backwards compat
        let srv_msg = WsServerMessage::Event {
            seq: 99,
            event: RelayEvent::Heartbeat {
                latest_seq: 99,
                uptime_secs: 120,
                timestamp: chrono::Utc::now(),
            },
        };
        let srv_val: serde_json::Value = serde_json::to_value(&srv_msg).unwrap();
        assert_eq!(srv_val["kind"], "event");
        assert_eq!(srv_val["type"], "heartbeat");
        assert_eq!(srv_val["seq"], 99);
        assert_eq!(srv_val["latest_seq"], 99);
    }

    #[test]
    fn command_default_pid_respects_explicit_pid() {
        let mut cmd = WeChatCommand::ListRecentChats {
            limit: 10,
            unread_only: false,
            pid: None,
        };
        assert_eq!(cmd.pid(), None);
        cmd.set_default_pid(728);
        assert_eq!(cmd.pid(), Some(728));
        // Should not overwrite explicit pid
        cmd.set_default_pid(1746);
        assert_eq!(cmd.pid(), Some(728));
    }

    #[test]
    fn mcp_catalog_resources_prompts_and_negotiation() {
        // 31 live WeChat tools + 3 instant SQLite cache tools = 34
        let tools = all_mcp_tools();
        assert_eq!(tools.len(), 35);
        assert!(tools.iter().any(|t| t["name"] == "list_cached_chats"));
        assert!(tools.iter().any(|t| t["name"] == "get_cached_messages"));
        assert!(tools.iter().any(|t| t["name"] == "search_cached_messages"));

        // Protocol version negotiation
        assert_eq!(
            negotiate_mcp_protocol_version(Some("2025-06-18")),
            "2025-06-18"
        );
        assert_eq!(
            negotiate_mcp_protocol_version(Some("2024-11-05")),
            "2024-11-05"
        );
        assert_eq!(
            negotiate_mcp_protocol_version(Some("2099-01-01")),
            "2025-03-26"
        );
        assert_eq!(negotiate_mcp_protocol_version(None), "2025-03-26");

        // Resources, templates, prompts
        assert!(all_mcp_resources().len() >= 3);
        assert!(all_mcp_resource_templates().len() >= 2);
        assert_eq!(all_mcp_prompts().len(), 4);
        let rendered = render_mcp_prompt(
            "summarize_chat",
            &serde_json::json!({"chat_name": "Emily", "limit": 25}),
        )
        .unwrap();
        assert!(
            rendered["messages"][0]["content"]["text"]
                .as_str()
                .unwrap()
                .contains("Emily")
        );

        // Helpers
        assert_eq!(
            percent_decode("Team%20Chat%20%E4%B8%AD%E6%96%87"),
            "Team Chat 中文"
        );
        assert_eq!(encode_base64(b"wechat-relay"), "d2VjaGF0LXJlbGF5");
    }
}
