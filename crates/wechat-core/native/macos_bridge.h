#ifndef WECHAT_MACOS_BRIDGE_H
#define WECHAT_MACOS_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t window_id;
    int32_t pid;
    int32_t layer;
    double x;
    double y;
    double width;
    double height;
    bool is_on_screen;
    char *title;
    char *owner_name;
} WmWindowInfo;

typedef struct {
    char *text;
    double x;
    double y;
    double width;
    double height;
    float confidence;
} WmOcrBox;

// Permissions & Environment
bool wm_is_accessibility_trusted(void);
bool wm_is_screen_recording_granted(void);
bool wm_is_screen_locked(void);

// Multi-instance discovery & window listing
bool wm_list_wechat_windows(int32_t filter_pid, WmWindowInfo **out_list, size_t *out_count);
void wm_free_window_list(WmWindowInfo *list, size_t count);
int32_t wm_get_frontmost_pid(void);
bool wm_activate_pid(int32_t pid, uint32_t window_id);
int32_t wm_post_slps_window_focus(int32_t pid, uint32_t window_id, bool active);

// Window Capture
bool wm_capture_window_rgba(
    uint32_t window_id,
    bool retina,
    uint8_t **out_rgba,
    uint32_t *out_width,
    uint32_t *out_height,
    size_t *out_len
);
bool wm_capture_region_rgba(
    double x,
    double y,
    double width,
    double height,
    bool retina,
    uint8_t **out_rgba,
    uint32_t *out_width,
    uint32_t *out_height,
    size_t *out_len
);
void wm_free_bytes(uint8_t *ptr);

// Apple Vision OCR
bool wm_ocr_rgba(
    const uint8_t *rgba,
    uint32_t width,
    uint32_t height,
    WmOcrBox **out_boxes,
    size_t *out_count
);
void wm_free_ocr_boxes(WmOcrBox *boxes, size_t count);

// Window-Routed Background Input
// event_type: 1=left_down, 2=left_up, 3=right_down, 4=right_up, 5=mouse_moved
bool wm_post_mouse_event(
    int32_t pid,
    uint32_t window_id,
    int32_t event_type,
    double screen_x,
    double screen_y,
    double local_x,
    double local_y,
    int32_t click_count,
    uint64_t flags,
    bool routed
);

bool wm_post_scroll_event(
    int32_t pid,
    uint32_t window_id,
    double screen_x,
    double screen_y,
    double local_x,
    double local_y,
    int32_t delta_y,
    int32_t delta_x,
    bool routed
);

bool wm_post_key_event(
    int32_t pid,
    uint32_t window_id,
    uint16_t keycode,
    bool key_down,
    uint64_t flags,
    bool routed
);

bool wm_post_unicode_text(
    int32_t pid,
    uint32_t window_id,
    const char *utf8_text,
    bool routed
);

// Clipboard
char *wm_clipboard_get_text(void);
bool wm_clipboard_set_text(const char *utf8_text);
bool wm_clipboard_set_files(const char *const *paths, size_t count);
void *wm_clipboard_snapshot(void);
void wm_clipboard_restore(void *snapshot);
void wm_free_string(char *s);

// Accessibility
char *wm_ax_get_window_title(int32_t pid, uint32_t window_id);

#ifdef __cplusplus
}
#endif

#endif // WECHAT_MACOS_BRIDGE_H
