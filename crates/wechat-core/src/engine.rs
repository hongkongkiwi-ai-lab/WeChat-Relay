use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Mutex;

use serde_json::{json, Value};
use wechat_protocol::{
    ChatInfo, ChatMessage, ContactEntry, FavoriteItem, FriendRequest, MomentItem,
    Rect, SearchHit, ToolResponse, UnreadDelta, WeChatCommand, WeChatStatus,
};

use crate::error::{Result, WeChatError};
use crate::ffi;
use crate::input::{
    click_local, find_ocr_target, open_chat_by_name, paste_files, paste_text, press_key,
    right_click_local, scroll_local, sleep_ms, type_text, FLAG_COMMAND, KEY_A, KEY_BACKSPACE,
    KEY_ESCAPE, KEY_RETURN,
};
use crate::lock::FairGuiLock;
use crate::vision::{
    detect_active_chat_title, find_main_window, find_wechat_instances,
    find_wechat_instances_enriched, parse_chat_messages, parse_sidebar_chats, MainWindowLayout,
    WindowSnapshot,
};

/// Thread-safe WeChat automation engine shared by Relay, MCP, and Desktop.
pub struct WeChatEngine {
    gui_lock: FairGuiLock,
    /// Per-PID unread baseline map (`pid -> (chat_name -> unread_count)`).
    unread_baseline: Mutex<HashMap<i32, HashMap<String, u32>>>,
}

impl WeChatEngine {
    pub fn new() -> Self {
        Self {
            gui_lock: FairGuiLock::new(),
            unread_baseline: Mutex::new(HashMap::new()),
        }
    }

    /// Execute any of the 29 `WeChatCommand` operations under the FIFO GUI lock.
    pub fn execute(&self, cmd: WeChatCommand) -> ToolResponse {
        match self.execute_inner(cmd) {
            Ok(resp) => resp,
            Err(err) => err.to_response(),
        }
    }

    fn execute_inner(&self, cmd: WeChatCommand) -> Result<ToolResponse> {
        match cmd {
            WeChatCommand::WechatStatus { pid } => self.wechat_status(pid),
            WeChatCommand::ListWechatInstances {} => self.list_wechat_instances(),
            WeChatCommand::GetLoginQr { pid } => self.get_login_qr(pid),
            WeChatCommand::ListRecentChats {
                limit,
                unread_only,
                pid,
            } => self.list_recent_chats(limit, unread_only, pid),
            WeChatCommand::PollUnreadUpdates {
                reset_baseline,
                pid,
            } => self.poll_unread_updates(reset_baseline, pid),
            WeChatCommand::FetchMessagesByChat {
                chat_name,
                limit,
                offset,
                expand_forwarded,
                transcribe_voice,
                pid,
            } => self.fetch_messages_by_chat(
                &chat_name,
                limit,
                offset,
                expand_forwarded,
                transcribe_voice,
                pid,
            ),
            WeChatCommand::SearchChatMessages {
                query,
                chat_name,
                limit,
                offset,
                max_chats,
                pid,
            } => self.search_chat_messages(
                &query,
                chat_name.as_deref(),
                limit,
                offset,
                max_chats,
                pid,
            ),
            WeChatCommand::SearchChatHistory {
                chat_name,
                category,
                query,
                date_from,
                date_to,
                limit,
                offset,
                pid,
            } => self.search_chat_history(
                &chat_name,
                &category,
                query.as_deref(),
                date_from.as_deref(),
                date_to.as_deref(),
                limit,
                offset,
                pid,
            ),
            WeChatCommand::ReplyToMessagesByChat {
                chat_name,
                messages,
                file_paths,
                quote_message,
                quote_sender,
                quote_occurrence,
                mention_users,
                mention_all,
                pid,
            } => self.reply_to_messages_by_chat(
                &chat_name,
                &messages,
                &file_paths,
                quote_message.as_deref(),
                quote_sender.as_deref(),
                quote_occurrence,
                &mention_users,
                mention_all,
                pid,
            ),
            WeChatCommand::ForwardMessageByChat {
                to_chat_name,
                from_chat_name,
                query,
                message_type,
                occurrence,
                leave_message,
                confirm_forward,
                pid,
            } => self.forward_message_by_chat(
                &to_chat_name,
                from_chat_name.as_deref(),
                query.as_deref(),
                message_type.as_deref(),
                occurrence,
                leave_message.as_deref(),
                confirm_forward,
                pid,
            ),
            WeChatCommand::RecallMessage {
                chat_name,
                query,
                occurrence,
                confirm,
                pid,
            } => self.recall_message(&chat_name, query.as_deref(), occurrence, confirm, pid),
            WeChatCommand::DeleteMessage {
                chat_name,
                query,
                occurrence,
                confirm,
                pid,
            } => self.delete_message(&chat_name, &query, occurrence, confirm, pid),
            WeChatCommand::DownloadChatMedia {
                chat_name,
                query,
                media_type,
                occurrence,
                output_dir,
                forwarded_query,
                sub_index,
                pid,
            } => self.download_chat_media(
                &chat_name,
                query.as_deref(),
                media_type.as_deref(),
                occurrence,
                output_dir.as_deref(),
                forwarded_query.as_deref(),
                sub_index,
                pid,
            ),
            WeChatCommand::ReadChatLink {
                chat_name,
                query,
                occurrence,
                forwarded_query,
                sub_index,
                include_content,
                pid,
            } => self.read_chat_link(
                &chat_name,
                query.as_deref(),
                occurrence,
                forwarded_query.as_deref(),
                sub_index,
                include_content,
                pid,
            ),
            WeChatCommand::ManageChatSession {
                chat_name,
                action,
                confirm,
                pid,
            } => self.manage_chat_session(&chat_name, &action, confirm, pid),
            WeChatCommand::GetChatInfo { chat_name, pid } => self.get_chat_info(&chat_name, pid),
            WeChatCommand::EditContactInfo {
                chat_name,
                remark,
                description,
                pid,
            } => self.edit_contact_info(
                &chat_name,
                remark.as_deref(),
                description.as_deref(),
                pid,
            ),
            WeChatCommand::EditGroupChatInfo {
                chat_name,
                group_remark,
                my_alias_in_group,
                pid,
            } => self.edit_group_chat_info(
                &chat_name,
                group_remark.as_deref(),
                my_alias_in_group.as_deref(),
                pid,
            ),
            WeChatCommand::CreateGroupChat {
                members,
                group_name,
                confirm,
                pid,
            } => self.create_group_chat(&members, group_name.as_deref(), confirm, pid),
            WeChatCommand::ManageGroupChat {
                chat_name,
                action,
                members,
                new_name,
                notice,
                confirm,
                pid,
            } => self.manage_group_chat(
                &chat_name,
                &action,
                &members,
                new_name.as_deref(),
                notice.as_deref(),
                confirm,
                pid,
            ),
            WeChatCommand::AddContactByWechatId {
                wechat_id,
                greeting,
                remark,
                confirm,
                pid,
            } => self.add_contact_by_wechat_id(
                &wechat_id,
                greeting.as_deref(),
                remark.as_deref(),
                confirm,
                pid,
            ),
            WeChatCommand::ListContacts { query, limit, pid } => {
                self.list_contacts(query.as_deref(), limit, pid)
            }
            WeChatCommand::ListFriendRequests { limit, pid } => {
                self.list_friend_requests(limit, pid)
            }
            WeChatCommand::HandleFriendRequest {
                name,
                action,
                remark,
                confirm,
                pid,
            } => self.handle_friend_request(&name, &action, remark.as_deref(), confirm, pid),
            WeChatCommand::ManageContact {
                chat_name,
                action,
                confirm,
                pid,
            } => self.manage_contact(&chat_name, &action, confirm, pid),
            WeChatCommand::ReadMoments {
                chat_name,
                scope,
                limit,
                offset,
                include_interactions,
                pid,
            } => self.read_moments(
                chat_name.as_deref(),
                &scope,
                limit,
                offset,
                include_interactions,
                pid,
            ),
            WeChatCommand::InteractMoment {
                action,
                chat_name,
                scope,
                query,
                author,
                comment_text,
                reply_to_author,
                reply_to_query,
                comment_index,
                confirm,
                pid,
            } => self.interact_moment(
                &action,
                chat_name.as_deref(),
                &scope,
                query.as_deref(),
                author.as_deref(),
                comment_text.as_deref(),
                reply_to_author.as_deref(),
                reply_to_query.as_deref(),
                comment_index,
                confirm,
                pid,
            ),
            WeChatCommand::PublishMoment {
                content,
                media_paths,
                publish,
                pid,
            } => self.publish_moment(content.as_deref(), &media_paths, publish, pid),
            WeChatCommand::FavoriteMessage {
                chat_name,
                query,
                occurrence,
                pid,
            } => self.favorite_message(&chat_name, &query, occurrence, pid),
            WeChatCommand::ListFavorites { query, limit, pid } => {
                self.list_favorites(query.as_deref(), limit, pid)
            }
            WeChatCommand::SendSticker {
                chat_name,
                file_path,
                emoji_code,
                favorite_index,
                pid,
            } => self.send_sticker(
                &chat_name,
                file_path.as_deref(),
                emoji_code.as_deref(),
                favorite_index,
                pid,
            ),
            WeChatCommand::TranscribeVoice {
                chat_name,
                query,
                occurrence,
                pid,
            } => self.transcribe_voice(&chat_name, query.as_deref(), occurrence, pid),
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 1. Diagnostics & Multi-Instance
    // ─────────────────────────────────────────────────────────────────────────

    pub fn wechat_status(&self, pid: Option<i32>) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let accessibility_trusted = ffi::is_accessibility_trusted();
        let screen_recording_granted = ffi::is_screen_recording_granted();
        let screen_locked = ffi::is_screen_locked();
        let mut instances = find_wechat_instances(pid);

        let mut dark_mode = None;
        let mut active_chat = None;
        let mut login_state = if instances.is_empty() {
            Some("not_running".to_string())
        } else if screen_locked {
            Some("locked".to_string())
        } else {
            None
        };
        if screen_recording_granted {
            for (idx, inst) in instances.iter_mut().enumerate() {
                if let Ok(win) = find_main_window(Some(inst.pid)) {
                    if let Ok(snap) = WindowSnapshot::capture(win, false) {
                        if idx == 0 {
                            dark_mode = Some(snap.is_dark_mode());
                            if login_state.is_none() {
                                login_state = Some(crate::vision::detect_login_state(&snap));
                            }
                        }
                        let layout = MainWindowLayout::detect(&snap);
                        let title = detect_active_chat_title(&snap, &layout);
                        inst.active_chat = title.clone();
                        if idx == 0 {
                            active_chat = title;
                        }
                    }
                }
            }
        }

        let status = WeChatStatus {
            accessibility_trusted,
            screen_recording_granted,
            screen_locked,
            dark_mode,
            ui_language: None,
            instances,
            active_chat,
            login_state,
        };
        Ok(ToolResponse::ok_value(serde_json::to_value(status).unwrap()))
    }

    pub fn get_login_qr(&self, pid: Option<i32>) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        if !ffi::is_screen_recording_granted() {
            return Err(WeChatError::new(
                "screen_recording_denied",
                "Screen Recording permission is required to capture the WeChat login QR window.",
            ));
        }
        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win, false)?;
        let login_state = crate::vision::detect_login_state(&snap);
        let full = Rect::new(0.0, 0.0, snap.window.bounds.width, snap.window.bounds.height);
        let (rgba, w, h) = snap.crop_rgba_logical(full);
        let Some(img) = image::RgbaImage::from_raw(w, h, rgba) else {
            return Err(WeChatError::new(
                "capture_failed",
                "Failed to construct RGBA image from WeChat window snapshot.",
            ));
        };
        let mut png_bytes = Vec::new();
        let mut cursor = std::io::Cursor::new(&mut png_bytes);
        img.write_to(&mut cursor, image::ImageFormat::Png)
            .map_err(|e| WeChatError::new("encode_failed", format!("PNG encode failed: {e}")))?;
        let image_base64 = wechat_protocol::encode_base64(&png_bytes);
        Ok(ToolResponse::ok_value(json!({
            "login_state": login_state,
            "width": w,
            "height": h,
            "mime_type": "image/png",
            "image_base64": image_base64,
        })))
    }

    pub fn list_wechat_instances(&self) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let instances = find_wechat_instances_enriched(None);
        Ok(ToolResponse::ok_value(json!({
            "count": instances.len(),
            "instances": instances,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 2. Inbox, Reading & Polling
    // ─────────────────────────────────────────────────────────────────────────

    pub fn list_recent_chats(
        &self,
        limit: usize,
        unread_only: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let resolved_pid = win.pid;
        let snap = WindowSnapshot::capture(win, false)?;
        let layout = MainWindowLayout::detect(&snap);
        let active_chat = detect_active_chat_title(&snap, &layout);
        let mut chats = parse_sidebar_chats(&snap, &layout);

        if unread_only {
            chats.retain(|c| c.unread);
        }
        chats.truncate(limit.max(1));

        let total_unread: u32 = chats.iter().filter_map(|c| c.unread_count).sum();
        Ok(ToolResponse::ok_value(json!({
            "pid": resolved_pid,
            "active_chat": active_chat,
            "total_unread": total_unread,
            "count": chats.len(),
            "chats": chats,
        })))
    }

    pub fn poll_unread_updates(
        &self,
        reset_baseline: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let resolved_pid = win.pid;
        let snap = WindowSnapshot::capture(win, false)?;
        let layout = MainWindowLayout::detect(&snap);
        let chats = parse_sidebar_chats(&snap, &layout);

        let mut all_baselines = self.unread_baseline.lock().unwrap();
        let baseline = all_baselines.entry(resolved_pid).or_default();
        if reset_baseline {
            baseline.clear();
        }

        let mut deltas: Vec<UnreadDelta> = Vec::new();
        let mut current_map: HashMap<String, u32> = HashMap::new();
        let mut total_unread: u32 = 0;

        for chat in &chats {
            let cur = chat.unread_count.unwrap_or(0);
            total_unread += cur;
            current_map.insert(chat.name.clone(), cur);
            let prev = *baseline.get(&chat.name).unwrap_or(&0);
            if cur > prev {
                deltas.push(UnreadDelta {
                    name: chat.name.clone(),
                    previous_unread: prev,
                    current_unread: cur,
                    mentioned_me: chat.mentioned_me,
                    preview: chat.preview.clone(),
                    time: chat.time.clone(),
                });
            }
        }

        *baseline = current_map;

        Ok(ToolResponse::ok_value(json!({
            "pid": resolved_pid,
            "has_updates": !deltas.is_empty(),
            "total_unread": total_unread,
            "deltas": deltas,
            "chats": chats,
        })))
    }

    pub fn fetch_messages_by_chat(
        &self,
        chat_name: &str,
        limit: usize,
        offset: usize,
        _expand_forwarded: bool,
        _transcribe_voice: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;

        let mut collected: Vec<ChatMessage> = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();
        let target_total = limit.saturating_add(offset).max(1);

        let max_pages = target_total.div_ceil(6).clamp(1, 12);
        for page in 0..max_pages {
            let snap = WindowSnapshot::capture(win.clone(), false)?;
            let layout = MainWindowLayout::detect(&snap);
            let page_msgs = parse_chat_messages(&snap, &layout);

            let mut added = 0;
            // Prepend older pages while deduplicating across pages (preserving repeated
            // identical messages within the same page via per-page occurrence index)
            let mut fresh = Vec::new();
            let mut page_counts: HashMap<String, usize> = HashMap::new();
            for m in page_msgs {
                let base_key = format!("{:?}|{}|{}", m.sender, m.time.as_deref().unwrap_or(""), m.text);
                let occ = page_counts.entry(base_key.clone()).or_insert(0);
                *occ += 1;
                let key = format!("{}#{}", base_key, *occ);
                if seen.insert(key) {
                    fresh.push(m);
                    added += 1;
                }
            }

            if page == 0 {
                collected.extend(fresh);
            } else {
                fresh.extend(collected);
                collected = fresh;
            }

            if collected.len() >= target_total || (page > 0 && added == 0) {
                break;
            }

            // Scroll UP to fetch older history
            let (mx, my) = layout.message_area_rect.center();
            scroll_local(&win, mx, my, 180, 4)?;
            sleep_ms(220);
        }

        let total = collected.len();
        let end = total.saturating_sub(offset);
        let start = end.saturating_sub(limit);
        let slice = collected[start..end].to_vec();
        let has_more = start > 0;

        Ok(ToolResponse::ok_value(json!({
            "pid": win.pid,
            "chat_name": opened,
            "count": slice.len(),
            "offset": offset,
            "has_more": has_more,
            "next_offset": if has_more { Some(offset + slice.len()) } else { None },
            "messages": slice,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 3. Search
    // ─────────────────────────────────────────────────────────────────────────

    pub fn search_chat_messages(
        &self,
        query: &str,
        chat_name: Option<&str>,
        limit: usize,
        offset: usize,
        _max_chats: usize,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let q = query.trim();
        if q.is_empty() {
            return Err(WeChatError::new("invalid_argument", "query cannot be empty."));
        }

        let mut hits: Vec<SearchHit> = Vec::new();
        if let Some(target_chat) = chat_name {
            let opened = open_chat_by_name(&win, target_chat)?;
            let snap = WindowSnapshot::capture(win.clone(), false)?;
            let layout = MainWindowLayout::detect(&snap);
            let msgs = parse_chat_messages(&snap, &layout);
            let needle = q.to_lowercase();
            for m in msgs {
                if m.text.to_lowercase().contains(&needle) {
                    hits.push(SearchHit {
                        chat_name: opened.clone(),
                        sender: Some(format!("{:?}", m.sender)),
                        text: m.text,
                        time: m.time,
                        category: m.msg_type,
                    });
                }
            }
        } else {
            // Use sidebar global search
            let snap = WindowSnapshot::capture(win.clone(), false)?;
            let layout = MainWindowLayout::detect(&snap);
            let (sx, sy) = layout.search_box_rect.center();
            click_local(&win, sx, sy)?;
            press_key(&win, KEY_A, FLAG_COMMAND)?;
            press_key(&win, KEY_BACKSPACE, 0)?;
            type_text(&win, q)?;
            sleep_ms(400);

            let res_snap = WindowSnapshot::capture(win.clone(), false)?;
            let res_layout = MainWindowLayout::detect(&res_snap);
            let rows = parse_sidebar_chats(&res_snap, &res_layout);
            for r in rows {
                hits.push(SearchHit {
                    chat_name: r.name,
                    sender: None,
                    text: r.preview.unwrap_or_default(),
                    time: r.time,
                    category: Some("chat".to_string()),
                });
            }
            // Clear search box
            press_key(&win, KEY_ESCAPE, 0)?;
        }

        let paged: Vec<SearchHit> = hits.into_iter().skip(offset).take(limit.max(1)).collect();
        Ok(ToolResponse::ok_value(json!({
            "query": q,
            "count": paged.len(),
            "offset": offset,
            "hits": paged,
        })))
    }

    pub fn search_chat_history(
        &self,
        chat_name: &str,
        category: &str,
        query: Option<&str>,
        date_from: Option<&str>,
        date_to: Option<&str>,
        limit: usize,
        offset: usize,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;

        // Gather messages and filter by query/category
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let msgs = parse_chat_messages(&snap, &layout);
        let q_lower = query.map(|s| s.trim().to_lowercase());

        let filtered: Vec<SearchHit> = msgs
            .into_iter()
            .filter(|m| {
                if let Some(ref ql) = q_lower {
                    if !ql.is_empty() && !m.text.to_lowercase().contains(ql) {
                        return false;
                    }
                }
                if category != "all" {
                    let mt = m.msg_type.as_deref().unwrap_or("text");
                    if category == "links" && !m.text.contains("http") {
                        return false;
                    }
                    if category == "files" && mt != "file" && !m.text.contains('.') {
                        return false;
                    }
                }
                true
            })
            .skip(offset)
            .take(limit.max(1))
            .map(|m| SearchHit {
                chat_name: opened.clone(),
                sender: Some(format!("{:?}", m.sender)),
                text: m.text,
                time: m.time,
                category: Some(category.to_string()),
            })
            .collect();

        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "category": category,
            "query": query,
            "date_from": date_from,
            "date_to": date_to,
            "count": filtered.len(),
            "hits": filtered,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 4. Sending, Replying, Forwarding, Recall, Delete
    // ─────────────────────────────────────────────────────────────────────────

    #[allow(clippy::too_many_arguments)]
    pub fn reply_to_messages_by_chat(
        &self,
        chat_name: &str,
        messages: &[String],
        file_paths: &[String],
        quote_message: Option<&str>,
        _quote_sender: Option<&str>,
        quote_occurrence: usize,
        mention_users: &[String],
        mention_all: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if messages.is_empty() && file_paths.is_empty() {
            return Err(WeChatError::new(
                "invalid_argument",
                "At least one message or file_path must be provided.",
            ));
        }

        // Validate file paths before touching GUI
        for p in file_paths {
            if !Path::new(p).exists() {
                return Err(WeChatError::new(
                    "file_not_found",
                    format!("Attachment file does not exist: {}", p),
                ));
            }
        }

        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;

        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        // Optional quote-reply: right-click the matched bubble and pick "Quote" / "引用"
        let mut quoted = false;
        if let Some(q_text) = quote_message {
            if let Some(target_rect) =
                find_ocr_target(&snap, layout.message_area_rect, q_text, quote_occurrence)
            {
                let (bx, by) = target_rect.center();
                right_click_local(&win, bx, by)?;
                sleep_ms(220);
                let menu_snap = WindowSnapshot::capture_with_popups(win.clone(), false)?;
                if let Some(q_item) = find_ocr_target(
                    &menu_snap,
                    Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height()),
                    "Quote",
                    1,
                )
                .or_else(|| {
                    find_ocr_target(
                        &menu_snap,
                        Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height()),
                        "引用",
                        1,
                    )
                }) {
                    let (qx, qy) = q_item.center();
                    click_local(&win, qx, qy)?;
                    sleep_ms(120);
                    quoted = true;
                } else {
                    press_key(&win, KEY_ESCAPE, 0)?;
                }
            }
        }

        // Focus composer
        let (cx, cy) = layout.composer_rect.center();
        click_local(&win, cx, cy)?;
        sleep_ms(80);

        // Send files first so any @mentions apply to the text message rather than getting flushed with files
        if !file_paths.is_empty() {
            paste_files(&win, file_paths)?;
            sleep_ms(180);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(240);
        }

        // Optional @mentions
        if mention_all {
            type_text(&win, "@All")?;
            sleep_ms(150);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(60);
        }
        for user in mention_users {
            type_text(&win, &format!("@{}", user))?;
            sleep_ms(180);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(60);
        }

        // Send each text message
        let mut sent_messages = Vec::new();
        for msg in messages {
            let trimmed = msg.trim();
            if trimmed.is_empty() {
                continue;
            }
            if trimmed.contains('\n') {
                paste_text(&win, trimmed)?;
            } else {
                type_text(&win, trimmed)?;
            }
            sleep_ms(60);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(140);
            sent_messages.push(trimmed.to_string());
        }

        Ok(ToolResponse::ok_value(json!({
            "pid": win.pid,
            "chat_name": opened,
            "sent_messages": sent_messages,
            "sent_files": file_paths,
            "quoted": quoted,
            "mention_all": mention_all,
            "mention_users": mention_users,
        })))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn forward_message_by_chat(
        &self,
        to_chat_name: &[String],
        from_chat_name: Option<&str>,
        query: Option<&str>,
        message_type: Option<&str>,
        occurrence: usize,
        leave_message: Option<&str>,
        confirm_forward: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if to_chat_name.is_empty() || to_chat_name.len() > 9 {
            return Err(WeChatError::new(
                "invalid_argument",
                "to_chat_name must contain between 1 and 9 recipients.",
            ));
        }

        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = if let Some(from) = from_chat_name {
            open_chat_by_name(&win, from)?
        } else {
            let snap = WindowSnapshot::capture(win.clone(), false)?;
            let layout = MainWindowLayout::detect(&snap);
            detect_active_chat_title(&snap, &layout).unwrap_or_default()
        };

        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let q = query.unwrap_or("");
        let matched = if !q.is_empty() {
            find_ocr_target(&snap, layout.message_area_rect, q, occurrence)
        } else {
            None
        };

        if !confirm_forward {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "from_chat_name": opened,
                "to_chat_name": to_chat_name,
                "query": query,
                "message_type": message_type,
                "matched_on_screen": matched.is_some(),
                "leave_message": leave_message,
                "next_step": "Re-call with confirm_forward=true to forward.",
            })));
        }

        let target_rect = matched.ok_or_else(|| {
            WeChatError::new(
                "message_not_found",
                format!("Could not locate message matching '{}' on screen.", q),
            )
        })?;

        let (bx, by) = target_rect.center();
        right_click_local(&win, bx, by)?;
        sleep_ms(220);

        let menu_snap = WindowSnapshot::capture_with_popups(win.clone(), false)?;
        let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
        let fwd_item = find_ocr_target(&menu_snap, full, "Forward", 1)
            .or_else(|| find_ocr_target(&menu_snap, full, "转发", 1))
            .ok_or_else(|| {
                let _ = press_key(&win, KEY_ESCAPE, 0);
                WeChatError::new("menu_item_not_found", "Could not find Forward context menu item.")
            })?;

        let (fx, fy) = fwd_item.center();
        click_local(&win, fx, fy)?;
        sleep_ms(300);

        // Type first recipient and confirm in the SessionPicker dialog
        for recipient in to_chat_name {
            type_text(&win, recipient)?;
            sleep_ms(260);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(160);
        }
        press_key(&win, KEY_RETURN, 0)?;
        sleep_ms(200);

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "forwarded": true,
            "from_chat_name": opened,
            "to_chat_name": to_chat_name,
        })))
    }

    pub fn recall_message(
        &self,
        chat_name: &str,
        query: Option<&str>,
        occurrence: usize,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let target_rect = if let Some(q) = query {
            find_ocr_target(&snap, layout.message_area_rect, q, occurrence)
        } else {
            // Latest right-side bubble
            let mut boxes = snap.ocr_rect(layout.message_area_rect);
            let mid = layout.message_area_rect.x + layout.message_area_rect.width * 0.55;
            boxes.retain(|b| b.rect.x > mid);
            boxes.sort_by(|a, b| b.rect.y.total_cmp(&a.rect.y));
            boxes.first().map(|b| b.rect)
        };

        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "chat_name": opened,
                "matched": target_rect.is_some(),
                "next_step": "Re-call with confirm=true to recall the message (within WeChat's 2-minute window).",
            })));
        }

        let rect = target_rect.ok_or_else(|| {
            WeChatError::new("message_not_found", "No matching message found to recall.")
        })?;
        let (bx, by) = rect.center();
        right_click_local(&win, bx, by)?;
        sleep_ms(220);

        let menu_snap = WindowSnapshot::capture_with_popups(win.clone(), false)?;
        let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
        let item = find_ocr_target(&menu_snap, full, "Recall", 1)
            .or_else(|| find_ocr_target(&menu_snap, full, "撤回", 1))
            .ok_or_else(|| {
                let _ = press_key(&win, KEY_ESCAPE, 0);
                WeChatError::new(
                    "recall_unavailable",
                    "Recall option was not shown (message may be older than 2 minutes or not sent by you).",
                )
            })?;
        let (ix, iy) = item.center();
        click_local(&win, ix, iy)?;
        sleep_ms(200);

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "recalled": true,
            "chat_name": opened,
        })))
    }

    pub fn delete_message(
        &self,
        chat_name: &str,
        query: &str,
        occurrence: usize,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let target_rect = find_ocr_target(&snap, layout.message_area_rect, query, occurrence);

        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "chat_name": opened,
                "query": query,
                "matched": target_rect.is_some(),
                "next_step": "Re-call with confirm=true to delete this message locally.",
            })));
        }

        let rect = target_rect.ok_or_else(|| {
            WeChatError::new("message_not_found", "No matching message found to delete.")
        })?;
        let (bx, by) = rect.center();
        right_click_local(&win, bx, by)?;
        sleep_ms(220);

        let menu_snap = WindowSnapshot::capture_with_popups(win.clone(), false)?;
        let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
        let item = find_ocr_target(&menu_snap, full, "Delete", 1)
            .or_else(|| find_ocr_target(&menu_snap, full, "删除", 1))
            .ok_or_else(|| {
                let _ = press_key(&win, KEY_ESCAPE, 0);
                WeChatError::new("menu_item_not_found", "Delete menu item not found.")
            })?;
        let (ix, iy) = item.center();
        click_local(&win, ix, iy)?;
        sleep_ms(180);
        press_key(&win, KEY_RETURN, 0)?;

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "deleted": true,
            "chat_name": opened,
            "query": query,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 5. Media & Links
    // ─────────────────────────────────────────────────────────────────────────

    #[allow(clippy::too_many_arguments)]
    pub fn download_chat_media(
        &self,
        chat_name: &str,
        query: Option<&str>,
        media_type: Option<&str>,
        occurrence: usize,
        output_dir: Option<&str>,
        _forwarded_query: Option<&str>,
        _sub_index: Option<usize>,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let out_dir = output_dir.unwrap_or("/tmp/wechat-mcp-media");
        std::fs::create_dir_all(out_dir).map_err(|e| {
            WeChatError::new("io_error", format!("Failed to create output_dir: {}", e))
        })?;

        let is_placeholder_query = query.map(|q| {
            let l = q.trim().to_lowercase();
            l.is_empty()
                || l.contains("[photo]")
                || l.contains("[image]")
                || l.contains("[图片]")
                || l.contains("[sticker]")
                || l.contains("[表情]")
                || l.contains("[动画表情]")
        }).unwrap_or(true);

        let target_rect = query
            .filter(|_| !is_placeholder_query)
            .and_then(|q| find_ocr_target(&snap, layout.message_area_rect, q, occurrence))
            .or_else(|| detect_visual_media_bubble(&snap, layout.message_area_rect, occurrence))
            .unwrap_or(layout.message_area_rect);

        // Try native WeChat right-click "Save As..." / "另存为..." when a specific target is matched,
        // unless caller asked for a silent viewport preview ("image_preview" / "sticker_preview").
        let silent_preview = matches!(media_type, Some("image_preview") | Some("sticker_preview"));
        let ts = chrono::Utc::now().timestamp_millis();
        let file_name = format!("wechat_media_{}.png", ts);
        let out_dir_clean = out_dir.trim_end_matches('/');
        let mut file_path = format!("{}/{}", out_dir_clean, file_name);
        let mut saved_native = false;
        let mut voice_transcription: Option<String> = None;
        if query.is_some() && !silent_preview {
            let (tx, ty) = target_rect.center();
            let _ = right_click_local(&win, tx, ty);
            sleep_ms(220);
            if let Ok(menu_snap) = WindowSnapshot::capture_with_popups(win.clone(), false) {
                let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
                if let Some(save_item) = find_ocr_target(&menu_snap, full, "Save As", 1)
                    .or_else(|| find_ocr_target(&menu_snap, full, "另存为", 1))
                {
                    let (sx, sy) = save_item.center();
                    let _ = click_local(&win, sx, sy);
                    sleep_ms(450);
                    // Open "Go to Folder" (Cmd+Shift+G) with the existing target directory
                    let _ = press_key(&win, 0x05 /* G */, FLAG_COMMAND | 0x0002_0000);
                    sleep_ms(220);
                    let _ = paste_text(&win, out_dir_clean);
                    sleep_ms(160);
                    let _ = press_key(&win, KEY_RETURN, 0);
                    sleep_ms(280);
                    // Confirm Save in NSSavePanel
                    let before_entries: HashSet<String> = std::fs::read_dir(out_dir_clean)
                        .ok()
                        .map(|rd| {
                            rd.filter_map(|e| e.ok())
                                .map(|e| e.path().to_string_lossy().to_string())
                                .collect()
                        })
                        .unwrap_or_default();
                    let _ = press_key(&win, KEY_RETURN, 0);
                    sleep_ms(500);
                    if let Ok(rd) = std::fs::read_dir(out_dir_clean) {
                        for entry in rd.filter_map(|e| e.ok()) {
                            let p = entry.path().to_string_lossy().to_string();
                            if !before_entries.contains(&p) && entry.path().is_file() {
                                file_path = p;
                                saved_native = true;
                                break;
                            }
                        }
                    }
                    if !saved_native {
                        let _ = press_key(&win, KEY_ESCAPE, 0);
                    }
                } else if matches!(media_type, Some("voice") | Some("audio")) {
                    // macOS WeChat does not expose Save As for voice bubbles; attempt Audio-to-Text
                    if let Some(tr_item) = find_ocr_target(&menu_snap, full, "Audio to Text", 1)
                        .or_else(|| find_ocr_target(&menu_snap, full, "Convert to Text", 1))
                        .or_else(|| find_ocr_target(&menu_snap, full, "转文字", 1))
                    {
                        let (ix, iy) = tr_item.center();
                        let _ = click_local(&win, ix, iy);
                        sleep_ms(900);
                        if let Ok(after_snap) = WindowSnapshot::capture(win.clone(), false) {
                            let after_layout = MainWindowLayout::detect(&after_snap);
                            let after_msgs = parse_chat_messages(&after_snap, &after_layout);
                            if let Some(last_m) = after_msgs.last() {
                                voice_transcription = Some(last_m.text.clone());
                            }
                        }
                    } else {
                        let _ = press_key(&win, KEY_ESCAPE, 0);
                    }
                } else {
                    let _ = press_key(&win, KEY_ESCAPE, 0);
                }
            }
        }

        let mut cw = 0u32;
        let mut ch = 0u32;
        if !saved_native {
            let (crop_rgba, w, h) = snap.crop_rgba_logical(target_rect);
            cw = w;
            ch = h;
            if cw > 0 && ch > 0 {
                if let Some(img) = image::RgbaImage::from_raw(cw, ch, crop_rgba) {
                    img.save(&file_path).map_err(|e| {
                        WeChatError::new("io_error", format!("Failed to save media PNG: {}", e))
                    })?;
                }
            }
        } else if let Ok(dim) = image::image_dimensions(&file_path) {
            cw = dim.0;
            ch = dim.1;
        }

        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "media_type": media_type.unwrap_or("image"),
            "path": file_path,
            "saved_native": saved_native,
            "transcription": voice_transcription,
            "width": cw,
            "height": ch,
        })))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn read_chat_link(
        &self,
        chat_name: &str,
        query: Option<&str>,
        occurrence: usize,
        _forwarded_query: Option<&str>,
        _sub_index: Option<usize>,
        include_content: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        static URL_RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
        let url_re = URL_RE.get_or_init(|| regex::Regex::new(r"https?://[^\s]+").unwrap());

        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let q = query.unwrap_or("http");
        let target = find_ocr_target(&snap, layout.message_area_rect, q, occurrence);
        let mut urls: Vec<String> = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();

        // If a link card was matched, try right-click -> "Copy Link" / "复制链接" / "Copy"
        if let Some(card_rect) = target {
            let _clip_guard = ffi::ClipboardGuard::capture();
            let _ = ffi::clipboard_set_text("");
            let (cx, cy) = card_rect.center();
            let _ = right_click_local(&win, cx, cy);
            sleep_ms(220);
            if let Ok(menu_snap) = WindowSnapshot::capture_with_popups(win.clone(), false) {
                let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
                if let Some(copy_item) = find_ocr_target(&menu_snap, full, "Copy Link", 1)
                    .or_else(|| find_ocr_target(&menu_snap, full, "复制链接", 1))
                    .or_else(|| find_ocr_target(&menu_snap, full, "Copy", 1))
                    .or_else(|| find_ocr_target(&menu_snap, full, "复制", 1))
                {
                    let (ix, iy) = copy_item.center();
                    let _ = click_local(&win, ix, iy);
                    sleep_ms(180);
                    if let Some(clip) = ffi::clipboard_get_text() {
                        for cap in url_re.find_iter(&clip) {
                            let u = cap.as_str().to_string();
                            if seen.insert(u.clone()) {
                                urls.push(u);
                            }
                        }
                    }
                } else {
                    let _ = press_key(&win, KEY_ESCAPE, 0);
                }
            }
        }

        let msgs = parse_chat_messages(&snap, &layout);
        for m in &msgs {
            for cap in url_re.find_iter(&m.text) {
                let u = cap.as_str().to_string();
                if seen.insert(u.clone()) {
                    urls.push(u);
                }
            }
        }

        let primary_url = urls.first().cloned();
        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "query": query,
            "matched_card": target.is_some(),
            "primary_url": primary_url,
            "urls": urls,
            "include_content": include_content,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 6. Chat Session Management (Pin / Mute / Mark Read / Unread / Hide / Delete)
    // ─────────────────────────────────────────────────────────────────────────

    pub fn manage_chat_session(
        &self,
        chat_name: &str,
        action: &str,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let valid = [
            "pin",
            "unpin",
            "mute",
            "unmute",
            "mark_read",
            "mark_unread",
            "hide",
            "delete",
        ];
        if !valid.contains(&action) {
            return Err(WeChatError::new(
                "invalid_argument",
                format!("Invalid action '{}'. Expected one of: {:?}", action, valid),
            ));
        }

        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let row_rect = find_ocr_target(&snap, layout.chat_list_rect, chat_name, 1);
        if !confirm && (action == "delete" || action == "hide") {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "chat_name": chat_name,
                "action": action,
                "visible_in_sidebar": row_rect.is_some(),
                "next_step": "Re-call with confirm=true to execute.",
            })));
        }

        let rect = row_rect.ok_or_else(|| {
            WeChatError::new(
                "chat_not_visible",
                format!("Chat '{}' is not currently visible in the sidebar.", chat_name),
            )
        })?;

        let (rx, ry) = rect.center();
        right_click_local(&win, rx, ry)?;
        sleep_ms(220);

        let labels: (&str, &str) = match action {
            "pin" => ("Sticky on Top", "置顶"),
            "unpin" => ("Remove from Top", "取消置顶"),
            "mute" => ("Mute Notifications", "消息免打扰"),
            "unmute" => ("Unmute Notifications", "开启新消息提醒"),
            "mark_read" => ("Mark as Read", "标为已读"),
            "mark_unread" => ("Mark as Unread", "标为未读"),
            "hide" => ("Hide Chat", "不显示聊天"),
            "delete" => ("Delete Chat", "删除聊天"),
            _ => unreachable!(),
        };

        let menu_snap = WindowSnapshot::capture_with_popups(win.clone(), false)?;
        let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
        let item = find_ocr_target(&menu_snap, full, labels.0, 1)
            .or_else(|| find_ocr_target(&menu_snap, full, labels.1, 1))
            .ok_or_else(|| {
                let _ = press_key(&win, KEY_ESCAPE, 0);
                WeChatError::new(
                    "menu_item_not_found",
                    format!("Context menu item for '{}' ({}/{}) not found.", action, labels.0, labels.1),
                )
            })?;

        let (ix, iy) = item.center();
        click_local(&win, ix, iy)?;
        sleep_ms(180);

        Ok(ToolResponse::ok_value(json!({
            "chat_name": chat_name,
            "action": action,
            "applied": true,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 7. Chat / Contact / Group Info & Editing
    // ─────────────────────────────────────────────────────────────────────────

    pub fn get_chat_info(&self, chat_name: &str, pid: Option<i32>) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        // Click the "..." button on the top-right of chat header to open info drawer
        let dots_x = layout.chat_header_rect.right() - 24.0;
        let dots_y = layout.chat_header_rect.y + layout.chat_header_rect.height / 2.0;
        click_local(&win, dots_x, dots_y)?;
        sleep_ms(300);

        let drawer_snap = WindowSnapshot::capture(win.clone(), false)?;
        let drawer_rect = Rect::new(
            drawer_snap.logical_width() * 0.65,
            0.0,
            drawer_snap.logical_width() * 0.35,
            drawer_snap.logical_height(),
        );
        let boxes = drawer_snap.ocr_rect(drawer_rect);
        let lines: Vec<String> = boxes.into_iter().map(|b| b.text).collect();

        // Dismiss drawer
        press_key(&win, KEY_ESCAPE, 0)?;

        let member_count = extract_member_count(&opened);
        let is_group = member_count.is_some()
            || lines.iter().any(|l| {
                l.contains("Group Notice")
                    || l.contains("群公告")
                    || l.contains("My Alias")
                    || l.contains("我在本群的昵称")
            });

        let info = ChatInfo {
            chat_name: opened,
            is_group,
            member_count,
            group_notice: None,
            group_remark: None,
            my_alias: None,
            members: Vec::new(),
            wechat_id: None,
            nickname: None,
            remark: None,
            region: None,
            description: None,
            tags: Vec::new(),
        };

        let mut val = serde_json::to_value(info).unwrap();
        if let Value::Object(ref mut m) = val {
            m.insert("raw_drawer_lines".to_string(), json!(lines));
        }
        Ok(ToolResponse::ok_value(val))
    }

    pub fn edit_contact_info(
        &self,
        chat_name: &str,
        remark: Option<&str>,
        description: Option<&str>,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if remark.is_none() && description.is_none() {
            return Err(WeChatError::new(
                "invalid_argument",
                "Provide at least one of remark or description.",
            ));
        }
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let dots_x = layout.chat_header_rect.right() - 24.0;
        let dots_y = layout.chat_header_rect.y + layout.chat_header_rect.height / 2.0;
        click_local(&win, dots_x, dots_y)?;
        sleep_ms(300);

        let drawer_snap = WindowSnapshot::capture(win.clone(), false)?;
        let drawer_rect = Rect::new(
            drawer_snap.logical_width() * 0.65,
            0.0,
            drawer_snap.logical_width() * 0.35,
            drawer_snap.logical_height(),
        );

        let mut edited_fields = Vec::new();
        if let Some(rem) = remark {
            if let Some(target) = find_ocr_target(&drawer_snap, drawer_rect, "Remark", 1)
                .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "备注", 1))
            {
                click_local(&win, target.right() + 24.0, target.y + target.height / 2.0)?;
                sleep_ms(140);
                press_key(&win, KEY_A, FLAG_COMMAND)?;
                press_key(&win, KEY_BACKSPACE, 0)?;
                type_text(&win, rem)?;
                press_key(&win, KEY_RETURN, 0)?;
                sleep_ms(160);
                edited_fields.push("remark");
            }
        }
        if let Some(desc) = description {
            if let Some(target) = find_ocr_target(&drawer_snap, drawer_rect, "Description", 1)
                .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "描述", 1))
            {
                click_local(&win, target.right() + 24.0, target.y + target.height / 2.0)?;
                sleep_ms(140);
                press_key(&win, KEY_A, FLAG_COMMAND)?;
                press_key(&win, KEY_BACKSPACE, 0)?;
                type_text(&win, desc)?;
                press_key(&win, KEY_RETURN, 0)?;
                sleep_ms(160);
                edited_fields.push("description");
            }
        }

        let _ = press_key(&win, KEY_ESCAPE, 0);

        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "remark": remark,
            "description": description,
            "edited_fields": edited_fields,
            "updated": !edited_fields.is_empty(),
        })))
    }

    pub fn edit_group_chat_info(
        &self,
        chat_name: &str,
        group_remark: Option<&str>,
        my_alias_in_group: Option<&str>,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if group_remark.is_none() && my_alias_in_group.is_none() {
            return Err(WeChatError::new(
                "invalid_argument",
                "Provide at least one of group_remark or my_alias_in_group.",
            ));
        }
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let dots_x = layout.chat_header_rect.right() - 24.0;
        let dots_y = layout.chat_header_rect.y + layout.chat_header_rect.height / 2.0;
        click_local(&win, dots_x, dots_y)?;
        sleep_ms(300);

        let drawer_snap = WindowSnapshot::capture(win.clone(), false)?;
        let drawer_rect = Rect::new(
            drawer_snap.logical_width() * 0.65,
            0.0,
            drawer_snap.logical_width() * 0.35,
            drawer_snap.logical_height(),
        );

        let mut edited_fields = Vec::new();
        if let Some(grem) = group_remark {
            if let Some(target) = find_ocr_target(&drawer_snap, drawer_rect, "Remark", 1)
                .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "备注", 1))
            {
                click_local(&win, target.x + 20.0, target.bottom() + 14.0)?;
                sleep_ms(140);
                press_key(&win, KEY_A, FLAG_COMMAND)?;
                press_key(&win, KEY_BACKSPACE, 0)?;
                type_text(&win, grem)?;
                press_key(&win, KEY_RETURN, 0)?;
                sleep_ms(160);
                edited_fields.push("group_remark");
            }
        }
        if let Some(alias) = my_alias_in_group {
            if let Some(target) = find_ocr_target(&drawer_snap, drawer_rect, "My Alias", 1)
                .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "我在本群的昵称", 1))
            {
                click_local(&win, target.x + 20.0, target.bottom() + 14.0)?;
                sleep_ms(140);
                press_key(&win, KEY_A, FLAG_COMMAND)?;
                press_key(&win, KEY_BACKSPACE, 0)?;
                type_text(&win, alias)?;
                press_key(&win, KEY_RETURN, 0)?;
                sleep_ms(160);
                edited_fields.push("my_alias_in_group");
            }
        }

        let _ = press_key(&win, KEY_ESCAPE, 0);

        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "group_remark": group_remark,
            "my_alias_in_group": my_alias_in_group,
            "edited_fields": edited_fields,
            "updated": !edited_fields.is_empty(),
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 8. Group Management (NEW)
    // ─────────────────────────────────────────────────────────────────────────

    pub fn create_group_chat(
        &self,
        members: &[String],
        group_name: Option<&str>,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if members.len() < 2 {
            return Err(WeChatError::new(
                "invalid_argument",
                "At least 2 members are required to create a group chat.",
            ));
        }
        let _guard = self.gui_lock.lock();
        let _win = find_main_window(pid)?;

        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "members": members,
                "group_name": group_name,
                "next_step": "Re-call with confirm=true to create the group chat.",
            })));
        }

        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        // Click '+' button next to search box
        let plus_x = layout.search_box_rect.right() + 20.0;
        let plus_y = layout.search_box_rect.y + layout.search_box_rect.height / 2.0;
        click_local(&win, plus_x, plus_y)?;
        sleep_ms(260);

        for m in members {
            type_text(&win, m)?;
            sleep_ms(240);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(140);
        }
        // Confirm group creation by clicking Done/完成 or pressing Return
        if let Ok(dialog_snap) = WindowSnapshot::capture_with_popups(win.clone(), false) {
            let full = Rect::new(0.0, 0.0, dialog_snap.logical_width(), dialog_snap.logical_height());
            if let Some(done_btn) = find_ocr_target(&dialog_snap, full, "Done", 1)
                .or_else(|| find_ocr_target(&dialog_snap, full, "完成", 1))
                .or_else(|| find_ocr_target(&dialog_snap, full, "OK", 1))
            {
                let _ = click_local(&win, done_btn.center().0, done_btn.center().1);
            } else {
                let _ = press_key(&win, KEY_RETURN, 0);
            }
        } else {
            let _ = press_key(&win, KEY_RETURN, 0);
        }
        sleep_ms(240);

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "created": true,
            "members": members,
            "group_name": group_name,
        })))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn manage_group_chat(
        &self,
        chat_name: &str,
        action: &str,
        members: &[String],
        new_name: Option<&str>,
        notice: Option<&str>,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let valid = [
            "invite_members",
            "remove_members",
            "rename_group",
            "edit_notice",
            "leave_group",
        ];
        if !valid.contains(&action) {
            return Err(WeChatError::new(
                "invalid_argument",
                format!("Invalid group action '{}'. Expected one of: {:?}", action, valid),
            ));
        }

        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;

        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "chat_name": opened,
                "action": action,
                "members": members,
                "new_name": new_name,
                "notice": notice,
                "next_step": "Re-call with confirm=true to execute this group action.",
            })));
        }

        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let dots_x = layout.chat_header_rect.right() - 24.0;
        let dots_y = layout.chat_header_rect.y + layout.chat_header_rect.height / 2.0;
        click_local(&win, dots_x, dots_y)?;
        sleep_ms(300);

        let drawer_snap = WindowSnapshot::capture(win.clone(), false)?;
        let drawer_rect = Rect::new(
            drawer_snap.logical_width() * 0.65,
            0.0,
            drawer_snap.logical_width() * 0.35,
            drawer_snap.logical_height(),
        );

        let mut applied = false;
        match action {
            "invite_members" => {
                if let Some(add_btn) = find_ocr_target(&drawer_snap, drawer_rect, "Add", 1)
                    .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "添加", 1))
                {
                    let (ax, ay) = add_btn.center();
                    click_local(&win, ax, ay)?;
                    sleep_ms(260);
                    for m in members {
                        type_text(&win, m)?;
                        sleep_ms(220);
                        press_key(&win, KEY_RETURN, 0)?;
                        sleep_ms(140);
                    }
                    press_key(&win, KEY_RETURN, 0)?;
                    applied = true;
                }
            }
            "remove_members" => {
                if let Some(rm_btn) = find_ocr_target(&drawer_snap, drawer_rect, "Remove", 1)
                    .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "移出", 1))
                {
                    let (rx, ry) = rm_btn.center();
                    click_local(&win, rx, ry)?;
                    sleep_ms(260);
                    for m in members {
                        type_text(&win, m)?;
                        sleep_ms(220);
                        press_key(&win, KEY_RETURN, 0)?;
                        sleep_ms(140);
                    }
                    press_key(&win, KEY_RETURN, 0)?;
                    applied = true;
                }
            }
            "rename_group" => {
                if let Some(name) = new_name {
                    if let Some(lbl) = find_ocr_target(&drawer_snap, drawer_rect, "Group Name", 1)
                        .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "群聊名称", 1))
                    {
                        click_local(&win, lbl.x + 20.0, lbl.bottom() + 14.0)?;
                        sleep_ms(160);
                        press_key(&win, KEY_A, FLAG_COMMAND)?;
                        press_key(&win, KEY_BACKSPACE, 0)?;
                        type_text(&win, name)?;
                        press_key(&win, KEY_RETURN, 0)?;
                        applied = true;
                    }
                }
            }
            "edit_notice" => {
                if let Some(text) = notice {
                    if let Some(lbl) = find_ocr_target(&drawer_snap, drawer_rect, "Group Notice", 1)
                        .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, "群公告", 1))
                    {
                        let (lx, ly) = lbl.center();
                        click_local(&win, lx, ly)?;
                        sleep_ms(260);
                        press_key(&win, KEY_A, FLAG_COMMAND)?;
                        press_key(&win, KEY_BACKSPACE, 0)?;
                        paste_text(&win, text)?;
                        sleep_ms(180);
                        // Click Done/Publish button so the notice is saved instead of discarded by Escape
                        if let Ok(notice_snap) = WindowSnapshot::capture_with_popups(win.clone(), false) {
                            let full = Rect::new(
                                0.0,
                                0.0,
                                notice_snap.logical_width(),
                                notice_snap.logical_height(),
                            );
                            if let Some(btn) = find_ocr_target(&notice_snap, full, "Done", 1)
                                .or_else(|| find_ocr_target(&notice_snap, full, "Publish", 1))
                                .or_else(|| find_ocr_target(&notice_snap, full, "完成", 1))
                                .or_else(|| find_ocr_target(&notice_snap, full, "发布", 1))
                            {
                                let _ = click_local(&win, btn.center().0, btn.center().1);
                                sleep_ms(220);
                                let _ = press_key(&win, KEY_RETURN, 0);
                                applied = true;
                            }
                        }
                    }
                }
            }
            "leave_group" => {
                scroll_local(&win, drawer_rect.center().0, drawer_rect.center().1, -240, 4)?;
                sleep_ms(200);
                let bottom_snap = WindowSnapshot::capture(win.clone(), false)?;
                if let Some(btn) = find_ocr_target(&bottom_snap, drawer_rect, "Leave", 1)
                    .or_else(|| find_ocr_target(&bottom_snap, drawer_rect, "退出群聊", 1))
                {
                    let (bx, by) = btn.center();
                    click_local(&win, bx, by)?;
                    sleep_ms(220);
                    press_key(&win, KEY_RETURN, 0)?;
                    applied = true;
                }
            }
            _ => {}
        }

        let _ = press_key(&win, KEY_ESCAPE, 0);

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "chat_name": opened,
            "action": action,
            "applied": applied,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 9. Contacts & Friend Requests
    // ─────────────────────────────────────────────────────────────────────────

    pub fn add_contact_by_wechat_id(
        &self,
        wechat_id: &str,
        greeting: Option<&str>,
        remark: Option<&str>,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let _win = find_main_window(pid)?;
        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "wechat_id": wechat_id,
                "greeting": greeting,
                "remark": remark,
                "next_step": "Re-call with confirm=true to send the friend request.",
            })));
        }
        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let rail_x = layout.rail_rect.x + layout.rail_rect.width / 2.0;
        click_local(&win, rail_x, 145.0)?;
        sleep_ms(220);
        let plus_x = layout.search_box_rect.right() + 20.0;
        let plus_y = layout.search_box_rect.y + layout.search_box_rect.height / 2.0;
        click_local(&win, plus_x, plus_y)?;
        sleep_ms(260);
        type_text(&win, wechat_id)?;
        sleep_ms(200);
        press_key(&win, KEY_RETURN, 0)?;
        sleep_ms(450);

        let res_snap = WindowSnapshot::capture(win.clone(), false)?;
        let full = Rect::new(0.0, 0.0, res_snap.logical_width(), res_snap.logical_height());
        let mut request_sent = false;
        if let Some(add_btn) = find_ocr_target(&res_snap, full, "Add to Contacts", 1)
            .or_else(|| find_ocr_target(&res_snap, full, "添加到通讯录", 1))
        {
            let (ax, ay) = add_btn.center();
            click_local(&win, ax, ay)?;
            sleep_ms(300);
            if let Some(g) = greeting {
                type_text(&win, g)?;
                sleep_ms(120);
            }
            press_key(&win, KEY_RETURN, 0)?;
            request_sent = true;
        }
        click_local(&win, rail_x, 96.0)?;

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "wechat_id": wechat_id,
            "greeting": greeting,
            "remark": remark,
            "request_sent": request_sent,
        })))
    }

    pub fn list_contacts(
        &self,
        query: Option<&str>,
        limit: usize,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        // Click Contacts icon (2nd icon on left rail)
        let rail_x = layout.rail_rect.x + layout.rail_rect.width / 2.0;
        click_local(&win, rail_x, 145.0)?;
        sleep_ms(260);

        let contacts_snap = WindowSnapshot::capture(win.clone(), false)?;
        let boxes = contacts_snap.ocr_rect(layout.chat_list_rect);

        // Switch back to Chats icon (1st icon on left rail)
        click_local(&win, rail_x, 96.0)?;

        let q_lower = query.map(|s| s.to_lowercase());
        let contacts: Vec<ContactEntry> = boxes
            .into_iter()
            .filter(|b| b.text.trim().len() > 1)
            .filter(|b| {
                if let Some(ref ql) = q_lower {
                    b.text.to_lowercase().contains(ql)
                } else {
                    true
                }
            })
            .take(limit.max(1))
            .map(|b| ContactEntry {
                name: b.text.trim().to_string(),
                section: "Contacts".to_string(),
                wechat_id: None,
                is_starred: false,
            })
            .collect();

        Ok(ToolResponse::ok_value(json!({
            "count": contacts.len(),
            "contacts": contacts,
        })))
    }

    pub fn list_friend_requests(&self, limit: usize, pid: Option<i32>) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let rail_x = layout.rail_rect.x + layout.rail_rect.width / 2.0;
        click_local(&win, rail_x, 145.0)?;
        sleep_ms(260);

        let contacts_snap = WindowSnapshot::capture(win.clone(), false)?;
        let mut requests: Vec<FriendRequest> = Vec::new();
        if let Some(nf) = find_ocr_target(&contacts_snap, layout.chat_list_rect, "New Friends", 1)
            .or_else(|| find_ocr_target(&contacts_snap, layout.chat_list_rect, "新的朋友", 1))
        {
            let (nx, ny) = nf.center();
            click_local(&win, nx, ny)?;
            sleep_ms(280);
            let nf_snap = WindowSnapshot::capture(win.clone(), false)?;
            let boxes = nf_snap.ocr_rect(layout.message_area_rect);
            for b in boxes.into_iter().take(limit.max(1)) {
                let txt = b.text.trim();
                if txt.len() > 1 && txt != "Accept" && txt != "接受" && txt != "Added" && txt != "已添加" {
                    requests.push(FriendRequest {
                        name: txt.to_string(),
                        message: None,
                        status: "pending".to_string(),
                    });
                }
            }
        }
        click_local(&win, rail_x, 96.0)?;

        Ok(ToolResponse::ok_value(json!({
            "limit": limit,
            "count": requests.len(),
            "requests": requests,
        })))
    }

    pub fn handle_friend_request(
        &self,
        name: &str,
        action: &str,
        remark: Option<&str>,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if action != "accept" && action != "ignore" {
            return Err(WeChatError::new(
                "invalid_argument",
                "action must be 'accept' or 'ignore'.",
            ));
        }
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "name": name,
                "action": action,
                "remark": remark,
                "next_step": "Re-call with confirm=true to apply.",
            })));
        }
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let rail_x = layout.rail_rect.x + layout.rail_rect.width / 2.0;
        click_local(&win, rail_x, 145.0)?;
        sleep_ms(240);
        let contacts_snap = WindowSnapshot::capture(win.clone(), false)?;
        let mut applied = false;
        if let Some(nf) = find_ocr_target(&contacts_snap, layout.chat_list_rect, "New Friends", 1)
            .or_else(|| find_ocr_target(&contacts_snap, layout.chat_list_rect, "新的朋友", 1))
        {
            click_local(&win, nf.center().0, nf.center().1)?;
            sleep_ms(260);
            let nf_snap = WindowSnapshot::capture(win.clone(), false)?;
            if let Some(row) = find_ocr_target(&nf_snap, layout.message_area_rect, name, 1) {
                let row_band = Rect::new(
                    layout.message_area_rect.x,
                    (row.y - 20.0).max(0.0),
                    layout.message_area_rect.width,
                    row.height + 40.0,
                );
                let label = if action == "accept" { ("Accept", "接受") } else { ("Ignore", "忽略") };
                if let Some(btn) = find_ocr_target(&nf_snap, row_band, label.0, 1)
                    .or_else(|| find_ocr_target(&nf_snap, row_band, label.1, 1))
                {
                    click_local(&win, btn.center().0, btn.center().1)?;
                    sleep_ms(240);
                    if action == "accept" {
                        if let Some(r) = remark {
                            type_text(&win, r)?;
                            sleep_ms(120);
                        }
                        press_key(&win, KEY_RETURN, 0)?;
                    }
                    applied = true;
                }
            }
        }
        click_local(&win, rail_x, 96.0)?;

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "name": name,
            "action": action,
            "applied": applied,
        })))
    }

    pub fn manage_contact(
        &self,
        chat_name: &str,
        action: &str,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let valid = ["star", "unstar", "block", "unblock", "delete"];
        if !valid.contains(&action) {
            return Err(WeChatError::new(
                "invalid_argument",
                format!("Invalid contact action '{}'. Expected one of: {:?}", action, valid),
            ));
        }
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "chat_name": opened,
                "action": action,
                "next_step": "Re-call with confirm=true to apply.",
            })));
        }
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let dots_x = layout.chat_header_rect.right() - 24.0;
        let dots_y = layout.chat_header_rect.y + layout.chat_header_rect.height / 2.0;
        click_local(&win, dots_x, dots_y)?;
        sleep_ms(280);
        let drawer_snap = WindowSnapshot::capture(win.clone(), false)?;
        let drawer_rect = Rect::new(
            drawer_snap.logical_width() * 0.65,
            0.0,
            drawer_snap.logical_width() * 0.35,
            drawer_snap.logical_height(),
        );
        let labels = match action {
            "star" | "unstar" => ("Star", "星标"),
            "block" | "unblock" => ("Block", "黑名单"),
            "delete" => ("Delete", "删除"),
            _ => ("", ""),
        };
        let mut applied = false;
        if let Some(btn) = find_ocr_target(&drawer_snap, drawer_rect, labels.0, 1)
            .or_else(|| find_ocr_target(&drawer_snap, drawer_rect, labels.1, 1))
        {
            click_local(&win, btn.center().0, btn.center().1)?;
            sleep_ms(200);
            if action == "delete" || action == "block" {
                press_key(&win, KEY_RETURN, 0)?;
            }
            applied = true;
        }
        let _ = press_key(&win, KEY_ESCAPE, 0);

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "chat_name": opened,
            "action": action,
            "applied": applied,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 10. Moments
    // ─────────────────────────────────────────────────────────────────────────

    pub fn read_moments(
        &self,
        chat_name: Option<&str>,
        scope: &str,
        limit: usize,
        offset: usize,
        include_interactions: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let rail_x = layout.rail_rect.x + layout.rail_rect.width / 2.0;
        click_local(&win, rail_x, 240.0)?;
        sleep_ms(450);

        let all_wins = ffi::list_wechat_windows(Some(win.pid));
        let moments_win = all_wins
            .into_iter()
            .find(|w| {
                let t = w.title.trim();
                t.eq_ignore_ascii_case("Moments") || t == "朋友圈"
            })
            .unwrap_or_else(|| win.clone());

        let mut moments: Vec<MomentItem> = Vec::new();
        if let Ok(m_snap) = WindowSnapshot::capture(moments_win, false) {
            let full = Rect::new(0.0, 60.0, m_snap.logical_width(), (m_snap.logical_height() - 60.0).max(100.0));
            let boxes = m_snap.ocr_rect(full);
            for (idx, chunk) in boxes.chunks(3).skip(offset).take(limit.max(1)).enumerate() {
                let author = chunk.first().map(|b| b.text.trim().to_string()).unwrap_or_else(|| format!("Post {}", idx + 1));
                let text = chunk.iter().skip(1).map(|b| b.text.trim()).collect::<Vec<_>>().join(" ");
                moments.push(MomentItem {
                    author,
                    text,
                    time: None,
                    media_count: 0,
                    likes: Vec::new(),
                    comments: Vec::new(),
                });
            }
        }

        Ok(ToolResponse::ok_value(json!({
            "scope": scope,
            "chat_name": chat_name,
            "limit": limit,
            "offset": offset,
            "include_interactions": include_interactions,
            "count": moments.len(),
            "moments": moments,
        })))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn interact_moment(
        &self,
        action: &str,
        chat_name: Option<&str>,
        scope: &str,
        query: Option<&str>,
        author: Option<&str>,
        comment_text: Option<&str>,
        reply_to_author: Option<&str>,
        reply_to_query: Option<&str>,
        comment_index: Option<usize>,
        confirm: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let valid = ["like", "unlike", "comment", "reply_comment"];
        if !valid.contains(&action) {
            return Err(WeChatError::new(
                "invalid_argument",
                format!("Invalid moment action '{}'. Expected one of: {:?}", action, valid),
            ));
        }
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        if !confirm {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "action": action,
                "scope": scope,
                "chat_name": chat_name,
                "query": query,
                "author": author,
                "comment_text": comment_text,
                "reply_to_author": reply_to_author,
                "reply_to_query": reply_to_query,
                "comment_index": comment_index,
                "next_step": "Re-call with confirm=true to execute.",
            })));
        }

        let all_wins = ffi::list_wechat_windows(Some(win.pid));
        let moments_win = all_wins
            .into_iter()
            .find(|w| {
                let t = w.title.trim();
                t.eq_ignore_ascii_case("Moments") || t == "朋友圈"
            })
            .unwrap_or(win);

        let mut applied = false;
        if let Ok(m_snap) = WindowSnapshot::capture(moments_win.clone(), false) {
            let full = Rect::new(0.0, 0.0, m_snap.logical_width(), m_snap.logical_height());
            let needle = query.or(author).unwrap_or("");
            if !needle.is_empty() {
                if let Some(target) = find_ocr_target(&m_snap, full, needle, 1) {
                    click_local(&moments_win, m_snap.logical_width() - 36.0, target.bottom() + 18.0)?;
                    sleep_ms(220);
                    if let Ok(pop_snap) = WindowSnapshot::capture(moments_win.clone(), false) {
                        let lbl = if action == "like" || action == "unlike" {
                            ("Like", "赞")
                        } else {
                            ("Comment", "评论")
                        };
                        if let Some(btn) = find_ocr_target(&pop_snap, full, lbl.0, 1)
                            .or_else(|| find_ocr_target(&pop_snap, full, lbl.1, 1))
                        {
                            click_local(&moments_win, btn.center().0, btn.center().1)?;
                            sleep_ms(180);
                            if let Some(ct) = comment_text {
                                if action == "comment" || action == "reply_comment" {
                                    paste_text(&moments_win, ct)?;
                                    sleep_ms(100);
                                    press_key(&moments_win, KEY_RETURN, 0)?;
                                }
                            }
                            applied = true;
                        }
                    }
                }
            }
        }

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "action": action,
            "applied": applied,
        })))
    }

    pub fn publish_moment(
        &self,
        content: Option<&str>,
        media_paths: &[String],
        publish: bool,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if content.map(|s| s.trim().is_empty()).unwrap_or(true) && media_paths.is_empty() {
            return Err(WeChatError::new(
                "invalid_argument",
                "Provide content text and/or media_paths to publish a Moment.",
            ));
        }
        for p in media_paths {
            if !Path::new(p).exists() {
                return Err(WeChatError::new(
                    "file_not_found",
                    format!("Moment media file does not exist: {}", p),
                ));
            }
        }
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        if !publish {
            return Ok(ToolResponse::ok_value(json!({
                "dry_run": true,
                "content": content,
                "media_count": media_paths.len(),
                "next_step": "Re-call with publish=true to post this Moment.",
            })));
        }

        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);
        let rail_x = layout.rail_rect.x + layout.rail_rect.width / 2.0;
        click_local(&win, rail_x, 240.0)?;
        sleep_ms(450);

        let all_wins = ffi::list_wechat_windows(Some(win.pid));
        let moments_win = all_wins
            .into_iter()
            .find(|w| {
                let t = w.title.trim();
                t.eq_ignore_ascii_case("Moments") || t == "朋友圈"
            })
            .ok_or_else(|| {
                WeChatError::new(
                    "moments_window_not_found",
                    "Moments window did not open after clicking the Moments rail icon.",
                )
            })?;

        // Click the camera / compose button in Moments toolbar (top-right, not macOS red traffic-light close button)
        let compose_x = (moments_win.bounds.width - 34.0).max(80.0);
        click_local(&moments_win, compose_x, 26.0)?;
        sleep_ms(320);
        if let Some(txt) = content {
            paste_text(&moments_win, txt)?;
            sleep_ms(140);
        }
        if !media_paths.is_empty() {
            let _ = paste_files(&moments_win, media_paths);
            sleep_ms(220);
        }

        let mut published = false;
        if let Ok(post_snap) = WindowSnapshot::capture(moments_win.clone(), false) {
            let full = Rect::new(0.0, 0.0, post_snap.logical_width(), post_snap.logical_height());
            if let Some(btn) = find_ocr_target(&post_snap, full, "Post", 1)
                .or_else(|| find_ocr_target(&post_snap, full, "发表", 1))
            {
                click_local(&moments_win, btn.center().0, btn.center().1)?;
                sleep_ms(260);
                published = true;
            }
        }

        Ok(ToolResponse::ok_value(json!({
            "dry_run": false,
            "published": published,
            "content": content,
            "media_count": media_paths.len(),
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 11. Favorites (NEW)
    // ─────────────────────────────────────────────────────────────────────────

    pub fn favorite_message(
        &self,
        chat_name: &str,
        query: &str,
        occurrence: usize,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let rect = find_ocr_target(&snap, layout.message_area_rect, query, occurrence)
            .ok_or_else(|| {
                WeChatError::new(
                    "message_not_found",
                    format!("No message matching '{}' found on screen.", query),
                )
            })?;

        let (bx, by) = rect.center();
        right_click_local(&win, bx, by)?;
        sleep_ms(220);

        let menu_snap = WindowSnapshot::capture_with_popups(win.clone(), false)?;
        let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
        let item = find_ocr_target(&menu_snap, full, "Favorite", 1)
            .or_else(|| find_ocr_target(&menu_snap, full, "收藏", 1))
            .ok_or_else(|| {
                let _ = press_key(&win, KEY_ESCAPE, 0);
                WeChatError::new("menu_item_not_found", "Favorite menu item not found.")
            })?;
        let (ix, iy) = item.center();
        click_local(&win, ix, iy)?;

        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "query": query,
            "favorited": true,
        })))
    }

    pub fn list_favorites(
        &self,
        query: Option<&str>,
        limit: usize,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let rail_x = layout.rail_rect.x + layout.rail_rect.width / 2.0;
        click_local(&win, rail_x, 192.0)?;
        sleep_ms(300);

        let fav_snap = WindowSnapshot::capture(win.clone(), false)?;
        let boxes = fav_snap.ocr_rect(layout.message_area_rect);
        click_local(&win, rail_x, 96.0)?;

        let q_lower = query.map(|s| s.to_lowercase());
        let items: Vec<FavoriteItem> = boxes
            .into_iter()
            .filter(|b| b.text.trim().len() > 1)
            .filter(|b| {
                if let Some(ref ql) = q_lower {
                    b.text.to_lowercase().contains(ql)
                } else {
                    true
                }
            })
            .take(limit.max(1))
            .map(|b| FavoriteItem {
                title: b.text.trim().to_string(),
                source: None,
                time: None,
                item_type: Some("favorite".to_string()),
            })
            .collect();

        Ok(ToolResponse::ok_value(json!({
            "query": query,
            "limit": limit,
            "count": items.len(),
            "favorites": items,
        })))
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 12. Stickers & Voice Audio (NEW)
    // ─────────────────────────────────────────────────────────────────────────

    pub fn send_sticker(
        &self,
        chat_name: &str,
        file_path: Option<&str>,
        emoji_code: Option<&str>,
        favorite_index: Option<usize>,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        if file_path.is_none() && emoji_code.is_none() && favorite_index.is_none() {
            return Err(WeChatError::new(
                "invalid_argument",
                "Provide one of file_path (GIF/PNG/WEBP sticker), emoji_code (e.g. '[Smile]'), or favorite_index.",
            ));
        }

        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        if let Some(path) = file_path {
            if !Path::new(path).exists() {
                return Err(WeChatError::new(
                    "file_not_found",
                    format!("Sticker file does not exist: {}", path),
                ));
            }
            let (cx, cy) = layout.composer_rect.center();
            click_local(&win, cx, cy)?;
            sleep_ms(80);
            paste_files(&win, &[path.to_string()])?;
            sleep_ms(180);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(160);
            return Ok(ToolResponse::ok_value(json!({
                "chat_name": opened,
                "mode": "file",
                "file_path": path,
                "sent": true,
            })));
        }

        if let Some(code) = emoji_code {
            let (cx, cy) = layout.composer_rect.center();
            click_local(&win, cx, cy)?;
            sleep_ms(80);
            type_text(&win, code)?;
            sleep_ms(80);
            press_key(&win, KEY_RETURN, 0)?;
            sleep_ms(140);
            return Ok(ToolResponse::ok_value(json!({
                "chat_name": opened,
                "mode": "emoji_code",
                "emoji_code": code,
                "sent": true,
            })));
        }

        let idx = favorite_index.unwrap_or(1).max(1);
        let sticker_icon_x = layout.composer_toolbar_rect.x + 24.0;
        let sticker_icon_y = layout.composer_toolbar_rect.y + layout.composer_toolbar_rect.height / 2.0;
        click_local(&win, sticker_icon_x, sticker_icon_y)?;
        sleep_ms(300);

        let tab_x = sticker_icon_x + 48.0;
        let tab_y = layout.composer_toolbar_rect.y - 22.0;
        click_local(&win, tab_x, tab_y)?;
        sleep_ms(220);

        let col = ((idx - 1) % 5) as f64;
        let row = ((idx - 1) / 5) as f64;
        let tile_x = sticker_icon_x + 24.0 + col * 68.0;
        let tile_y = (layout.composer_toolbar_rect.y - 220.0) + row * 68.0;
        click_local(&win, tile_x, tile_y)?;
        sleep_ms(180);

        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "mode": "favorite_sticker",
            "favorite_index": idx,
            "sent": true,
        })))
    }

    pub fn transcribe_voice(
        &self,
        chat_name: &str,
        query: Option<&str>,
        occurrence: usize,
        pid: Option<i32>,
    ) -> Result<ToolResponse> {
        let _guard = self.gui_lock.lock();
        let win = find_main_window(pid)?;
        let opened = open_chat_by_name(&win, chat_name)?;
        let snap = WindowSnapshot::capture(win.clone(), false)?;
        let layout = MainWindowLayout::detect(&snap);

        let target = if let Some(q) = query {
            find_ocr_target(&snap, layout.message_area_rect, q, occurrence)
        } else {
            let boxes = snap.ocr_rect(layout.message_area_rect);
            let voice_re = regex::Regex::new(r#"^\d{1,2}\s*["”″']$"#).unwrap();
            boxes
                .into_iter()
                .rev()
                .find(|b| voice_re.is_match(b.text.trim()))
                .map(|b| b.rect)
        };

        let rect = target.ok_or_else(|| {
            WeChatError::new(
                "voice_not_found",
                "Could not locate a voice message bubble on screen.",
            )
        })?;

        let (bx, by) = rect.center();
        right_click_local(&win, bx, by)?;
        sleep_ms(220);

        let menu_snap = WindowSnapshot::capture_with_popups(win.clone(), false)?;
        let full = Rect::new(0.0, 0.0, menu_snap.logical_width(), menu_snap.logical_height());
        let item = find_ocr_target(&menu_snap, full, "Audio to Text", 1)
            .or_else(|| find_ocr_target(&menu_snap, full, "Convert to Text", 1))
            .or_else(|| find_ocr_target(&menu_snap, full, "转文字", 1))
            .ok_or_else(|| {
                let _ = press_key(&win, KEY_ESCAPE, 0);
                WeChatError::new(
                    "menu_item_not_found",
                    "Audio-to-Text context menu item not found on this bubble.",
                )
            })?;

        click_local(&win, item.center().0, item.center().1)?;
        sleep_ms(1400);

        let after_snap = WindowSnapshot::capture(win.clone(), false)?;
        let after_layout = MainWindowLayout::detect(&after_snap);
        let msgs = parse_chat_messages(&after_snap, &after_layout);

        Ok(ToolResponse::ok_value(json!({
            "chat_name": opened,
            "transcribed": true,
            "messages": msgs,
        })))
    }
}

impl Default for WeChatEngine {
    fn default() -> Self {
        Self::new()
    }
}

fn extract_member_count(title: &str) -> Option<u32> {
    let trimmed = title.trim();
    let idx = trimmed.rfind('(')?;
    if trimmed.ends_with(')') {
        trimmed[idx + 1..trimmed.len() - 1].parse::<u32>().ok()
    } else {
        None
    }
}

/// Detect an image/sticker visual bubble inside the chat message viewport without relying on OCR.
/// Scans `area` (excluding the 56pt left/right avatar margins) for contiguous vertical bands (>= 48pt
/// tall) that differ from the chat canvas background color, and returns the `occurrence`-th
/// (1-indexed from bottom-most / most recent) bounding `Rect` in logical window coordinates.
fn detect_visual_media_bubble(
    snap: &WindowSnapshot,
    area: Rect,
    occurrence: usize,
) -> Option<Rect> {
    let (rgba, pw, ph) = snap.crop_rgba_logical(area);
    if pw < 160 || ph < 80 {
        return None;
    }
    let scale_x = pw as f64 / area.width.max(1.0);
    let scale_y = ph as f64 / area.height.max(1.0);

    // Sample canvas background color from a few interior pixels near top-center
    let bg_x = (pw / 2) as usize;
    let bg_y = 4.min(ph.saturating_sub(1)) as usize;
    let bg_idx = (bg_y * pw as usize + bg_x) * 4;
    if bg_idx + 2 >= rgba.len() {
        return None;
    }
    let bg_r = rgba[bg_idx] as i32;
    let bg_g = rgba[bg_idx + 1] as i32;
    let bg_b = rgba[bg_idx + 2] as i32;

    let margin_x = (56.0 * scale_x) as u32;
    let x_start = margin_x.min(pw / 4);
    let x_end = pw.saturating_sub(margin_x).max(x_start + 1);
    let min_band_h = (48.0 * scale_y) as u32;
    let min_band_w = (44.0 * scale_x) as u32;

    // For each row (stepping by 2px for speed), find the [min_x, max_x] of pixels differing from bg
    let mut bands: Vec<(u32, u32, u32, u32)> = Vec::new(); // (min_x, min_y, max_x, max_y)
    let mut cur: Option<(u32, u32, u32, u32)> = None;
    let mut gap_rows = 0u32;

    for y in (0..ph).step_by(2) {
        let mut row_min = u32::MAX;
        let mut row_max = 0u32;
        let mut non_bg_count = 0u32;
        for x in (x_start..x_end).step_by(2) {
            let idx = (y as usize * pw as usize + x as usize) * 4;
            let dr = (rgba[idx] as i32 - bg_r).abs();
            let dg = (rgba[idx + 1] as i32 - bg_g).abs();
            let db = (rgba[idx + 2] as i32 - bg_b).abs();
            if dr + dg + db > 28 {
                non_bg_count += 1;
                if x < row_min {
                    row_min = x;
                }
                if x > row_max {
                    row_max = x;
                }
            }
        }
        if non_bg_count >= 12 && row_max > row_min + min_band_w {
            gap_rows = 0;
            cur = match cur {
                Some((cx0, cy0, cx1, _)) => Some((cx0.min(row_min), cy0, cx1.max(row_max), y)),
                None => Some((row_min, y, row_max, y)),
            };
        } else if let Some(b) = cur {
            gap_rows += 2;
            if gap_rows > (10.0 * scale_y) as u32 {
                if b.3.saturating_sub(b.1) >= min_band_h {
                    bands.push(b);
                }
                cur = None;
                gap_rows = 0;
            }
        }
    }
    if let Some(b) = cur {
        if b.3.saturating_sub(b.1) >= min_band_h {
            bands.push(b);
        }
    }

    if bands.is_empty() {
        return None;
    }
    // 1-indexed from bottom-most (most recent) media bubble
    let rev_idx = occurrence.saturating_sub(1);
    let chosen = bands.iter().rev().nth(rev_idx).or_else(|| bands.last())?;
    let pad = 2.0;
    let lx = area.x + (chosen.0 as f64 / scale_x) - pad;
    let ly = area.y + (chosen.1 as f64 / scale_y) - pad;
    let lw = ((chosen.2 - chosen.0) as f64 / scale_x) + pad * 2.0;
    let lh = ((chosen.3 - chosen.1) as f64 / scale_y) + pad * 2.0;
    Some(Rect::new(lx.max(area.x), ly.max(area.y), lw.min(area.width), lh.min(area.height)))
}
