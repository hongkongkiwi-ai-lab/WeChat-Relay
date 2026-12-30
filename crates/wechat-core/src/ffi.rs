use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::ptr;

use wechat_protocol::Rect;

#[repr(C)]
struct WmWindowInfo {
    window_id: u32,
    pid: i32,
    layer: i32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    is_on_screen: bool,
    title: *mut c_char,
    owner_name: *mut c_char,
}

#[repr(C)]
struct WmOcrBox {
    text: *mut c_char,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    confidence: f32,
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn wm_is_accessibility_trusted() -> bool;
    fn wm_is_screen_recording_granted() -> bool;
    fn wm_is_screen_locked() -> bool;

    fn wm_list_wechat_windows(
        filter_pid: i32,
        out_list: *mut *mut WmWindowInfo,
        out_count: *mut usize,
    ) -> bool;
    fn wm_free_window_list(list: *mut WmWindowInfo, count: usize);
    fn wm_get_frontmost_pid() -> i32;
    fn wm_activate_pid(pid: i32, window_id: u32) -> bool;
    fn wm_post_slps_window_focus(pid: i32, window_id: u32, active: bool) -> i32;

    fn wm_capture_window_rgba(
        window_id: u32,
        retina: bool,
        out_rgba: *mut *mut u8,
        out_width: *mut u32,
        out_height: *mut u32,
        out_len: *mut usize,
    ) -> bool;
    fn wm_capture_region_rgba(
        x: f64,
        y: f64,
        width: f64,
        height: f64,
        retina: bool,
        out_rgba: *mut *mut u8,
        out_width: *mut u32,
        out_height: *mut u32,
        out_len: *mut usize,
    ) -> bool;
    fn wm_free_bytes(ptr: *mut u8);

    fn wm_ocr_rgba(
        rgba: *const u8,
        width: u32,
        height: u32,
        out_boxes: *mut *mut WmOcrBox,
        out_count: *mut usize,
    ) -> bool;
    fn wm_free_ocr_boxes(boxes: *mut WmOcrBox, count: usize);

    fn wm_post_mouse_event(
        pid: i32,
        window_id: u32,
        event_type: i32,
        screen_x: f64,
        screen_y: f64,
        local_x: f64,
        local_y: f64,
        click_count: i32,
        flags: u64,
        routed: bool,
    ) -> bool;

    fn wm_post_scroll_event(
        pid: i32,
        window_id: u32,
        screen_x: f64,
        screen_y: f64,
        local_x: f64,
        local_y: f64,
        delta_y: i32,
        delta_x: i32,
        routed: bool,
    ) -> bool;

    fn wm_post_key_event(
        pid: i32,
        window_id: u32,
        keycode: u16,
        key_down: bool,
        flags: u64,
        routed: bool,
    ) -> bool;

    fn wm_post_unicode_text(
        pid: i32,
        window_id: u32,
        utf8_text: *const c_char,
        routed: bool,
    ) -> bool;

    fn wm_clipboard_get_text() -> *mut c_char;
    fn wm_clipboard_set_text(utf8_text: *const c_char) -> bool;
    fn wm_clipboard_set_files(paths: *const *const c_char, count: usize) -> bool;
    fn wm_clipboard_snapshot() -> *mut c_void;
    fn wm_clipboard_restore(snapshot: *mut c_void);
    fn wm_free_string(s: *mut c_char);

    fn wm_ax_get_window_title(pid: i32, window_id: u32) -> *mut c_char;
}

/// Safe Rust representation of a macOS window belonging to WeChat.
#[derive(Debug, Clone)]
pub struct NativeWindow {
    pub window_id: u32,
    pub pid: i32,
    pub layer: i32,
    pub bounds: Rect,
    pub is_on_screen: bool,
    pub title: String,
    pub owner_name: String,
}

/// Safe Rust representation of an Apple Vision OCR bounding box.
#[derive(Debug, Clone)]
pub struct OcrTextBox {
    pub text: String,
    pub rect: Rect,
    pub confidence: f32,
}

pub fn is_accessibility_trusted() -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_is_accessibility_trusted()
    }
    #[cfg(not(target_os = "macos"))]
    false
}

pub fn is_screen_recording_granted() -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_is_screen_recording_granted()
    }
    #[cfg(not(target_os = "macos"))]
    false
}

pub fn is_screen_locked() -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_is_screen_locked()
    }
    #[cfg(not(target_os = "macos"))]
    false
}

pub fn get_frontmost_pid() -> i32 {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_get_frontmost_pid()
    }
    #[cfg(not(target_os = "macos"))]
    -1
}

pub fn activate_pid(pid: i32, window_id: u32) -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_activate_pid(pid, window_id)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (pid, window_id);
        false
    }
}

pub fn post_slps_window_focus(pid: i32, window_id: u32, active: bool) -> i32 {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_post_slps_window_focus(pid, window_id, active)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (pid, window_id, active);
        -1
    }
}

pub fn list_wechat_windows(filter_pid: Option<i32>) -> Vec<NativeWindow> {
    #[cfg(target_os = "macos")]
    unsafe {
        let mut ptr_list: *mut WmWindowInfo = ptr::null_mut();
        let mut count: usize = 0;
        let ok = wm_list_wechat_windows(filter_pid.unwrap_or(0), &mut ptr_list, &mut count);
        if !ok || ptr_list.is_null() || count == 0 {
            return Vec::new();
        }
        let slice = std::slice::from_raw_parts(ptr_list, count);
        let mut out = Vec::with_capacity(count);
        for item in slice {
            let title = if item.title.is_null() {
                String::new()
            } else {
                CStr::from_ptr(item.title).to_string_lossy().into_owned()
            };
            let owner_name = if item.owner_name.is_null() {
                String::new()
            } else {
                CStr::from_ptr(item.owner_name)
                    .to_string_lossy()
                    .into_owned()
            };
            out.push(NativeWindow {
                window_id: item.window_id,
                pid: item.pid,
                layer: item.layer,
                bounds: Rect::new(item.x, item.y, item.width, item.height),
                is_on_screen: item.is_on_screen,
                title,
                owner_name,
            });
        }
        wm_free_window_list(ptr_list, count);
        out
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = filter_pid;
        Vec::new()
    }
}

pub fn capture_window_rgba(window_id: u32, retina: bool) -> Option<(Vec<u8>, u32, u32)> {
    #[cfg(target_os = "macos")]
    unsafe {
        let mut ptr_bytes: *mut u8 = ptr::null_mut();
        let mut width: u32 = 0;
        let mut height: u32 = 0;
        let mut len: usize = 0;
        let ok = wm_capture_window_rgba(
            window_id,
            retina,
            &mut ptr_bytes,
            &mut width,
            &mut height,
            &mut len,
        );
        if !ok || ptr_bytes.is_null() || len == 0 {
            return None;
        }
        let vec = std::slice::from_raw_parts(ptr_bytes, len).to_vec();
        wm_free_bytes(ptr_bytes);
        Some((vec, width, height))
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (window_id, retina);
        None
    }
}

pub fn capture_region_rgba(
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    retina: bool,
) -> Option<(Vec<u8>, u32, u32)> {
    #[cfg(target_os = "macos")]
    unsafe {
        let mut ptr_bytes: *mut u8 = ptr::null_mut();
        let mut out_w: u32 = 0;
        let mut out_h: u32 = 0;
        let mut len: usize = 0;
        let ok = wm_capture_region_rgba(
            x,
            y,
            width,
            height,
            retina,
            &mut ptr_bytes,
            &mut out_w,
            &mut out_h,
            &mut len,
        );
        if !ok || ptr_bytes.is_null() || len == 0 {
            return None;
        }
        let vec = std::slice::from_raw_parts(ptr_bytes, len).to_vec();
        wm_free_bytes(ptr_bytes);
        Some((vec, out_w, out_h))
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (x, y, width, height, retina);
        None
    }
}

pub fn ocr_rgba(rgba: &[u8], width: u32, height: u32) -> Vec<OcrTextBox> {
    #[cfg(target_os = "macos")]
    unsafe {
        if width == 0 || height == 0 {
            return Vec::new();
        }
        let Some(expected) = (width as usize)
            .checked_mul(height as usize)
            .and_then(|px| px.checked_mul(4))
        else {
            return Vec::new();
        };
        if rgba.len() < expected {
            return Vec::new();
        }
        let mut ptr_boxes: *mut WmOcrBox = ptr::null_mut();
        let mut count: usize = 0;
        let ok = wm_ocr_rgba(rgba.as_ptr(), width, height, &mut ptr_boxes, &mut count);
        if !ok || ptr_boxes.is_null() {
            return Vec::new();
        }
        if count == 0 {
            wm_free_ocr_boxes(ptr_boxes, 0);
            return Vec::new();
        }
        let slice = std::slice::from_raw_parts(ptr_boxes, count);
        let mut out = Vec::with_capacity(count);
        for b in slice {
            let text = if b.text.is_null() {
                String::new()
            } else {
                CStr::from_ptr(b.text).to_string_lossy().into_owned()
            };
            if !text.is_empty() {
                out.push(OcrTextBox {
                    text,
                    rect: Rect::new(b.x, b.y, b.width, b.height),
                    confidence: b.confidence,
                });
            }
        }
        wm_free_ocr_boxes(ptr_boxes, count);
        out
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (rgba, width, height);
        Vec::new()
    }
}

#[allow(clippy::too_many_arguments)]
pub fn post_mouse_event(
    pid: i32,
    window_id: u32,
    event_type: i32,
    screen_x: f64,
    screen_y: f64,
    local_x: f64,
    local_y: f64,
    click_count: i32,
    flags: u64,
    routed: bool,
) -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_post_mouse_event(
            pid,
            window_id,
            event_type,
            screen_x,
            screen_y,
            local_x,
            local_y,
            click_count,
            flags,
            routed,
        )
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (
            pid,
            window_id,
            event_type,
            screen_x,
            screen_y,
            local_x,
            local_y,
            click_count,
            flags,
            routed,
        );
        false
    }
}

#[allow(clippy::too_many_arguments)]
pub fn post_scroll_event(
    pid: i32,
    window_id: u32,
    screen_x: f64,
    screen_y: f64,
    local_x: f64,
    local_y: f64,
    delta_y: i32,
    delta_x: i32,
    routed: bool,
) -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_post_scroll_event(
            pid, window_id, screen_x, screen_y, local_x, local_y, delta_y, delta_x, routed,
        )
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (
            pid, window_id, screen_x, screen_y, local_x, local_y, delta_y, delta_x, routed,
        );
        false
    }
}

pub fn post_key_event(
    pid: i32,
    window_id: u32,
    keycode: u16,
    key_down: bool,
    flags: u64,
    routed: bool,
) -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        wm_post_key_event(pid, window_id, keycode, key_down, flags, routed)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (pid, window_id, keycode, key_down, flags, routed);
        false
    }
}

pub fn post_unicode_text(pid: i32, window_id: u32, text: &str, routed: bool) -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        match CString::new(text) {
            Ok(c) => wm_post_unicode_text(pid, window_id, c.as_ptr(), routed),
            Err(_) => false,
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (pid, window_id, text, routed);
        false
    }
}

/// RAII guard that snapshots all NSPasteboard items/types and restores them on Drop.
pub struct ClipboardGuard {
    #[cfg(target_os = "macos")]
    ptr: *mut c_void,
}

impl ClipboardGuard {
    pub fn capture() -> Self {
        #[cfg(target_os = "macos")]
        unsafe {
            Self {
                ptr: wm_clipboard_snapshot(),
            }
        }
        #[cfg(not(target_os = "macos"))]
        Self {}
    }
}

impl Drop for ClipboardGuard {
    fn drop(&mut self) {
        #[cfg(target_os = "macos")]
        unsafe {
            if !self.ptr.is_null() {
                wm_clipboard_restore(self.ptr);
                self.ptr = ptr::null_mut();
            }
        }
    }
}

pub fn clipboard_get_text() -> Option<String> {
    #[cfg(target_os = "macos")]
    unsafe {
        let ptr = wm_clipboard_get_text();
        if ptr.is_null() {
            return None;
        }
        let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
        wm_free_string(ptr);
        Some(s)
    }
    #[cfg(not(target_os = "macos"))]
    None
}

pub fn clipboard_set_text(text: &str) -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        match CString::new(text) {
            Ok(c) => wm_clipboard_set_text(c.as_ptr()),
            Err(_) => false,
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = text;
        false
    }
}

pub fn clipboard_set_files(paths: &[String]) -> bool {
    #[cfg(target_os = "macos")]
    unsafe {
        let cstrings: Vec<CString> = paths
            .iter()
            .filter_map(|p| CString::new(p.as_str()).ok())
            .collect();
        if cstrings.is_empty() {
            return false;
        }
        let ptrs: Vec<*const c_char> = cstrings.iter().map(|c| c.as_ptr()).collect();
        wm_clipboard_set_files(ptrs.as_ptr(), ptrs.len())
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = paths;
        false
    }
}

pub fn ax_get_window_title(pid: i32, window_id: u32) -> Option<String> {
    #[cfg(target_os = "macos")]
    unsafe {
        let ptr = wm_ax_get_window_title(pid, window_id);
        if ptr.is_null() {
            return None;
        }
        let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
        wm_free_string(ptr);
        Some(s)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (pid, window_id);
        None
    }
}
