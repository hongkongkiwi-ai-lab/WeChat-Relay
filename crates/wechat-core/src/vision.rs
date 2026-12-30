use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::{Duration, SystemTime};

use regex::Regex;
use wechat_protocol::{ChatMessage, ChatSession, MessageSender, Rect, WeChatInstance};

use crate::error::{Result, WeChatError};
use crate::ffi::{self, NativeWindow, OcrTextBox};

const MAIN_WINDOW_TITLES: &[&str] = &["Weixin", "WeChat", "微信"];
const EXCLUDED_TITLES: &[&str] = &[
    "Moments",
    "朋友圈",
    "Add Contacts",
    "添加朋友",
    "Send Friend Request",
    "发送添加朋友申请",
    "Settings",
    "设置",
    "Select File",
    "选择文件",
    "Search",
    "Search chat history",
    "搜索聊天记录",
    "Chat History",
    "Group Chat History",
    "聊天记录",
    "Favorites",
    "收藏",
];

pub fn is_excluded_window_title(title: &str) -> bool {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return false;
    }
    EXCLUDED_TITLES
        .iter()
        .any(|t| trimmed.eq_ignore_ascii_case(t))
        || trimmed.contains("Chat History")
        || trimmed.contains("聊天记录")
        || trimmed.starts_with("Search ")
        || trimmed.starts_with("搜索")
}

/// Discover all running WeChat main windows (supports multi-instance by PID).
pub fn find_wechat_instances(filter_pid: Option<i32>) -> Vec<WeChatInstance> {
    let front_pid = ffi::get_frontmost_pid();
    let windows = ffi::list_wechat_windows(filter_pid);

    // Pick the best main window per PID
    let mut best_per_pid: HashMap<i32, NativeWindow> = HashMap::new();
    for mut w in windows {
        if w.layer != 0 {
            continue;
        }
        // Allow WeChat's logged-out QR login window (~280x380) as well as main windows
        if w.bounds.width < 240.0 || w.bounds.height < 320.0 {
            continue;
        }
        if w.title.is_empty()
            && let Some(ax_title) = ffi::ax_get_window_title(w.pid, w.window_id)
        {
            w.title = ax_title;
        }
        if is_excluded_window_title(&w.title) {
            continue;
        }
        let is_named_main = MAIN_WINDOW_TITLES
            .iter()
            .any(|t| w.title.trim().eq_ignore_ascii_case(t));
        let score = (w.bounds.width * w.bounds.height) as i64
            + if is_named_main { 10_000_000 } else { 0 }
            + if w.is_on_screen { 1_000_000 } else { 0 };

        let replace = match best_per_pid.get(&w.pid) {
            None => true,
            Some(prev) => {
                let prev_named = MAIN_WINDOW_TITLES
                    .iter()
                    .any(|t| prev.title.trim().eq_ignore_ascii_case(t));
                let prev_score = (prev.bounds.width * prev.bounds.height) as i64
                    + if prev_named { 10_000_000 } else { 0 }
                    + if prev.is_on_screen { 1_000_000 } else { 0 };
                score > prev_score
            }
        };
        if replace {
            best_per_pid.insert(w.pid, w);
        }
    }

    let mut out: Vec<WeChatInstance> = best_per_pid
        .into_values()
        .map(|w| {
            let title = if w.title.is_empty() {
                "WeChat".to_string()
            } else {
                w.title
            };
            WeChatInstance {
                pid: w.pid,
                window_id: w.window_id,
                title,
                bounds: w.bounds,
                is_frontmost: w.pid == front_pid,
                active_chat: None,
            }
        })
        .collect();

    out.sort_by(|a, b| {
        b.is_frontmost
            .cmp(&a.is_frontmost)
            .then_with(|| a.pid.cmp(&b.pid))
    });
    out
}

pub fn find_main_window(filter_pid: Option<i32>) -> Result<NativeWindow> {
    let instances = find_wechat_instances(filter_pid);
    let inst = instances.into_iter().next().ok_or_else(|| {
        if let Some(target_pid) = filter_pid {
            WeChatError::new(
                "instance_not_found",
                format!(
                    "No running WeChat main window found for PID {}.",
                    target_pid
                ),
            )
            .with_hint("Call list_wechat_instances to inspect currently running WeChat PIDs.")
        } else {
            WeChatError::new(
                "wechat_not_running",
                "WeChat main window was not found on this Mac.",
            )
            .with_hint("Make sure WeChat for macOS is open and signed in.")
        }
    })?;

    Ok(NativeWindow {
        window_id: inst.window_id,
        pid: inst.pid,
        layer: 0,
        bounds: inst.bounds,
        is_on_screen: true,
        title: inst.title,
        owner_name: "WeChat".to_string(),
    })
}

/// Discover all running WeChat instances and enrich each with its active chat title
/// (when Screen Recording permission is granted).
pub fn find_wechat_instances_enriched(filter_pid: Option<i32>) -> Vec<WeChatInstance> {
    let mut instances = find_wechat_instances(filter_pid);
    if !ffi::is_screen_recording_granted() {
        return instances;
    }
    for inst in &mut instances {
        let win = NativeWindow {
            window_id: inst.window_id,
            pid: inst.pid,
            layer: 0,
            bounds: inst.bounds,
            is_on_screen: true,
            title: inst.title.clone(),
            owner_name: "WeChat".to_string(),
        };
        if let Ok(snap) = WindowSnapshot::capture(win, false) {
            let layout = MainWindowLayout::detect(&snap);
            inst.active_chat = detect_active_chat_title(&snap, &layout);
        }
    }
    instances
}

/// Captured RGBA image of a WeChat window with logical-point coordinate mapping.
pub struct WindowSnapshot {
    pub window: NativeWindow,
    pub rgba: Vec<u8>,
    pub img_width: u32,
    pub img_height: u32,
    pub scale_x: f64,
    pub scale_y: f64,
}

impl WindowSnapshot {
    pub fn capture(window: NativeWindow, retina: bool) -> Result<Self> {
        if !ffi::is_screen_recording_granted() {
            return Err(WeChatError::new(
                "screen_recording_denied",
                "macOS Screen Recording permission is not granted.",
            )
            .with_hint(
                "Grant Screen & System Audio Recording permission in System Settings -> Privacy & Security.",
            ));
        }

        let (rgba, img_width, img_height) = ffi::capture_window_rgba(window.window_id, retina)
            .ok_or_else(|| {
                WeChatError::new(
                    "capture_failed",
                    format!("Failed to capture WeChat window {}", window.window_id),
                )
                .with_hint(
                    "Ensure WeChat is not minimized to the Dock and Screen Recording is enabled.",
                )
            })?;

        let scale_x = if window.bounds.width > 0.0 {
            (img_width as f64) / window.bounds.width
        } else {
            1.0
        };
        let scale_y = if window.bounds.height > 0.0 {
            (img_height as f64) / window.bounds.height
        } else {
            1.0
        };

        Ok(Self {
            window,
            rgba,
            img_width,
            img_height,
            scale_x,
            scale_y,
        })
    }

    /// Capture the screen region matching `window.bounds`, including floating popup/context menus
    /// (`NSMenu` / `QMenu` windows at layer > 0) that are excluded from single-window capture.
    pub fn capture_with_popups(window: NativeWindow, retina: bool) -> Result<Self> {
        if !ffi::is_screen_recording_granted() {
            return Err(WeChatError::new(
                "screen_recording_denied",
                "macOS Screen Recording permission is not granted.",
            )
            .with_hint(
                "Grant Screen & System Audio Recording permission in System Settings -> Privacy & Security.",
            ));
        }

        let b = window.bounds;
        let (rgba, img_width, img_height) =
            ffi::capture_region_rgba(b.x, b.y, b.width, b.height, retina)
                .or_else(|| ffi::capture_window_rgba(window.window_id, retina))
                .ok_or_else(|| {
                    WeChatError::new(
                        "capture_failed",
                        format!(
                            "Failed to capture WeChat window {} with popups",
                            window.window_id
                        ),
                    )
                    .with_hint(
                        "Ensure WeChat is visible on screen and Screen Recording is enabled.",
                    )
                })?;

        let scale_x = if b.width > 0.0 {
            (img_width as f64) / b.width
        } else {
            1.0
        };
        let scale_y = if b.height > 0.0 {
            (img_height as f64) / b.height
        } else {
            1.0
        };

        Ok(Self {
            window,
            rgba,
            img_width,
            img_height,
            scale_x,
            scale_y,
        })
    }

    pub fn logical_width(&self) -> f64 {
        self.window.bounds.width
    }

    pub fn logical_height(&self) -> f64 {
        self.window.bounds.height
    }

    pub fn to_screen_point(&self, local_x: f64, local_y: f64) -> (f64, f64) {
        (
            self.window.bounds.x + local_x,
            self.window.bounds.y + local_y,
        )
    }

    pub fn pixel_at_logical(&self, lx: f64, ly: f64) -> [u8; 4] {
        if self.img_width == 0 || self.img_height == 0 {
            return [0, 0, 0, 255];
        }
        let px = ((lx * self.scale_x).round() as i64).clamp(0, (self.img_width as i64) - 1) as u32;
        let py = ((ly * self.scale_y).round() as i64).clamp(0, (self.img_height as i64) - 1) as u32;
        let idx = ((py as usize) * (self.img_width as usize) + (px as usize)) * 4;
        if idx + 4 <= self.rgba.len() {
            [
                self.rgba[idx],
                self.rgba[idx + 1],
                self.rgba[idx + 2],
                self.rgba[idx + 3],
            ]
        } else {
            [0, 0, 0, 255]
        }
    }

    pub fn is_dark_mode(&self) -> bool {
        // Sample background in the upper-right chat pane
        let sample_x = (self.logical_width() * 0.75).min(self.logical_width() - 20.0);
        let sample_y = 28.0_f64.min(self.logical_height() - 10.0);
        let [r, g, b, _] = self.pixel_at_logical(sample_x, sample_y);
        let luma = 0.299 * (r as f64) + 0.587 * (g as f64) + 0.114 * (b as f64);
        luma < 110.0
    }

    pub fn crop_rgba_logical(&self, rect: Rect) -> (Vec<u8>, u32, u32) {
        if self.img_width == 0 || self.img_height == 0 {
            return (Vec::new(), 0, 0);
        }
        let Some(expected_len) = (self.img_width as usize)
            .checked_mul(self.img_height as usize)
            .and_then(|px| px.checked_mul(4))
        else {
            return (Vec::new(), 0, 0);
        };
        if self.rgba.len() < expected_len {
            return (Vec::new(), 0, 0);
        }
        let x0 = ((rect.x * self.scale_x).floor() as i64).clamp(0, self.img_width as i64) as u32;
        let y0 = ((rect.y * self.scale_y).floor() as i64).clamp(0, self.img_height as i64) as u32;
        let x1 = ((rect.right() * self.scale_x).ceil() as i64)
            .clamp(x0 as i64, self.img_width as i64) as u32;
        let y1 = ((rect.bottom() * self.scale_y).ceil() as i64)
            .clamp(y0 as i64, self.img_height as i64) as u32;

        let cw = x1.saturating_sub(x0);
        let ch = y1.saturating_sub(y0);
        if cw == 0 || ch == 0 {
            return (Vec::new(), 0, 0);
        }

        let mut out = vec![0u8; (cw as usize) * (ch as usize) * 4];
        let src_stride = (self.img_width as usize) * 4;
        let dst_stride = (cw as usize) * 4;
        for row in 0..ch {
            let src_off = ((y0 + row) as usize) * src_stride + (x0 as usize) * 4;
            let dst_off = (row as usize) * dst_stride;
            out[dst_off..dst_off + dst_stride]
                .copy_from_slice(&self.rgba[src_off..src_off + dst_stride]);
        }
        (out, cw, ch)
    }

    /// Run Apple Vision OCR on a logical sub-rectangle and return boxes in window-local logical coords.
    pub fn ocr_rect(&self, rect: Rect) -> Vec<OcrTextBox> {
        if self.scale_x <= 0.0 || self.scale_y <= 0.0 {
            return Vec::new();
        }
        let clamped = rect.clamp(self.logical_width(), self.logical_height());
        let x0 = ((clamped.x * self.scale_x).floor() as i64).clamp(0, self.img_width as i64) as u32;
        let y0 =
            ((clamped.y * self.scale_y).floor() as i64).clamp(0, self.img_height as i64) as u32;
        let (crop, cw, ch) = self.crop_rgba_logical(clamped);
        if cw == 0 || ch == 0 {
            return Vec::new();
        }
        let origin_x = (x0 as f64) / self.scale_x;
        let origin_y = (y0 as f64) / self.scale_y;
        let mut boxes = ffi::ocr_rgba(&crop, cw, ch);
        for b in &mut boxes {
            b.rect.x = origin_x + b.rect.x / self.scale_x;
            b.rect.y = origin_y + b.rect.y / self.scale_y;
            b.rect.width /= self.scale_x;
            b.rect.height /= self.scale_y;
        }
        boxes
    }

    pub fn ocr_full(&self) -> Vec<OcrTextBox> {
        self.ocr_rect(Rect::new(
            0.0,
            0.0,
            self.logical_width(),
            self.logical_height(),
        ))
    }
}

/// Logical layout regions of the macOS WeChat 4.x main window.
#[derive(Debug, Clone)]
pub struct MainWindowLayout {
    pub rail_rect: Rect,
    pub sidebar_rect: Rect,
    pub search_box_rect: Rect,
    pub chat_list_rect: Rect,
    pub chat_header_rect: Rect,
    pub message_area_rect: Rect,
    pub composer_toolbar_rect: Rect,
    pub composer_rect: Rect,
    pub sidebar_right_x: f64,
}

impl MainWindowLayout {
    /// Detect layout regions adaptively from the window snapshot.
    pub fn detect(snap: &WindowSnapshot) -> Self {
        let w = snap.logical_width();
        let h = snap.logical_height();

        let rail_w = 60.0_f64.min(w * 0.12);
        let sidebar_right_x = detect_sidebar_divider(snap, rail_w, w)
            .unwrap_or_else(|| (rail_w + 260.0).min(w * 0.42));

        let header_h = 56.0_f64.min(h * 0.12);
        let composer_h = (h * 0.22).clamp(115.0, 210.0);
        let toolbar_h = 34.0;

        let rail_rect = Rect::new(0.0, 0.0, rail_w, h);
        let sidebar_rect = Rect::new(rail_w, 0.0, (sidebar_right_x - rail_w).max(120.0), h);
        let search_box_rect = Rect::new(
            rail_w + 10.0,
            14.0,
            (sidebar_rect.width - 52.0).max(80.0),
            28.0,
        );
        let chat_list_rect = Rect::new(
            rail_w,
            header_h,
            sidebar_rect.width,
            (h - header_h).max(100.0),
        );
        let chat_x = sidebar_right_x;
        let chat_w = (w - chat_x).max(200.0);
        let chat_header_rect = Rect::new(chat_x, 0.0, chat_w, header_h);
        let message_area_rect = Rect::new(
            chat_x,
            header_h,
            chat_w,
            (h - header_h - composer_h).max(120.0),
        );
        let composer_toolbar_rect = Rect::new(chat_x, h - composer_h, chat_w, toolbar_h);
        let composer_rect = Rect::new(
            chat_x,
            h - composer_h + toolbar_h,
            chat_w,
            (composer_h - toolbar_h).max(70.0),
        );

        Self {
            rail_rect,
            sidebar_rect,
            search_box_rect,
            chat_list_rect,
            chat_header_rect,
            message_area_rect,
            composer_toolbar_rect,
            composer_rect,
            sidebar_right_x,
        }
    }
}

/// Detect the vertical divider between the sidebar and chat pane by scanning for a full-height border line.
fn detect_sidebar_divider(snap: &WindowSnapshot, rail_w: f64, w: f64) -> Option<f64> {
    let min_x = (rail_w + 150.0).min(w * 0.30).max(rail_w + 80.0) as i32;
    let max_x = ((w * 0.50).min(rail_w + 420.0)) as i32;
    if max_x <= min_x {
        return None;
    }

    let h = snap.logical_height();
    let sample_ys = [
        18.0_f64.min(h * 0.05),
        42.0_f64.min(h * 0.08),
        h * 0.18,
        h * 0.30,
        h * 0.45,
        h * 0.60,
        h * 0.75,
        h * 0.88,
    ];

    let mut best_x: Option<f64> = None;
    let mut best_score = 0.0;

    for x in min_x..max_x {
        let mut edge_hits = 0;
        let mut total_diff = 0.0;
        let mut prev_mid: Option<[u8; 4]> = None;
        let mut mid_consistency = 0;

        for &y in &sample_ys {
            let p_left = snap.pixel_at_logical((x - 3) as f64, y);
            let p_mid = snap.pixel_at_logical(x as f64, y);
            let p_right = snap.pixel_at_logical((x + 3) as f64, y);
            let diff_l = color_dist(p_left, p_mid);
            let diff_r = color_dist(p_mid, p_right);
            let diff_lr = color_dist(p_left, p_right);
            if (diff_l > 5.0 && diff_r > 5.0) || diff_lr > 10.0 {
                edge_hits += 1;
                total_diff += diff_l + diff_r + diff_lr;
            }
            if let Some(pm) = prev_mid
                && color_dist(pm, p_mid) < 12.0
            {
                mid_consistency += 1;
            }
            prev_mid = Some(p_mid);
        }
        if edge_hits >= 6 && mid_consistency >= 4 {
            let score = (edge_hits as f64) * 50.0 + (mid_consistency as f64) * 30.0 + total_diff;
            if score > best_score {
                best_score = score;
                best_x = Some(x as f64);
            }
        }
    }

    best_x
}

fn color_dist(a: [u8; 4], b: [u8; 4]) -> f64 {
    let dr = (a[0] as f64) - (b[0] as f64);
    let dg = (a[1] as f64) - (b[1] as f64);
    let db = (a[2] as f64) - (b[2] as f64);
    (dr * dr + dg * dg + db * db).sqrt()
}

fn is_red_badge_pixel(p: [u8; 4]) -> bool {
    p[0] > 205 && p[1] < 95 && p[2] < 95
}

fn is_green_self_bubble(p: [u8; 4], dark_mode: bool) -> bool {
    if dark_mode {
        // Dark mode WeChat self bubble: ~#2B8A4E / #3EB575 / #269B56
        p[1] > 100 && (p[1] as i32) - (p[0] as i32) > 28 && (p[1] as i32) - (p[2] as i32) > 12
    } else {
        // Light mode WeChat self bubble: ~#95EC69 / #89D961
        p[1] > 185 && (p[1] as i32) - (p[0] as i32) > 25 && (p[1] as i32) - (p[2] as i32) > 45
    }
}

fn time_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"^(\d{1,2}:\d{2}|Yesterday|昨天|前天|星期[一二三四五六日天]|周[一二三四五六日天]|Mon|Tue|Wed|Thu|Fri|Sat|Sun|\d{1,2}/\d{1,2}|\d{2,4}/\d{1,2}/\d{1,2}|\d{1,2}月\d{1,2}日)",
        )
        .expect("valid time regex")
    })
}

fn voice_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"^(\d{1,2})\s*["”″']$"#).expect("valid voice regex"))
}

fn looks_like_time_str(s: &str) -> bool {
    let t = s.trim();
    if t.is_empty() || t.len() > 24 {
        return false;
    }
    time_regex().is_match(t)
}

/// Detect the currently active chat title from the chat header bar.
pub fn detect_active_chat_title(
    snap: &WindowSnapshot,
    layout: &MainWindowLayout,
) -> Option<String> {
    let header_rect = Rect::new(
        layout.chat_header_rect.x + 8.0,
        layout.chat_header_rect.y,
        (layout.chat_header_rect.width - 16.0).max(40.0),
        layout.chat_header_rect.height,
    );
    let mut boxes = snap.ocr_rect(header_rect);
    if boxes.is_empty() {
        return None;
    }
    // Sort left-to-right, pick the main title on the left half of the header
    boxes.sort_by(|a, b| a.rect.x.total_cmp(&b.rect.x));
    let header_mid = layout.chat_header_rect.x + layout.chat_header_rect.width * 0.72;
    let parts: Vec<String> = boxes
        .into_iter()
        .filter(|b| {
            let t = b.text.trim();
            b.rect.x < header_mid
                && t != "..."
                && t != "···"
                && !t.eq_ignore_ascii_case("search")
                && !t.eq_ignore_ascii_case("q search")
                && t != "搜索"
                && t != "+"
        })
        .map(|b| b.text.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" "))
    }
}

/// Parse visible recent chats from the WeChat sidebar using Vision OCR + pixel badge detection.
pub fn parse_sidebar_chats(snap: &WindowSnapshot, layout: &MainWindowLayout) -> Vec<ChatSession> {
    let mut boxes = snap.ocr_rect(layout.chat_list_rect);
    if boxes.is_empty() {
        return Vec::new();
    }

    // Sort top-to-bottom
    boxes.sort_by(|a, b| a.rect.y.total_cmp(&b.rect.y));

    // WeChat sidebar rows are ~64pt tall. Cluster boxes into rows.
    let row_height = 64.0;
    let text_min_x = layout.chat_list_rect.x + 58.0; // skip avatar + badge area
    let time_min_x = layout.chat_list_rect.right() - 78.0;

    let mut rows: Vec<(f64, Vec<OcrTextBox>)> = Vec::new();
    for b in boxes {
        let cy = b.rect.y + b.rect.height / 2.0;
        if let Some(last) = rows.last_mut()
            && (cy - last.0).abs() < 36.0
        {
            let n = last.1.len() as f64;
            last.0 = (last.0 * n + cy) / (n + 1.0);
            last.1.push(b);
            continue;
        }
        rows.push((cy, vec![b]));
    }

    // Detect active chat title once so `is_active` is accurate even if the list fills the sidebar
    let active_title_norm = detect_active_chat_title(snap, layout).map(|t| t.trim().to_lowercase());

    let mut sessions = Vec::new();
    for (row_cy, mut row_boxes) in rows {
        row_boxes.sort_by(|a, b| {
            a.rect
                .y
                .total_cmp(&b.rect.y)
                .then_with(|| a.rect.x.total_cmp(&b.rect.x))
        });

        let mut unread_count: Option<u32> = None;
        let mut name_parts: Vec<(f64, String)> = Vec::new();
        let mut preview_parts: Vec<String> = Vec::new();
        let mut time_str: Option<String> = None;

        // Top line vs bottom line inside the row
        let min_y = row_boxes
            .iter()
            .filter(|b| b.rect.x >= text_min_x)
            .map(|b| b.rect.y)
            .fold(f64::INFINITY, f64::min);

        for b in &row_boxes {
            let txt = b.text.trim();
            if txt.is_empty() {
                continue;
            }
            if b.rect.x < text_min_x {
                // Badge number sitting on avatar top-right
                if let Ok(n) = txt.trim_end_matches('+').parse::<u32>() {
                    unread_count = Some(n);
                }
                continue;
            }
            let is_top_line = (b.rect.y - min_y) < 16.0;
            if is_top_line && b.rect.x >= time_min_x && looks_like_time_str(txt) {
                time_str = Some(txt.to_string());
            } else if is_top_line {
                name_parts.push((b.rect.x, txt.to_string()));
            } else {
                preview_parts.push(txt.to_string());
            }
        }

        if name_parts.is_empty() {
            continue;
        }
        name_parts.sort_by(|a, b| a.0.total_cmp(&b.0));
        let name = name_parts
            .into_iter()
            .map(|(_, s)| s)
            .collect::<Vec<_>>()
            .join(" ");
        let preview = if preview_parts.is_empty() {
            None
        } else {
            Some(preview_parts.join(" "))
        };

        // Scan avatar top-right corner for red unread badge pixels
        let mut red_pixels = 0;
        let av_x0 = (layout.chat_list_rect.x + 36.0) as i32;
        let av_x1 = (layout.chat_list_rect.x + 62.0) as i32;
        let av_y0 = ((row_cy - row_height * 0.45).max(layout.chat_list_rect.y)) as i32;
        let av_y1 = ((row_cy - 2.0).max(layout.chat_list_rect.y)) as i32;
        for y in (av_y0..av_y1).step_by(2) {
            for x in (av_x0..av_x1).step_by(2) {
                if is_red_badge_pixel(snap.pixel_at_logical(x as f64, y as f64)) {
                    red_pixels += 1;
                }
            }
        }

        let unread = red_pixels >= 4 || unread_count.is_some();
        let preview_ref = preview.as_deref().unwrap_or("");
        let mentioned_me = preview_ref.contains("[You were mentioned]")
            || preview_ref.contains("[有人@我]")
            || preview_ref.contains("[@All]");
        let has_draft = preview_ref.contains("[Draft]") || preview_ref.contains("[草稿]");

        let is_active = active_title_norm
            .as_deref()
            .map(|at| crate::input::titles_match(at, &name))
            .unwrap_or(false);

        // Crop and cache the real contact/group avatar from the sidebar row
        let avatar_rect = Rect::new(
            layout.chat_list_rect.x + 12.0,
            (row_cy - 20.0).max(layout.chat_list_rect.y),
            40.0,
            40.0,
        );
        save_cropped_avatar(snap, avatar_rect, &name, unread);

        sessions.push(ChatSession {
            name,
            unread,
            unread_count: if unread {
                Some(unread_count.unwrap_or(1))
            } else {
                None
            },
            muted: false,
            pinned: false,
            mentioned_me,
            has_draft,
            time: time_str,
            preview,
            is_active,
        });
    }

    sessions
}

/// Parse visible messages in the active chat pane using Vision OCR + bubble geometry/color.
pub fn parse_chat_messages(snap: &WindowSnapshot, layout: &MainWindowLayout) -> Vec<ChatMessage> {
    let mut boxes = snap.ocr_rect(layout.message_area_rect);
    if boxes.is_empty() {
        return Vec::new();
    }

    let dark_mode = snap.is_dark_mode();
    let pane_x = layout.message_area_rect.x;
    let pane_w = layout.message_area_rect.width;
    let pane_mid_x = pane_x + pane_w / 2.0;

    // Sort top-to-bottom, then left-to-right
    boxes.sort_by(|a, b| {
        a.rect
            .y
            .total_cmp(&b.rect.y)
            .then_with(|| a.rect.x.total_cmp(&b.rect.x))
    });

    let voice_re = voice_regex();
    let mut messages: Vec<ChatMessage> = Vec::new();
    let mut current_time: Option<String> = None;
    let mut prev_bottom_y: Option<f64> = None;

    // Group vertically close lines from the same side into a single bubble
    for b in boxes {
        let txt = b.text.trim().to_string();
        if txt.is_empty() {
            continue;
        }

        let (cx, cy) = b.rect.center();
        let centered = (cx - pane_mid_x).abs() < pane_w * 0.14 && b.rect.width < pane_w * 0.45;

        if centered
            && (looks_like_time_str(&txt)
                || txt.contains("recalled")
                || txt.contains("撤回")
                || txt.contains("invited")
                || txt.contains("邀请"))
        {
            if looks_like_time_str(&txt) {
                current_time = Some(txt.clone());
            }
            messages.push(ChatMessage {
                sender: MessageSender::System,
                text: txt,
                time: current_time.clone(),
                sender_name: None,
                msg_type: Some("system".to_string()),
                is_voice: None,
                voice_transcribed: None,
                voice_duration_sec: None,
                quoted_text: None,
                forwarded_messages: None,
            });
            prev_bottom_y = Some(b.rect.bottom());
            continue;
        }

        // Sample bubble background color around the OCR box
        let probe_left = snap.pixel_at_logical((b.rect.x - 4.0).max(pane_x), cy);
        let probe_right =
            snap.pixel_at_logical((b.rect.right() + 4.0).min(pane_x + pane_w - 1.0), cy);
        let is_green = is_green_self_bubble(probe_left, dark_mode)
            || is_green_self_bubble(probe_right, dark_mode);

        let right_aligned =
            b.rect.right() > pane_x + pane_w * 0.72 && b.rect.x > pane_x + pane_w * 0.28;
        let sender = if is_green || right_aligned {
            MessageSender::SelfUser
        } else {
            MessageSender::Other
        };

        let mut is_voice = None;
        let mut voice_duration = None;
        if let Some(caps) = voice_re.captures(&txt)
            && let Ok(sec) = caps[1].parse::<u32>()
        {
            is_voice = Some(true);
            voice_duration = Some(sec);
        }

        let vertical_gap = prev_bottom_y
            .map(|py| b.rect.y - py)
            .unwrap_or(f64::INFINITY);

        // Merge consecutive lines belonging to the same bubble only when vertically contiguous.
        // Scale threshold by OCR line height so zoomed macOS WeChat windows still merge multi-line bubbles.
        let line_h = b.rect.height.max(12.0);
        let max_merge_gap = (line_h * 1.35).clamp(16.0, 36.0);
        let merge = vertical_gap < max_merge_gap
            && if let Some(prev) = messages.last() {
                prev.sender == sender
                    && prev.sender != MessageSender::System
                    && prev.is_voice.is_none()
                    && is_voice.is_none()
                    && prev.time == current_time
            } else {
                false
            };

        if merge
            && txt.len() < 120
            && messages.last().map(|m| m.text.len()).unwrap_or(0) < 400
            && let Some(prev) = messages.last_mut()
        {
            prev.text.push('\n');
            prev.text.push_str(&txt);
            prev_bottom_y = Some(b.rect.bottom());
            continue;
        }

        let msg_type = classify_message_type(&txt, is_voice).to_string();
        messages.push(ChatMessage {
            sender,
            text: txt,
            time: current_time.clone(),
            sender_name: None,
            msg_type: Some(msg_type),
            is_voice,
            voice_transcribed: if is_voice == Some(true) {
                Some(false)
            } else {
                None
            },
            voice_duration_sec: voice_duration,
            quoted_text: None,
            forwarded_messages: None,
        });
        prev_bottom_y = Some(b.rect.bottom());
    }

    messages
}

/// Classify rich WeChat message types (video, location, contact_card, mini_program, red_packet,
/// transfer, file, link, image, sticker, voice, text) from OCR text.
pub fn classify_message_type(txt: &str, is_voice: Option<bool>) -> &'static str {
    if is_voice == Some(true) {
        return "voice";
    }
    let t = txt.trim();
    let lower = t.to_lowercase();
    if t.contains("[视频]") || lower.contains("[video]") {
        return "video";
    }
    if t.contains("[位置]") || lower.contains("[location]") || lower.contains("shared location") {
        return "location";
    }
    if t.contains("[名片]")
        || t.contains("个人名片")
        || lower.contains("[contact card]")
        || lower.contains("contact card")
    {
        return "contact_card";
    }
    if t.contains("[小程序]")
        || t.contains("小程序")
        || lower.contains("[mini program]")
        || lower.contains("mini program")
    {
        return "mini_program";
    }
    if t.contains("[微信红包]") || t.contains("微信红包") || lower.contains("red packet") {
        return "red_packet";
    }
    if t.contains("[转账]")
        || t.contains("微信转账")
        || lower.contains("wechat transfer")
        || lower.contains("transfer to you")
    {
        return "transfer";
    }
    if t.contains("[动画表情]") || lower.contains("[sticker]") {
        return "sticker";
    }
    if t.contains("[图片]") || lower.contains("[photo]") || lower.contains("[image]") {
        return "image";
    }
    if t.contains("[文件]") || lower.contains("[file]") {
        return "file";
    }
    if t.contains("[链接]")
        || lower.contains("[link]")
        || lower.starts_with("http://")
        || lower.starts_with("https://")
    {
        return "link";
    }
    "text"
}

/// Detect whether a captured WeChat window is showing the QR login screen, lock screen, or logged-in chat UI.
pub fn detect_login_state(snap: &WindowSnapshot) -> String {
    let w = snap.window.bounds.width;
    let h = snap.window.bounds.height;
    // WeChat macOS QR login window is typically narrow portrait (~280-360 x 380-460)
    let full = Rect::new(0.0, 0.0, w, h);
    let boxes = snap.ocr_rect(full);
    let joined = boxes
        .iter()
        .map(|b| b.text.to_lowercase())
        .collect::<Vec<_>>()
        .join(" ");

    if joined.contains("scan qr")
        || joined.contains("scan to log in")
        || joined.contains("扫码登录")
        || joined.contains("扫一扫登录")
        || joined.contains("log in") && w < 450.0
        || joined.contains("switch account") && w < 450.0
        || joined.contains("切换账号") && w < 450.0
    {
        return "qr_login".to_string();
    }
    if joined.contains("locked") && w < 450.0 || joined.contains("已锁定") {
        return "locked".to_string();
    }
    "logged_in".to_string()
}

/// Directory storing cropped contact/group avatar PNGs.
pub fn avatar_cache_dir() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
    PathBuf::from(home)
        .join("Library")
        .join("Application Support")
        .join("WeChatRelay")
        .join("avatars")
}

/// Deterministic FNV-1a 64-bit filename for a chat/contact name.
pub fn avatar_filename(name: &str) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for byte in name.trim().as_bytes() {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("{hash:016x}.png")
}

/// Full filesystem path for a cached contact/group avatar PNG.
pub fn avatar_path(name: &str) -> PathBuf {
    avatar_cache_dir().join(avatar_filename(name))
}

/// Check if an RGBA buffer has enough visual variance to be a real avatar (not a solid background).
fn has_avatar_variance(rgba: &[u8]) -> bool {
    if rgba.len() < 16 {
        return false;
    }
    let first = [rgba[0], rgba[1], rgba[2]];
    let mut varied = 0usize;
    let total = rgba.len() / 4;
    for chunk in rgba.as_chunks::<4>().0.iter().step_by(4) {
        let diff = (chunk[0] as i32 - first[0] as i32).abs()
            + (chunk[1] as i32 - first[1] as i32).abs()
            + (chunk[2] as i32 - first[2] as i32).abs();
        if diff > 24 {
            varied += 1;
        }
    }
    varied * 20 >= total.max(1)
}

fn save_cropped_avatar(snap: &WindowSnapshot, rect: Rect, name: &str, unread: bool) {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return;
    }
    let path = avatar_path(trimmed);
    if let Ok(meta) = std::fs::metadata(&path) {
        // Keep an existing clean avatar instead of overwriting with one that has a red unread badge
        if unread {
            return;
        }
        if let Ok(modified) = meta.modified()
            && SystemTime::now()
                .duration_since(modified)
                .unwrap_or(Duration::MAX)
                < Duration::from_secs(60)
        {
            return;
        }
    }

    let (rgba, w, h) = snap.crop_rgba_logical(rect);
    if w < 16 || h < 16 || !has_avatar_variance(&rgba) {
        return;
    }
    let Some(img) = image::RgbaImage::from_raw(w, h, rgba) else {
        return;
    };
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension(format!("png.tmp.{}", std::process::id()));
    if img.save_with_format(&tmp, image::ImageFormat::Png).is_ok() {
        let _ = std::fs::rename(&tmp, &path);
    } else {
        let _ = std::fs::remove_file(&tmp);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn avatar_filename_is_deterministic_and_trimmed() {
        assert_eq!(avatar_filename("Emily"), avatar_filename("  Emily \n"));
        assert_ne!(avatar_filename("Emily"), avatar_filename("Alice"));
        assert!(avatar_filename("Emily").ends_with(".png"));
        assert_eq!(avatar_filename("Emily").len(), 20);
    }

    #[test]
    fn avatar_variance_rejects_flat_background() {
        let flat = vec![240u8; 40 * 40 * 4];
        assert!(!has_avatar_variance(&flat));

        let mut varied = vec![240u8; 40 * 40 * 4];
        for px in varied.as_chunks_mut::<4>().0.iter_mut().skip(40 * 10) {
            px[0] = 20;
            px[1] = 180;
            px[2] = 90;
        }
        assert!(has_avatar_variance(&varied));
    }

    #[test]
    fn classify_rich_message_types() {
        assert_eq!(classify_message_type("hello", None), "text");
        assert_eq!(classify_message_type("5\"", Some(true)), "voice");
        assert_eq!(classify_message_type("[视频]", None), "video");
        assert_eq!(
            classify_message_type("[位置] Central Park", None),
            "location"
        );
        assert_eq!(classify_message_type("[名片] Alice", None), "contact_card");
        assert_eq!(
            classify_message_type("[小程序] Meituan", None),
            "mini_program"
        );
        assert_eq!(
            classify_message_type("[微信红包] Happy New Year", None),
            "red_packet"
        );
        assert_eq!(classify_message_type("[转账] ¥100", None), "transfer");
        assert_eq!(classify_message_type("[文件] report.pdf", None), "file");
        assert_eq!(classify_message_type("https://example.com", None), "link");
    }

    #[test]
    fn zero_dimension_snapshot_does_not_panic() {
        let snap = WindowSnapshot {
            window: NativeWindow {
                pid: 1,
                window_id: 1,
                layer: 0,
                bounds: Rect::new(0.0, 0.0, 0.0, 0.0),
                is_on_screen: true,
                title: String::new(),
                owner_name: String::new(),
            },
            rgba: Vec::new(),
            img_width: 0,
            img_height: 0,
            scale_x: 0.0,
            scale_y: 0.0,
        };
        assert_eq!(snap.pixel_at_logical(10.0, 10.0), [0, 0, 0, 255]);
        assert_eq!(
            snap.crop_rgba_logical(Rect::new(0.0, 0.0, 10.0, 10.0)),
            (Vec::new(), 0, 0)
        );
        assert!(snap.ocr_rect(Rect::new(0.0, 0.0, 10.0, 10.0)).is_empty());
    }
}
