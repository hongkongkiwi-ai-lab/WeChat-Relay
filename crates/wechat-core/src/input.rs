use std::thread;
use std::time::Duration;

use wechat_protocol::Rect;

use crate::error::{Result, WeChatError};
use crate::ffi::{self, NativeWindow};
use crate::vision::{MainWindowLayout, WindowSnapshot, detect_active_chat_title};

// macOS virtual keycodes
pub const KEY_A: u16 = 0x00;
pub const KEY_C: u16 = 0x08;
pub const KEY_F: u16 = 0x03;
pub const KEY_V: u16 = 0x09;
pub const KEY_W: u16 = 0x0D;
pub const KEY_RETURN: u16 = 0x24;
pub const KEY_TAB: u16 = 0x30;
pub const KEY_SPACE: u16 = 0x31;
pub const KEY_BACKSPACE: u16 = 0x33;
pub const KEY_ESCAPE: u16 = 0x35;
pub const KEY_DOWN: u16 = 0x7D;
pub const KEY_UP: u16 = 0x7E;

// CGEventFlags
pub const FLAG_COMMAND: u64 = 0x0010_0000;
pub const FLAG_SHIFT: u64 = 0x0002_0000;
pub const FLAG_ALTERNATE: u64 = 0x0008_0000;
pub const FLAG_CONTROL: u64 = 0x0004_0000;

pub fn sleep_ms(ms: u64) {
    thread::sleep(Duration::from_millis(ms));
}

pub fn ensure_accessibility() -> Result<()> {
    if !ffi::is_accessibility_trusted() {
        return Err(WeChatError::new(
            "accessibility_denied",
            "macOS Accessibility permission is not granted.",
        )
        .with_hint("Grant Accessibility permission in System Settings -> Privacy & Security."));
    }
    Ok(())
}

/// Click a window-local logical coordinate using background window routing (no cursor hijack).
pub fn click_local(win: &NativeWindow, local_x: f64, local_y: f64) -> Result<()> {
    ensure_accessibility()?;
    let sx = win.bounds.x + local_x;
    let sy = win.bounds.y + local_y;

    let _ = ffi::post_slps_window_focus(win.pid, win.window_id, true);
    ffi::post_mouse_event(
        win.pid,
        win.window_id,
        5,
        sx,
        sy,
        local_x,
        local_y,
        0,
        0,
        true,
    );
    sleep_ms(12);
    ffi::post_mouse_event(
        win.pid,
        win.window_id,
        1,
        sx,
        sy,
        local_x,
        local_y,
        1,
        0,
        true,
    );
    sleep_ms(22);
    ffi::post_mouse_event(
        win.pid,
        win.window_id,
        2,
        sx,
        sy,
        local_x,
        local_y,
        1,
        0,
        true,
    );
    sleep_ms(25);
    Ok(())
}

/// Right-click a window-local logical coordinate.
pub fn right_click_local(win: &NativeWindow, local_x: f64, local_y: f64) -> Result<()> {
    ensure_accessibility()?;
    let sx = win.bounds.x + local_x;
    let sy = win.bounds.y + local_y;

    let _ = ffi::post_slps_window_focus(win.pid, win.window_id, true);
    ffi::post_mouse_event(
        win.pid,
        win.window_id,
        5,
        sx,
        sy,
        local_x,
        local_y,
        0,
        0,
        true,
    );
    sleep_ms(15);
    ffi::post_mouse_event(
        win.pid,
        win.window_id,
        3,
        sx,
        sy,
        local_x,
        local_y,
        1,
        0,
        true,
    );
    sleep_ms(25);
    ffi::post_mouse_event(
        win.pid,
        win.window_id,
        4,
        sx,
        sy,
        local_x,
        local_y,
        1,
        0,
        true,
    );
    sleep_ms(40);
    Ok(())
}

/// Scroll at a window-local logical coordinate. Positive `delta_y` scrolls UP (older messages).
pub fn scroll_local(
    win: &NativeWindow,
    local_x: f64,
    local_y: f64,
    delta_y: i32,
    steps: usize,
) -> Result<()> {
    ensure_accessibility()?;
    let sx = win.bounds.x + local_x;
    let sy = win.bounds.y + local_y;

    let _ = ffi::post_slps_window_focus(win.pid, win.window_id, true);
    for _ in 0..steps.max(1) {
        ffi::post_scroll_event(
            win.pid,
            win.window_id,
            sx,
            sy,
            local_x,
            local_y,
            delta_y,
            0,
            true,
        );
        sleep_ms(30);
    }
    Ok(())
}

pub fn press_key(win: &NativeWindow, keycode: u16, flags: u64) -> Result<()> {
    ensure_accessibility()?;
    ffi::post_key_event(win.pid, win.window_id, keycode, true, flags, true);
    sleep_ms(18);
    ffi::post_key_event(win.pid, win.window_id, keycode, false, flags, true);
    sleep_ms(22);
    Ok(())
}

/// Type Unicode text into the focused WeChat field via routed keyboard events.
pub fn type_text(win: &NativeWindow, text: &str) -> Result<()> {
    ensure_accessibility()?;
    if text.is_empty() {
        return Ok(());
    }
    if !ffi::post_unicode_text(win.pid, win.window_id, text, true) {
        return Err(WeChatError::new(
            "input_failed",
            "Failed to post Unicode text to WeChat.",
        ));
    }
    sleep_ms(35);
    Ok(())
}

/// Paste text using clipboard (preserving all previous clipboard items/types).
pub fn paste_text(win: &NativeWindow, text: &str) -> Result<()> {
    ensure_accessibility()?;
    let _guard = ffi::ClipboardGuard::capture();
    ffi::clipboard_set_text(text);
    sleep_ms(35);
    press_key(win, KEY_V, FLAG_COMMAND)?;
    sleep_ms(180);
    Ok(())
}

/// Paste files/images into the active WeChat composer via NSPasteboard file URLs + Cmd+V.
pub fn paste_files(win: &NativeWindow, paths: &[String]) -> Result<()> {
    ensure_accessibility()?;
    let _guard = ffi::ClipboardGuard::capture();
    if !ffi::clipboard_set_files(paths) {
        return Err(WeChatError::new(
            "clipboard_file_error",
            "Failed to write file paths to macOS clipboard.",
        ));
    }
    sleep_ms(50);
    press_key(win, KEY_V, FLAG_COMMAND)?;
    sleep_ms(260);
    Ok(())
}

/// Navigate to a chat by name in the background via Cmd+F search, avoiding cursor hijacking.
/// If the target chat is already open in the header, reuses it immediately without searching.
pub fn open_chat_by_name(win: &NativeWindow, chat_name: &str) -> Result<String> {
    let target = chat_name.trim();
    if target.is_empty() {
        return Err(WeChatError::new(
            "invalid_argument",
            "chat_name cannot be empty.",
        ));
    }

    // Fast path: check if already open
    let snap = WindowSnapshot::capture(win.clone(), false)?;
    let layout = MainWindowLayout::detect(&snap);
    if let Some(current) = detect_active_chat_title(&snap, &layout) {
        if titles_match(&current, target) {
            return Ok(current);
        }
    }

    // Open sidebar search via Cmd+F
    let (sx, sy) = layout.search_box_rect.center();
    click_local(win, sx, sy)?;
    sleep_ms(80);
    press_key(win, KEY_A, FLAG_COMMAND)?;
    press_key(win, KEY_BACKSPACE, 0)?;
    sleep_ms(50);

    // Type search query
    type_text(win, target)?;
    sleep_ms(320);

    // Press Return to select top matching chat
    press_key(win, KEY_RETURN, 0)?;
    sleep_ms(260);

    // Verify opened chat header via OCR
    let after = WindowSnapshot::capture(win.clone(), false)?;
    let after_layout = MainWindowLayout::detect(&after);
    if let Some(opened) = detect_active_chat_title(&after, &after_layout) {
        if !titles_match(&opened, target) {
            return Err(WeChatError::new(
                "chat_not_found",
                format!(
                    "Requested chat '{}' did not open (active header is '{}').",
                    target, opened
                ),
            ));
        }
        return Ok(opened);
    }

    Ok(target.to_string())
}

/// Find a text box matching `query` inside a region via OCR and return its rect.
pub fn find_ocr_target(
    snap: &WindowSnapshot,
    region: Rect,
    query: &str,
    occurrence: usize,
) -> Option<Rect> {
    let needle = query.trim().to_lowercase();
    let mut matches: Vec<Rect> = snap
        .ocr_rect(region)
        .into_iter()
        .filter(|b| b.text.to_lowercase().contains(&needle))
        .map(|b| b.rect)
        .collect();
    if matches.is_empty() {
        return None;
    }
    // Order bottom-to-top (newest first) for chat message targeting
    matches.sort_by(|a, b| b.y.total_cmp(&a.y));
    let idx = occurrence.saturating_sub(1);
    matches.get(idx).copied()
}

pub fn titles_match(actual: &str, target: &str) -> bool {
    let a = normalize_title(actual);
    let t = normalize_title(target);
    if a.is_empty() || t.is_empty() {
        return false;
    }
    if a == t {
        return true;
    }
    // Only allow prefix matching when one side is ellipsized by the narrow WeChat header
    if let Some(prefix) = a.strip_suffix("...").or_else(|| a.strip_suffix('…')) {
        let p = prefix.trim();
        if !p.is_empty() && t.starts_with(p) {
            return true;
        }
    }
    if let Some(prefix) = t.strip_suffix("...").or_else(|| t.strip_suffix('…')) {
        let p = prefix.trim();
        if !p.is_empty() && a.starts_with(p) {
            return true;
        }
    }
    false
}

fn normalize_title(s: &str) -> String {
    // Strip trailing group member count like "Family (5)" -> "Family"
    let trimmed = s.trim();
    let base = if let Some(idx) = trimmed.rfind('(') {
        if trimmed.ends_with(')')
            && trimmed[idx + 1..trimmed.len() - 1]
                .chars()
                .all(|c| c.is_ascii_digit())
        {
            trimmed[..idx].trim()
        } else {
            trimmed
        }
    } else {
        trimmed
    };
    base.to_lowercase()
}
