#import "macos_bridge.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>
#import <dlfcn.h>
#import <stdlib.h>
#import <string.h>

// Private CoreGraphics / SkyLight / ApplicationServices symbols loaded dynamically
typedef CGImageRef (*fn_CGWindowListCreateImage)(CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption);
typedef void (*fn_CGEventSetWindowLocation)(CGEventRef, CGPoint);
typedef int32_t (*fn_GetProcessForPID)(int32_t, uint32_t[2]);
typedef int32_t (*fn_GetProcessPID)(const uint32_t[2], int32_t *);
typedef int32_t (*fn_SLPSPostEventRecordTo)(uint32_t[2], uint8_t *);
typedef int32_t (*fn_SLPSGetFrontProcess)(uint32_t[2]);
typedef int32_t (*fn_SLPSSetFrontProcessWithOptions)(uint32_t[2], uint32_t, uint32_t);
typedef int32_t (*fn_AXUIElementGetWindow)(AXUIElementRef, uint32_t *);

static dispatch_once_t s_sym_once;
static fn_CGWindowListCreateImage s_cg_capture_window = NULL;
static fn_CGEventSetWindowLocation s_set_win_loc = NULL;
static fn_GetProcessForPID s_get_psn = NULL;
static fn_GetProcessPID s_get_pid = NULL;
static fn_SLPSPostEventRecordTo s_slps_post = NULL;
static fn_SLPSGetFrontProcess s_slps_get_front = NULL;
static fn_SLPSSetFrontProcessWithOptions s_slps_set_front = NULL;
static fn_AXUIElementGetWindow s_ax_get_window = NULL;

static void wm_load_private_symbols(void) {
    dispatch_once(&s_sym_once, ^{
        void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
        void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        void *as = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY);
        if (cg) {
            s_cg_capture_window = (fn_CGWindowListCreateImage)dlsym(cg, "CGWindowListCreateImage");
            s_set_win_loc = (fn_CGEventSetWindowLocation)dlsym(cg, "CGEventSetWindowLocation");
        }
        if (as) {
            s_get_psn = (fn_GetProcessForPID)dlsym(as, "GetProcessForPID");
            s_get_pid = (fn_GetProcessPID)dlsym(as, "GetProcessPID");
            s_ax_get_window = (fn_AXUIElementGetWindow)dlsym(as, "_AXUIElementGetWindow");
        }
        if (sl) {
            s_slps_post = (fn_SLPSPostEventRecordTo)dlsym(sl, "SLPSPostEventRecordTo");
            s_slps_get_front = (fn_SLPSGetFrontProcess)dlsym(sl, "_SLPSGetFrontProcess");
            s_slps_set_front = (fn_SLPSSetFrontProcessWithOptions)dlsym(sl, "_SLPSSetFrontProcessWithOptions");
        }
    });
}

static char *wm_strdup_nsstring(NSString *str) {
    if (!str) return NULL;
    const char *utf8 = [str UTF8String];
    if (!utf8) return NULL;
    size_t len = strlen(utf8);
    char *copy = (char *)malloc(len + 1);
    if (!copy) return NULL;
    memcpy(copy, utf8, len + 1);
    return copy;
}

bool wm_is_accessibility_trusted(void) {
    return AXIsProcessTrusted() ? true : false;
}

bool wm_is_screen_recording_granted(void) {
    return CGPreflightScreenCaptureAccess() ? true : false;
}

bool wm_is_screen_locked(void) {
    @autoreleasepool {
        CFDictionaryRef dict = CGSessionCopyCurrentDictionary();
        if (!dict) return false;
        NSDictionary *nsDict = CFBridgingRelease(dict);
        NSNumber *locked = nsDict[@"CGSSessionScreenIsLocked"];
        return locked ? [locked boolValue] : false;
    }
}

bool wm_list_wechat_windows(int32_t filter_pid, WmWindowInfo **out_list, size_t *out_count) {
    if (!out_list || !out_count) return false;
    *out_list = NULL;
    *out_count = 0;

    @autoreleasepool {
        // Gather all running WeChat PIDs by bundle identifier
        NSMutableSet<NSNumber *> *wechatPids = [NSMutableSet set];
        NSArray<NSRunningApplication *> *apps =
            [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.tencent.xinWeChat"];
        for (NSRunningApplication *app in apps) {
            pid_t pid = app.processIdentifier;
            if (filter_pid <= 0 || pid == filter_pid) {
                [wechatPids addObject:@(pid)];
            }
        }

        // Exclude our own WeChatDesktop clone app (which has CFBundleDisplayName = "WeChat")
        NSMutableSet<NSNumber *> *excludedPids = [NSMutableSet set];
        NSArray<NSRunningApplication *> *cloneApps =
            [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.hongkongkiwi.wechat-relay.desktop"];
        for (NSRunningApplication *app in cloneApps) {
            [excludedPids addObject:@(app.processIdentifier)];
        }

        CFArrayRef cfWindows = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
        if (!cfWindows) return false;
        NSArray<NSDictionary *> *windows = CFBridgingRelease(cfWindows);

        NSMutableArray<NSDictionary *> *matched = [NSMutableArray array];
        for (NSDictionary *info in windows) {
            NSNumber *pidNum = info[(id)kCGWindowOwnerPID];
            NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
            int32_t pid = pidNum ? [pidNum intValue] : 0;

            if (filter_pid > 0 && pid != filter_pid) continue;
            if ([excludedPids containsObject:@(pid)]) continue;

            BOOL isWechat = [wechatPids containsObject:@(pid)] ||
                            [owner isEqualToString:@"WeChat"] ||
                            [owner isEqualToString:@"Weixin"] ||
                            [owner isEqualToString:@"微信"];
            if (!isWechat) continue;

            NSDictionary *bounds = info[(id)kCGWindowBounds];
            double w = [bounds[@"Width"] doubleValue];
            double h = [bounds[@"Height"] doubleValue];
            if (w <= 1.0 || h <= 1.0) continue;

            [matched addObject:info];
        }

        size_t count = matched.count;
        if (count == 0) return true;

        WmWindowInfo *arr = (WmWindowInfo *)calloc(count, sizeof(WmWindowInfo));
        if (!arr) return false;

        for (size_t i = 0; i < count; i++) {
            NSDictionary *info = matched[i];
            NSDictionary *bounds = info[(id)kCGWindowBounds];
            arr[i].window_id = [info[(id)kCGWindowNumber] unsignedIntValue];
            arr[i].pid = [info[(id)kCGWindowOwnerPID] intValue];
            arr[i].layer = [info[(id)kCGWindowLayer] intValue];
            arr[i].x = [bounds[@"X"] doubleValue];
            arr[i].y = [bounds[@"Y"] doubleValue];
            arr[i].width = [bounds[@"Width"] doubleValue];
            arr[i].height = [bounds[@"Height"] doubleValue];
            arr[i].is_on_screen = [info[(id)kCGWindowIsOnscreen] boolValue];
            NSString *title = info[(id)kCGWindowName] ?: @"";
            NSString *owner = info[(id)kCGWindowOwnerName] ?: @"";
            arr[i].title = wm_strdup_nsstring(title);
            arr[i].owner_name = wm_strdup_nsstring(owner);
        }

        *out_list = arr;
        *out_count = count;
        return true;
    }
}

void wm_free_window_list(WmWindowInfo *list, size_t count) {
    if (!list) return;
    for (size_t i = 0; i < count; i++) {
        free(list[i].title);
        free(list[i].owner_name);
    }
    free(list);
}

int32_t wm_get_frontmost_pid(void) {
    wm_load_private_symbols();
    if (s_slps_get_front && s_get_pid) {
        uint32_t psn[2] = {0, 0};
        if (s_slps_get_front(psn) == 0) {
            int32_t pid = 0;
            if (s_get_pid(psn, &pid) == 0 && pid > 0) {
                return pid;
            }
        }
    }
    @autoreleasepool {
        NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
        return front ? front.processIdentifier : -1;
    }
}

bool wm_activate_pid(int32_t pid, uint32_t window_id) {
    wm_load_private_symbols();
    if (s_get_psn && s_slps_set_front) {
        uint32_t psn[2] = {0, 0};
        if (s_get_psn(pid, psn) == 0) {
            // kCPSUserGenerated = 0x200 satisfies macOS Cooperative Activation
            if (s_slps_set_front(psn, window_id, 0x200) == 0) {
                return true;
            }
        }
    }
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app) return false;
        return [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
    }
}

int32_t wm_post_slps_window_focus(int32_t pid, uint32_t window_id, bool active) {
    wm_load_private_symbols();
    if (!s_get_psn || !s_slps_post) return -1;
    uint32_t psn[2] = {0, 0};
    int32_t rc = s_get_psn(pid, psn);
    if (rc != 0) return rc;
    uint8_t raw[0xF8];
    memset(raw, 0, sizeof(raw));
    raw[0x04] = 0xF8;
    raw[0x08] = 0x0D;
    raw[0x8A] = active ? 0x01 : 0x02;
    memcpy(&raw[0x3C], &window_id, sizeof(uint32_t));
    return s_slps_post(psn, raw);
}

static bool wm_cgimage_to_rgba(
    CGImageRef image,
    uint8_t **out_rgba,
    uint32_t *out_width,
    uint32_t *out_height,
    size_t *out_len
) {
    if (!image) return false;
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    if (width == 0 || height == 0) {
        CGImageRelease(image);
        return false;
    }

    size_t bytesPerRow = width * 4;
    size_t totalBytes = bytesPerRow * height;
    uint8_t *buf = (uint8_t *)calloc(totalBytes, 1);
    if (!buf) {
        CGImageRelease(image);
        return false;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        buf,
        width,
        height,
        8,
        bytesPerRow,
        cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(cs);

    if (!ctx) {
        free(buf);
        CGImageRelease(image);
        return false;
    }

    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);
    CGContextRelease(ctx);
    CGImageRelease(image);

    *out_rgba = buf;
    *out_width = (uint32_t)width;
    *out_height = (uint32_t)height;
    *out_len = totalBytes;
    return true;
}

bool wm_capture_window_rgba(
    uint32_t window_id,
    bool retina,
    uint8_t **out_rgba,
    uint32_t *out_width,
    uint32_t *out_height,
    size_t *out_len
) {
    if (!out_rgba || !out_width || !out_height || !out_len) return false;
    *out_rgba = NULL;
    *out_width = 0;
    *out_height = 0;
    *out_len = 0;

    wm_load_private_symbols();
    CGWindowImageOption opts = kCGWindowImageBoundsIgnoreFraming;
    if (!retina) {
        opts |= kCGWindowImageNominalResolution;
    }
    CGImageRef image = NULL;
    if (s_cg_capture_window) {
        image = s_cg_capture_window(
            CGRectNull,
            kCGWindowListOptionIncludingWindow,
            (CGWindowID)window_id,
            opts
        );
    }
    // Fallback to /usr/sbin/screencapture -x -o -l <window_id> if CGWindowListCreateImage is unavailable
    if (!image) {
        @autoreleasepool {
            NSString *tmpPath = [NSTemporaryDirectory()
                stringByAppendingPathComponent:[NSString stringWithFormat:@"wechat_cap_%u_%d_%u.png", window_id, getpid(), arc4random()]];
            NSTask *task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
            task.arguments = @[@"-x", @"-o", @"-l", [NSString stringWithFormat:@"%u", window_id], tmpPath];
            NSError *err = nil;
            if ([task launchAndReturnError:&err]) {
                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
                while (task.isRunning && [deadline timeIntervalSinceNow] > 0) {
                    [NSThread sleepForTimeInterval:0.05];
                }
                if (task.isRunning) {
                    [task terminate];
                    [task waitUntilExit];
                } else if (task.terminationStatus == 0) {
                    NSURL *fileUrl = [NSURL fileURLWithPath:tmpPath];
                    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)fileUrl, NULL);
                    if (src) {
                        image = CGImageSourceCreateImageAtIndex(src, 0, NULL);
                        CFRelease(src);
                    }
                }
            }
            [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
        }
    }
    return wm_cgimage_to_rgba(image, out_rgba, out_width, out_height, out_len);
}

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
) {
    if (!out_rgba || !out_width || !out_height || !out_len || width <= 1.0 || height <= 1.0) return false;
    *out_rgba = NULL;
    *out_width = 0;
    *out_height = 0;
    *out_len = 0;

    wm_load_private_symbols();
    CGWindowImageOption opts = kCGWindowImageBoundsIgnoreFraming;
    if (!retina) {
        opts |= kCGWindowImageNominalResolution;
    }
    CGRect rect = CGRectMake(x, y, width, height);
    CGImageRef image = NULL;
    if (s_cg_capture_window) {
        image = s_cg_capture_window(
            rect,
            kCGWindowListOptionOnScreenOnly,
            kCGNullWindowID,
            opts
        );
    }
    if (!image) {
        @autoreleasepool {
            NSString *tmpPath = [NSTemporaryDirectory()
                stringByAppendingPathComponent:[NSString stringWithFormat:@"wechat_reg_%d_%u.png", getpid(), arc4random()]];
            NSTask *task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
            task.arguments = @[
                @"-x",
                @"-R",
                [NSString stringWithFormat:@"%.0f,%.0f,%.0f,%.0f", x, y, width, height],
                tmpPath
            ];
            NSError *err = nil;
            if ([task launchAndReturnError:&err]) {
                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
                while (task.isRunning && [deadline timeIntervalSinceNow] > 0) {
                    [NSThread sleepForTimeInterval:0.05];
                }
                if (task.isRunning) {
                    [task terminate];
                    [task waitUntilExit];
                } else if (task.terminationStatus == 0) {
                    NSURL *fileUrl = [NSURL fileURLWithPath:tmpPath];
                    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)fileUrl, NULL);
                    if (src) {
                        image = CGImageSourceCreateImageAtIndex(src, 0, NULL);
                        CFRelease(src);
                    }
                }
            }
            [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
        }
    }
    return wm_cgimage_to_rgba(image, out_rgba, out_width, out_height, out_len);
}

void wm_free_bytes(uint8_t *ptr) {
    free(ptr);
}

bool wm_ocr_rgba(
    const uint8_t *rgba,
    uint32_t width,
    uint32_t height,
    WmOcrBox **out_boxes,
    size_t *out_count
) {
    if (!rgba || width == 0 || height == 0 || !out_boxes || !out_count) return false;
    *out_boxes = NULL;
    *out_count = 0;

    @autoreleasepool {
        size_t bytesPerRow = (size_t)width * 4;
        size_t totalBytes = bytesPerRow * (size_t)height;
        CFDataRef data = CFDataCreate(kCFAllocatorDefault, rgba, (CFIndex)totalBytes);
        if (!data) return false;

        CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGImageRef cgImage = CGImageCreate(
            width,
            height,
            8,
            32,
            bytesPerRow,
            cs,
            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big,
            provider,
            NULL,
            false,
            kCGRenderingIntentDefault
        );
        CGColorSpaceRelease(cs);
        CGDataProviderRelease(provider);
        CFRelease(data);

        if (!cgImage) return false;

        VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
        req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        req.usesLanguageCorrection = YES;
        req.recognitionLanguages = @[ @"zh-Hans", @"zh-Hant", @"en-US" ];

        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImage options:@{}];
        NSError *err = nil;
        BOOL ok = [handler performRequests:@[ req ] error:&err];
        CGImageRelease(cgImage);

        if (!ok || err) {
            return false;
        }

        NSArray<VNRecognizedTextObservation *> *results = req.results;
        size_t count = results.count;
        if (count == 0) return true;

        WmOcrBox *boxes = (WmOcrBox *)calloc(count, sizeof(WmOcrBox));
        if (!boxes) return false;

        size_t outIdx = 0;
        for (VNRecognizedTextObservation *obs in results) {
            NSArray<VNRecognizedText *> *top = [obs topCandidates:1];
            if (top.count == 0) continue;
            VNRecognizedText *best = top[0];
            NSString *text = best.string;
            if (!text || text.length == 0) continue;

            CGRect bb = obs.boundingBox;
            double x = bb.origin.x * (double)width;
            double w = bb.size.width * (double)width;
            double h = bb.size.height * (double)height;
            // Vision uses bottom-left normalized origin; flip to top-left
            double y = (1.0 - bb.origin.y - bb.size.height) * (double)height;

            boxes[outIdx].text = wm_strdup_nsstring(text);
            boxes[outIdx].x = x;
            boxes[outIdx].y = y;
            boxes[outIdx].width = w;
            boxes[outIdx].height = h;
            boxes[outIdx].confidence = best.confidence;
            outIdx++;
        }

        if (outIdx == 0) {
            free(boxes);
            *out_boxes = NULL;
            *out_count = 0;
            return true;
        }

        *out_boxes = boxes;
        *out_count = outIdx;
        return true;
    }
}

void wm_free_ocr_boxes(WmOcrBox *boxes, size_t count) {
    if (!boxes) return;
    for (size_t i = 0; i < count; i++) {
        free(boxes[i].text);
    }
    free(boxes);
}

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
) {
    wm_load_private_symbols();

    CGEventType cgType = kCGEventLeftMouseDown;
    CGMouseButton btn = kCGMouseButtonLeft;
    switch (event_type) {
        case 1: cgType = kCGEventLeftMouseDown; btn = kCGMouseButtonLeft; break;
        case 2: cgType = kCGEventLeftMouseUp; btn = kCGMouseButtonLeft; break;
        case 3: cgType = kCGEventRightMouseDown; btn = kCGMouseButtonRight; break;
        case 4: cgType = kCGEventRightMouseUp; btn = kCGMouseButtonRight; break;
        case 5: cgType = kCGEventMouseMoved; btn = kCGMouseButtonLeft; break;
        default: return false;
    }

    CGPoint pt = CGPointMake(screen_x, screen_y);
    CGEventRef ev = CGEventCreateMouseEvent(NULL, cgType, pt, btn);
    if (!ev) return false;

    if (click_count > 0) {
        CGEventSetIntegerValueField(ev, kCGMouseEventClickState, click_count);
    }
    CGEventSetFlags(ev, (CGEventFlags)flags);

    if (routed && pid > 0) {
        if (window_id > 0) {
            CGEventSetIntegerValueField(ev, (CGEventField)51 /* kCGEventTargetUnixProcessID / window */, (int64_t)window_id);
        }
        if (s_set_win_loc) {
            s_set_win_loc(ev, CGPointMake(local_x, local_y));
        }
        CGEventPostToPid((pid_t)pid, ev);
    } else {
        CGEventPost(kCGHIDEventTap, ev);
    }

    CFRelease(ev);
    return true;
}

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
) {
    wm_load_private_symbols();

    CGEventRef ev = CGEventCreateScrollWheelEvent(
        NULL,
        kCGScrollEventUnitPixel,
        2,
        delta_y,
        delta_x
    );
    if (!ev) return false;

    CGEventSetLocation(ev, CGPointMake(screen_x, screen_y));

    if (routed && pid > 0) {
        if (window_id > 0) {
            CGEventSetIntegerValueField(ev, (CGEventField)51, (int64_t)window_id);
        }
        if (s_set_win_loc) {
            s_set_win_loc(ev, CGPointMake(local_x, local_y));
        }
        CGEventPostToPid((pid_t)pid, ev);
    } else {
        CGEventPost(kCGHIDEventTap, ev);
    }

    CFRelease(ev);
    return true;
}

bool wm_post_key_event(
    int32_t pid,
    uint32_t window_id,
    uint16_t keycode,
    bool key_down,
    uint64_t flags,
    bool routed
) {
    if (routed && pid > 0 && window_id > 0 && key_down) {
        wm_post_slps_window_focus(pid, window_id, true);
    }
    CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, key_down);
    if (!ev) return false;
    CGEventSetFlags(ev, (CGEventFlags)flags);

    if (routed && pid > 0) {
        if (window_id > 0) {
            CGEventSetIntegerValueField(ev, (CGEventField)51, (int64_t)window_id);
        }
        CGEventPostToPid((pid_t)pid, ev);
    } else {
        CGEventPost(kCGHIDEventTap, ev);
    }

    CFRelease(ev);
    return true;
}

bool wm_post_unicode_text(int32_t pid, uint32_t window_id, const char *utf8_text, bool routed) {
    if (!utf8_text) return false;
    @autoreleasepool {
        NSString *str = [NSString stringWithUTF8String:utf8_text];
        if (!str) return false;
        if (str.length == 0) return true;

        if (routed && pid > 0 && window_id > 0) {
            wm_post_slps_window_focus(pid, window_id, true);
        }

        NSUInteger len = str.length;
        UniChar *buf = (UniChar *)malloc(len * sizeof(UniChar));
        if (!buf) return false;
        [str getCharacters:buf range:NSMakeRange(0, len)];

        // Post in chunks of up to 16 UTF-16 code units without splitting UTF-16 surrogate pairs
        NSUInteger offset = 0;
        while (offset < len) {
            NSUInteger chunk = (len - offset > 16) ? 16 : (len - offset);
            if (offset + chunk < len) {
                UniChar last = buf[offset + chunk - 1];
                if (last >= 0xD800 && last <= 0xDBFF && chunk > 1) {
                    chunk -= 1;
                }
            }
            CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
            CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
            if (!down || !up) {
                if (down) CFRelease(down);
                if (up) CFRelease(up);
                free(buf);
                return false;
            }
            CGEventSetFlags(down, 0);
            CGEventSetFlags(up, 0);
            CGEventKeyboardSetUnicodeString(down, chunk, buf + offset);
            CGEventKeyboardSetUnicodeString(up, chunk, buf + offset);
            if (routed && pid > 0) {
                if (window_id > 0) {
                    CGEventSetIntegerValueField(down, (CGEventField)51, (int64_t)window_id);
                    CGEventSetIntegerValueField(up, (CGEventField)51, (int64_t)window_id);
                }
                CGEventPostToPid((pid_t)pid, down);
                CGEventPostToPid((pid_t)pid, up);
            } else {
                CGEventPost(kCGHIDEventTap, down);
                CGEventPost(kCGHIDEventTap, up);
            }
            CFRelease(down);
            CFRelease(up);
            offset += chunk;
        }

        free(buf);
        return true;
    }
}

char *wm_clipboard_get_text(void) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSString *str = [pb stringForType:NSPasteboardTypeString];
        return wm_strdup_nsstring(str);
    }
}

bool wm_clipboard_set_text(const char *utf8_text) {
    if (!utf8_text) return false;
    @autoreleasepool {
        NSString *str = [NSString stringWithUTF8String:utf8_text];
        if (!str) return false;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setString:str forType:NSPasteboardTypeString];
    }
}

bool wm_clipboard_set_files(const char *const *paths, size_t count) {
    if (!paths || count == 0) return false;
    @autoreleasepool {
        NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:count];
        for (size_t i = 0; i < count; i++) {
            if (!paths[i]) continue;
            NSString *p = [NSString stringWithUTF8String:paths[i]];
            if (p) {
                [urls addObject:[NSURL fileURLWithPath:p]];
            }
        }
        if (urls.count == 0) return false;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb writeObjects:urls];
    }
}

void *wm_clipboard_snapshot(void) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSMutableArray<NSDictionary<NSPasteboardType, NSData *> *> *saved = [NSMutableArray array];
        for (NSPasteboardItem *item in pb.pasteboardItems) {
            NSMutableDictionary<NSPasteboardType, NSData *> *entry = [NSMutableDictionary dictionary];
            for (NSPasteboardType type in item.types) {
                NSData *data = [item dataForType:type];
                if (data) {
                    entry[type] = [data copy];
                }
            }
            if (entry.count > 0) {
                [saved addObject:entry];
            }
        }
        return (void *)CFBridgingRetain(saved);
    }
}

void wm_clipboard_restore(void *snapshot) {
    if (!snapshot) return;
    @autoreleasepool {
        NSArray<NSDictionary<NSPasteboardType, NSData *> *> *saved = CFBridgingRelease(snapshot);
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        if (!saved || saved.count == 0) return;
        NSMutableArray<NSPasteboardItem *> *items = [NSMutableArray arrayWithCapacity:saved.count];
        for (NSDictionary<NSPasteboardType, NSData *> *entry in saved) {
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            for (NSPasteboardType type in entry) {
                [item setData:entry[type] forType:type];
            }
            [items addObject:item];
        }
        [pb writeObjects:items];
    }
}

void wm_free_string(char *s) {
    free(s);
}

char *wm_ax_get_window_title(int32_t pid, uint32_t window_id) {
    wm_load_private_symbols();
    if (pid <= 0) return NULL;
    if (window_id > 0 && !s_ax_get_window) return NULL;
    @autoreleasepool {
        AXUIElementRef app = AXUIElementCreateApplication((pid_t)pid);
        if (!app) return NULL;

        CFTypeRef windowsRef = NULL;
        AXError err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windowsRef);
        CFRelease(app);
        if (err != kAXErrorSuccess || !windowsRef) return NULL;

        id windowsObj = CFBridgingRelease(windowsRef);
        if (![windowsObj isKindOfClass:[NSArray class]]) return NULL;
        NSArray *windows = (NSArray *)windowsObj;
        char *result = NULL;
        for (id winObj in windows) {
            AXUIElementRef win = (__bridge AXUIElementRef)winObj;
            if (window_id > 0 && s_ax_get_window) {
                uint32_t wid = 0;
                if (s_ax_get_window(win, &wid) != 0 || wid != window_id) {
                    continue;
                }
            }
            CFTypeRef titleRef = NULL;
            if (AXUIElementCopyAttributeValue(win, kAXTitleAttribute, &titleRef) == kAXErrorSuccess && titleRef) {
                id titleObj = CFBridgingRelease(titleRef);
                if ([titleObj isKindOfClass:[NSString class]]) {
                    result = wm_strdup_nsstring((NSString *)titleObj);
                    break;
                }
            }
        }
        return result;
    }
}
