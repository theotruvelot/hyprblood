/* The macOS side of hyprblood: Accessibility for windows, an event tap for keys, and three small
 * overlays (border, help, menu bar). It holds no policy; Blood decides everything.
 * All of it runs on the main thread, except the key tap: that has its own thread, so an app that is
 * slow to answer Accessibility calls never delays typing. */
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDParameter.h>
#import <IOKit/hidsystem/IOHIDEventSystemClient.h>
#import <QuartzCore/QuartzCore.h>
#include <os/lock.h>
#include <pthread.h>
#include <crt_externs.h>
#include <stdatomic.h>
#include <sys/file.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/event.h>
#include "shim.h"

/* Private, but the only way from an Accessibility element to its window number. */
extern AXError _AXUIElementGetWindow(AXUIElementRef el, CGWindowID *out);
/* Private too, and read-only: which Spaces a window is on, and which ones are on screen. */
extern int CGSMainConnectionID(void);
extern CFArrayRef CGSCopySpacesForWindows(int connection, int mask, CFArrayRef windows);
extern CFArrayRef CGSCopyManagedDisplaySpaces(int connection);

#pragma mark - Events

#define QUEUE 256
static HcEvent queue[QUEUE];
static unsigned q_at, q_len;

static void push(uint32_t kind, uint32_t id, double x, double y) {
    bool merges = kind == HC_SYNC || kind == HC_FOCUS || kind == HC_MOUSE || kind == HC_DISPLAYS || kind == HC_SETTLE;
    if (merges) {
        for (unsigned i = 0; i < q_len; i++) {
            HcEvent *e = &queue[(q_at + i) % QUEUE];
            if (e->kind == kind) { e->id |= id; e->x = x; e->y = y; return; }
        }
    }
    if (q_len == QUEUE) return;
    queue[(q_at + q_len++) % QUEUE] = (HcEvent){kind, id, x, y};
    /* Wakes `hc_next`, which only returns between AppKit events. */
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                       timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}

void hc_next(HcEvent *out) {
    while (q_len == 0) {
        @autoreleasepool {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture inMode:NSDefaultRunLoopMode dequeue:YES];
            if (e) [NSApp sendEvent:e];
        }
    }
    *out = queue[q_at];
    q_at = (q_at + 1) % QUEUE;
    q_len--;
}

uint64_t hc_now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }

/* Only the last call counts, so this waits for things to calm down. */
void hc_settle_after(uint32_t ms) {
    static unsigned last;
    unsigned mine = ++last;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * 1000000), dispatch_get_main_queue(), ^{
        if (mine == last) push(HC_SETTLE, 0, 0, 0);
    });
}

static double main_height(void) { return NSScreen.screens.count ? NSScreen.screens[0].frame.size.height : 0; }

static CGPoint mouse(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = e ? CGEventGetLocation(e) : CGPointZero;
    if (e) CFRelease(e);
    return p;
}

static uint64_t copy_text(NSString *s, uint8_t *out, size_t cap) {
    if (!s) return 0;
    NSUInteger used = 0;
    /* Stops at a whole character when the buffer is short. */
    [s getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:NSMakeRange(0, s.length) remainingRange:NULL];
    return used;
}

static NSString *text(const uint8_t *s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @"";
}

#pragma mark - Windows

@interface HcWin : NSObject {
@public
    AXUIElementRef el;
    CGWindowID wid, was;
    CGRect frame, home;
    uint32_t flags;
    bool parked;
    bool away;   /* minimized, hidden with its app, or in native full screen */
    bool seen;   /* whether it was on screen at the last look */
}
@end
@implementation HcWin
- (void)dealloc { if (el) CFRelease(el); }
@end

@interface HcApp : NSObject {
@public
    pid_t pid;
    NSRunningApplication *app;
    AXUIElementRef el;
    AXObserverRef obs;
    NSMutableDictionary<NSNumber *, HcWin *> *wins;
    bool dirty, observed;
    int tries;
}
@end
@implementation HcApp
- (void)dealloc {
    if (obs) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopDefaultMode);
        CFRelease(obs);
    }
    if (el) CFRelease(el);
}
@end

static NSMutableDictionary<NSNumber *, HcApp *> *apps;
static NSMutableArray<HcWin *> *listed;
static CGWindowID dragged;
static bool watch_mouse;

static CFTypeRef attr(AXUIElementRef el, CFStringRef name) {
    CFTypeRef v = NULL;
    return AXUIElementCopyAttributeValue(el, name, &v) == kAXErrorSuccess ? v : NULL;
}

static bool attr_true(AXUIElementRef el, CFStringRef name) {
    CFTypeRef v = attr(el, name);
    bool yes = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue(v);
    if (v) CFRelease(v);
    return yes;
}

static NSString *attr_text(AXUIElementRef el, CFStringRef name) {
    CFTypeRef v = attr(el, name);
    if (v && CFGetTypeID(v) == CFStringGetTypeID()) return CFBridgingRelease(v);
    if (v) CFRelease(v);
    return nil;
}

static bool read_frame(AXUIElementRef el, CGRect *out) {
    CFTypeRef p = attr(el, kAXPositionAttribute), s = attr(el, kAXSizeAttribute);
    CGRect r = CGRectZero;
    bool ok = p && s && AXValueGetValue(p, kAXValueTypeCGPoint, &r.origin) && AXValueGetValue(s, kAXValueTypeCGSize, &r.size);
    if (p) CFRelease(p);
    if (s) CFRelease(s);
    if (ok) *out = r;
    return ok;
}

static HcWin *find(CGWindowID wid) {
    for (HcApp *a in apps.allValues) {
        HcWin *w = a->wins[@(wid)];
        if (w) return w;
    }
    return nil;
}

static HcApp *owner(HcWin *w) {
    for (HcApp *a in apps.allValues) if (a->wins[@(w->wid)] == w) return a;
    return nil;
}

static void on_ax(AXObserverRef obs, AXUIElementRef el, CFStringRef name, void *ctx) {
    HcApp *a = apps[@((pid_t)(intptr_t)ctx)];
    if (!a) return;
    if (CFEqual(name, kAXMovedNotification) || CFEqual(name, kAXResizedNotification)) {
        /* Our own moves report here too; only the mouse is news. */
        CGWindowID wid = 0;
        if (!CGEventSourceButtonState(kCGEventSourceStateHIDSystemState, kCGMouseButtonLeft)) return;
        if (_AXUIElementGetWindow(el, &wid) != kAXErrorSuccess || !a->wins[@(wid)]) return;
        if (dragged != wid) push(HC_DRAG, wid, 0, 0);
        dragged = wid;
        return;
    }
    a->dirty = true;
    push(HC_SYNC, 0, 0, 0);
    if (CFEqual(name, kAXFocusedWindowChangedNotification)) push(HC_FOCUS, 0, 0, 0);
}

static void observe(HcApp *a) {
    if (a->observed) return;
    if (!a->obs) {
        if (AXObserverCreate(a->pid, on_ax, &a->obs) != kAXErrorSuccess) { a->obs = NULL; return; }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(a->obs), kCFRunLoopDefaultMode);
    }
    CFStringRef names[] = {kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXWindowMiniaturizedNotification,
                           kAXWindowDeminiaturizedNotification, kAXMovedNotification, kAXResizedNotification};
    bool all = true;
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
        AXError e = AXObserverAddNotification(a->obs, a->el, names[i], (void *)(intptr_t)a->pid);
        if (e == kAXErrorCannotComplete) all = false; /* still launching */
    }
    a->observed = all;
}

static void add_app(NSRunningApplication *ra) {
    pid_t pid = ra.processIdentifier;
    if (pid <= 0 || pid == getpid() || ra.activationPolicy != NSApplicationActivationPolicyRegular || apps[@(pid)]) return;
    HcApp *a = [HcApp new];
    a->pid = pid;
    a->app = ra;
    a->el = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(a->el, 0.4f);
    a->wins = [NSMutableDictionary new];
    a->dirty = true;
    apps[@(pid)] = a;
    push(HC_SYNC, 0, 0, 0);
}

static void retry(HcApp *a) {
    if (a->tries++ > 25) return;
    pid_t pid = a->pid;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        HcApp *b = apps[@(pid)];
        if (b) { b->dirty = true; push(HC_SYNC, 0, 0, 0); }
    });
}

static bool same_frame(CGRect a, CGRect b) {
    return fabs(a.origin.x - b.origin.x) < 2 && fabs(a.origin.y - b.origin.y) < 2 && fabs(a.size.width - b.size.width) < 2 && fabs(a.size.height - b.size.height) < 2;
}

/* Whether a window sits among normal ones. Many apps keep small hidden panels on higher layers that
 * Accessibility reports as dialogs. */
static bool on_normal_layer(CGWindowID wid) {
    NSArray *info = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
    for (NSDictionary *d in info)
        if ([d[(__bridge NSString *)kCGWindowNumber] unsignedIntValue] == wid) return [d[(__bridge NSString *)kCGWindowLayer] intValue] == 0;
    return true;
}

/* Reads an app's windows again. Accessibility leaves out windows on other Spaces, so one that is
 * missing stays known for as long as its element answers. */
static void refresh(HcApp *a) {
    a->dirty = false;
    observe(a);
    CFTypeRef list = NULL;
    AXError err = AXUIElementCopyAttributeValue(a->el, kAXWindowsAttribute, &list);
    if (err != kAXErrorSuccess || !list || CFGetTypeID(list) != CFArrayGetTypeID()) {
        if (list) CFRelease(list);
        if (err == kAXErrorCannotComplete) retry(a);
        return;
    }
    if (a->observed) a->tries = 0; else retry(a);
    NSMutableSet<NSNumber *> *here = [NSMutableSet new];
    NSMutableArray<HcWin *> *fresh = [NSMutableArray new];
    for (id item in (__bridge NSArray *)list) {
        AXUIElementRef el = (__bridge AXUIElementRef)item;
        CGWindowID wid = 0;
        if (_AXUIElementGetWindow(el, &wid) != kAXErrorSuccess || !wid) continue;
        [here addObject:@(wid)];
        if (a->wins[@(wid)]) continue;
        NSString *role = attr_text(el, kAXRoleAttribute), *sub = attr_text(el, kAXSubroleAttribute);
        bool standard = [sub isEqual:(__bridge NSString *)kAXStandardWindowSubrole];
        bool dialog = [sub isEqual:(__bridge NSString *)kAXDialogSubrole];
        if (![role isEqual:(__bridge NSString *)kAXWindowRole] || !(standard || dialog) || !on_normal_layer(wid)) continue;
        HcWin *w = [HcWin new];
        w->el = (AXUIElementRef)CFRetain(el);
        w->wid = wid;
        if (!read_frame(el, &w->frame) || w->frame.size.width < 100 || w->frame.size.height < 60) continue;
        w->home = w->frame;
        Boolean sizable = false;
        AXUIElementIsAttributeSettable(el, kAXSizeAttribute, &sizable);
        if (dialog || !sizable) w->flags |= HC_FLOAT;
        [fresh addObject:w];
    }
    CFRelease(list);
    for (NSNumber *k in a->wins.allKeys) {
        if ([here containsObject:k]) continue;
        HcWin *old = a->wins[k];
        /* A native tab is a window of its own, and only the front one is listed: when one leaves as
         * another takes its exact place, the newcomer inherits its tile. */
        bool tab = false;
        for (HcWin *w in fresh) {
            if (!w->was && same_frame(w->frame, old->frame)) { w->was = old->wid; w->home = old->home; w->parked = old->parked; tab = true; break; }
        }
        CFTypeRef role = NULL;
        AXError e = AXUIElementCopyAttributeValue(old->el, kAXRoleAttribute, &role);
        if (role) CFRelease(role);
        if (tab || e == kAXErrorInvalidUIElement) [a->wins removeObjectForKey:k];
    }
    for (HcWin *w in fresh) {
        a->wins[@(w->wid)] = w;
        if (a->obs) AXObserverAddNotification(a->obs, w->el, kAXUIElementDestroyedNotification, (void *)(intptr_t)a->pid);
    }
    for (HcWin *w in a->wins.allValues) {
        if (![here containsObject:@(w->wid)]) continue;
        bool away = a->app.hidden || attr_true(w->el, kAXMinimizedAttribute) || attr_true(w->el, CFSTR("AXFullScreen"));
        w->away = away;
    }
}

static NSSet<NSNumber *> *on_screen(void) {
    NSMutableSet *s = [NSMutableSet new];
    NSArray *info = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    for (NSDictionary *d in info) [s addObject:d[(__bridge NSString *)kCGWindowNumber]];
    return s;
}

static NSSet<NSNumber *> *spaces_on_screen(void) {
    NSMutableSet *s = [NSMutableSet new];
    NSArray *displays = CFBridgingRelease(CGSCopyManagedDisplaySpaces(CGSMainConnectionID()));
    for (NSDictionary *d in displays) {
        id n = d[@"Current Space"][@"id64"] ?: d[@"Current Space"][@"ManagedSpaceID"];
        if (n) [s addObject:n];
    }
    return s;
}

/* Whether an off-screen window was closed or hidden, and isn't just on a Space that isn't showing.
 * Many apps only hide a window on Command-W, and its Accessibility element goes on answering. */
bool hc_gone(CGWindowID wid) {
    NSArray *on = CFBridgingRelease(CGSCopySpacesForWindows(CGSMainConnectionID(), 7, (__bridge CFArrayRef) @[@(wid)]));
    return on.count == 0 || [[NSSet setWithArray:on] intersectsSet:spaces_on_screen()];
}

/* While the Mac is locked, asleep or used by someone else, what's on screen says nothing about which
 * windows are open. */
static bool blind(void) {
    NSDictionary *s = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return !s || [s[@"CGSSessionScreenIsLocked"] boolValue] || ![s[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue] || CGDisplayIsAsleep(CGMainDisplayID());
}

/* macOS doesn't always tell when a window hides or shows again, so this looks a few times a second. */
static void look(void) {
    @autoreleasepool {
        if (blind()) return;
        NSSet<NSNumber *> *on = on_screen();
        for (HcApp *a in apps.allValues) for (HcWin *w in a->wins.allValues) {
            if (w->seen == [on containsObject:@(w->wid)]) continue;
            a->dirty = true;
            push(HC_SYNC, 0, 0, 0);
        }
    }
}

uint64_t hc_sync(bool front_first) {
    @autoreleasepool {
        [listed removeAllObjects];
        NSMutableArray<HcApp *> *live = [NSMutableArray new];
        for (NSNumber *pid in [apps.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            HcApp *a = apps[pid];
            if (a->app.terminated) { [apps removeObjectForKey:pid]; continue; }
            if (a->dirty) refresh(a);
            [live addObject:a];
        }
        NSSet<NSNumber *> *on = blind() ? nil : on_screen();
        for (HcApp *a in live) {
            NSArray *ids = [a->wins.allKeys sortedArrayUsingSelector:@selector(compare:)];
            for (NSNumber *k in ids) {
                HcWin *w = a->wins[k];
                [listed addObject:w];
                if (!on) continue;
                w->seen = [on containsObject:k];
                bool out = w->away || (!w->seen && hc_gone(w->wid));
                w->flags = (w->flags & ~HC_UNMANAGED) | (out ? HC_UNMANAGED : 0);
            }
        }
        if (front_first) {
            NSMutableDictionary<NSNumber *, NSNumber *> *depth = [NSMutableDictionary new];
            NSArray *info = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
            for (NSDictionary *d in info) depth[d[(__bridge NSString *)kCGWindowNumber]] = @(depth.count);
            [listed sortWithOptions:NSSortStable usingComparator:^(HcWin *a, HcWin *b) {
                return [depth[@(a->wid)] ?: @(INT_MAX) compare:depth[@(b->wid)] ?: @(INT_MAX)];
            }];
        }
        return listed.count;
    }
}

void hc_window(uint64_t i, HcWindow *out) {
    if (i >= listed.count) { *out = (HcWindow){0}; return; }
    HcWin *w = listed[i];
    *out = (HcWindow){w->wid, w->flags, w->was, 0, w->frame.origin.x, w->frame.origin.y, w->frame.size.width, w->frame.size.height};
    w->was = 0;
}

/* what: 0 the app's name, 1 its bundle id, 2 the window's title. */
uint64_t hc_window_text(uint32_t wid, uint32_t what, uint8_t *out, size_t cap) {
    @autoreleasepool {
        HcWin *w = find(wid);
        HcApp *a = w ? owner(w) : nil;
        if (!a) return 0;
        return copy_text(what == 0 ? a->app.localizedName : what == 1 ? a->app.bundleIdentifier : attr_text(w->el, kAXTitleAttribute), out, cap);
    }
}

bool hc_frame(uint32_t wid, HcWindow *out) {
    HcWin *w = find(wid);
    if (!w || !read_frame(w->el, &w->frame)) return false;
    *out = (HcWindow){w->wid, w->flags, 0, 0, w->frame.origin.x, w->frame.origin.y, w->frame.size.width, w->frame.size.height};
    return true;
}

static void set_point(AXUIElementRef el, CGPoint p) {
    AXValueRef v = AXValueCreate(kAXValueTypeCGPoint, &p);
    AXUIElementSetAttributeValue(el, kAXPositionAttribute, v);
    CFRelease(v);
}

static void set_size(AXUIElementRef el, CGSize s) {
    AXValueRef v = AXValueCreate(kAXValueTypeCGSize, &s);
    AXUIElementSetAttributeValue(el, kAXSizeAttribute, v);
    CFRelease(v);
}

void hc_place(uint32_t wid, double x, double y, double width, double height, bool parked) {
    HcWin *w = find(wid);
    HcApp *a = w ? owner(w) : nil;
    if (!a) return;
    if (parked) {
        set_point(w->el, CGPointMake(x, y));
        w->parked = true;
        w->frame.origin = CGPointMake(x, y);
        return;
    }
    /* Some apps animate or refuse moves while this is on. */
    CFStringRef enhanced = CFSTR("AXEnhancedUserInterface");
    bool was = attr_true(a->el, enhanced);
    if (was) AXUIElementSetAttributeValue(a->el, enhanced, kCFBooleanFalse);
    CGRect r = CGRectMake(x, y, width, height);
    /* Size first, since macOS keeps a window from growing past the display it is on; then again,
     * since it may have been cut to the display it came from. */
    set_size(w->el, r.size);
    set_point(w->el, r.origin);
    set_size(w->el, r.size);
    if (was) AXUIElementSetAttributeValue(a->el, enhanced, kCFBooleanTrue);
    w->parked = false;
    w->home = r;
    if (!read_frame(w->el, &w->frame)) w->frame = r;
}

void hc_focus(uint32_t wid) {
    HcWin *w = find(wid);
    HcApp *a = w ? owner(w) : nil;
    if (!a) return;
    AXUIElementSetAttributeValue(w->el, kAXMainAttribute, kCFBooleanTrue);
    AXUIElementPerformAction(w->el, kAXRaiseAction);
    if (!a->app.active) {
        /* macOS may ignore an activation asked for by a background app, but not this. */
        AXUIElementSetAttributeValue(a->el, kAXFrontmostAttribute, kCFBooleanTrue);
        [a->app activateWithOptions:0];
    }
}

/* Takes the keyboard away from every window, for an empty workspace: otherwise typing would go to
 * a parked one. */
void hc_focus_none(void) { [NSApp activateIgnoringOtherApps:YES]; }

void hc_raise(uint32_t wid) {
    HcWin *w = find(wid);
    if (w) AXUIElementPerformAction(w->el, kAXRaiseAction);
}

uint32_t hc_focused(void) {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    HcApp *a = front ? apps[@(front.processIdentifier)] : nil;
    if (!a) return 0;
    CFTypeRef el = attr(a->el, kAXFocusedWindowAttribute);
    CGWindowID wid = 0;
    if (el) { _AXUIElementGetWindow((AXUIElementRef)el, &wid); CFRelease(el); }
    return wid;
}

void hc_close(uint32_t wid) {
    HcWin *w = find(wid);
    CFTypeRef b = w ? attr(w->el, kAXCloseButtonAttribute) : NULL;
    if (b) { AXUIElementPerformAction((AXUIElementRef)b, kAXPressAction); CFRelease(b); }
}

#pragma mark - Displays

uint64_t hc_displays(void) { return NSScreen.screens.count; }

/* A number that a display keeps after a restart, which its CGDirectDisplayID may not. */
static uint32_t lasting_id(CGDirectDisplayID d) {
    CFUUIDRef u = CGDisplayCreateUUIDFromDisplayID(d);
    if (!u) return d;
    CFUUIDBytes b = CFUUIDGetUUIDBytes(u);
    CFRelease(u);
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < sizeof b; i++) h = (h ^ ((const uint8_t *)&b)[i]) * 16777619u;
    return h ? h : d;
}

void hc_display(uint64_t i, HcDisplay *out) {
    NSArray<NSScreen *> *all = NSScreen.screens;
    if (i >= all.count) { *out = (HcDisplay){0}; return; }
    NSRect f = all[i].frame, v = all[i].visibleFrame;
    double h = main_height();
    *out = (HcDisplay){lasting_id([all[i].deviceDescription[@"NSScreenNumber"] unsignedIntValue]), 0,
                       f.origin.x, h - NSMaxY(f), f.size.width, f.size.height,
                       v.origin.x, h - NSMaxY(v), v.size.width, v.size.height};
}

#pragma mark - Keys

typedef struct { uint16_t code; uint8_t mods; bool repeats; } Key;
static os_unfair_lock keys_lock = OS_UNFAIR_LOCK_INIT;
static Key keys[512];
static unsigned n_keys;
static _Atomic bool caps_hypr, double_tap;
static CFMachPortRef tap;

enum { K_SHIFT = 1, K_CTRL = 2, K_ALT = 4, K_CMD = 8, K_HYPR = 16, F18 = 79 };

static void toggle_caps(void) {
    io_connect_t c = 0;
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass));
    if (!s) return;
    if (IOServiceOpen(s, mach_task_self(), kIOHIDParamConnectType, &c) == KERN_SUCCESS) {
        bool on = false;
        IOHIDGetModifierLockState(c, kIOHIDCapsLockState, &on);
        IOHIDSetModifierLockState(c, kIOHIDCapsLockState, !on);
        IOServiceClose(c);
    }
    IOObjectRelease(s);
}

/* On the tap's thread. Must stay quick: every key on the Mac goes through here. */
static CGEventRef on_key(CGEventTapProxy proxy, CGEventType type, CGEventRef ev, void *ctx) {
    static bool hypr, used, eaten[128];
    static uint64_t down_at, tapped_at;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        hypr = false; /* its release may have gone by unseen */
        CGEventTapEnable(tap, true);
        return ev;
    }
    int64_t code = CGEventGetIntegerValueField(ev, kCGKeyboardEventKeycode);
    bool again = CGEventGetIntegerValueField(ev, kCGKeyboardEventAutorepeat) != 0;
    if (code == F18 && caps_hypr) {
        uint64_t now = hc_now_ms();
        if (type == kCGEventKeyDown && !again) {
            hypr = true;
            used = false;
            down_at = now;
        } else if (type == kCGEventKeyUp) {
            hypr = false;
            bool tapped = !used && now - down_at < 250;
            if (tapped && double_tap && now - tapped_at < 400) { toggle_caps(); tapped_at = 0; }
            else tapped_at = tapped ? now : 0;
        }
        return NULL;
    }
    if (code < 0 || code > 127) return ev;
    if (type == kCGEventKeyUp) {
        bool mine = eaten[code];
        eaten[code] = false;
        return mine ? NULL : ev;
    }
    if (type != kCGEventKeyDown) return ev;
    CGEventFlags f = CGEventGetFlags(ev);
    uint8_t mods = (f & kCGEventFlagMaskShift ? K_SHIFT : 0) | (f & kCGEventFlagMaskControl ? K_CTRL : 0) |
                   (f & kCGEventFlagMaskAlternate ? K_ALT : 0) | (f & kCGEventFlagMaskCommand ? K_CMD : 0) | (hypr ? K_HYPR : 0);
    int hit = -1;
    bool repeats = false;
    os_unfair_lock_lock(&keys_lock);
    for (unsigned i = 0; i < n_keys; i++) if (keys[i].code == code && keys[i].mods == mods) { hit = (int)i; repeats = keys[i].repeats; break; }
    os_unfair_lock_unlock(&keys_lock);
    if (hypr) used = true;
    if (hit < 0 && !hypr) return ev;
    if (hit >= 0 && (!again || repeats)) dispatch_async(dispatch_get_main_queue(), ^{ push(HC_KEY, (uint32_t)hit, 0, 0); });
    eaten[code] = true;
    return NULL; /* with Hypr held, a key without a bind types nothing */
}

static void *key_thread(void *port) {
    pthread_setname_np("hyprblood keys");
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, port, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
    CGEventTapEnable(port, true);
    CFRunLoopRun();
    return NULL;
}

bool hc_keys_start(void) {
    if (tap) return true;
    CGEventMask m = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, m, on_key, NULL);
    if (!tap) return false;
    pthread_t t;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_set_qos_class_np(&at, QOS_CLASS_USER_INTERACTIVE, 0);
    return pthread_create(&t, &at, key_thread, tap) == 0;
}

/* `packed`: for each bind, `code | mods << 16 | repeats << 24`; a code of 0xffff never matches. */
void hc_keys_set(const uint32_t *packed, size_t n, bool with_double_tap) {
    os_unfair_lock_lock(&keys_lock);
    n_keys = n < 512 ? (unsigned)n : 512;
    for (unsigned i = 0; i < n_keys; i++) keys[i] = (Key){packed[i] & 0xffff, packed[i] >> 16 & 0xff, packed[i] >> 24 & 1};
    os_unfair_lock_unlock(&keys_lock);
    double_tap = with_double_tap;
}

/* The key code for a name such as `left`, or for the key that types a character on the current
 * layout, first alone and then with Shift: on AZERTY `1` is found that way. 0xffff if there is none. */
uint32_t hc_key_code(const uint8_t *name, size_t len) {
    @autoreleasepool {
        NSString *s = text(name, len).lowercaseString;
        static NSDictionary *named;
        if (!named) named = @{@"return": @36, @"enter": @36, @"kp_enter": @76, @"tab": @48, @"space": @49, @"escape": @53, @"esc": @53,
            @"backspace": @51, @"delete": @117, @"left": @123, @"right": @124, @"down": @125, @"up": @126, @"home": @115, @"end": @119,
            @"pageup": @116, @"pagedown": @121, @"f1": @122, @"f2": @120, @"f3": @99, @"f4": @118, @"f5": @96, @"f6": @97, @"f7": @98,
            @"f8": @100, @"f9": @101, @"f10": @109, @"f11": @103, @"f12": @111};
        if (named[s]) return [named[s] unsignedIntValue];
        if ([s hasPrefix:@"code:"]) { int c = [s substringFromIndex:5].intValue; return c >= 0 && c < 128 ? (uint32_t)c : 0xffff; }
        NSDictionary *chars = @{@"comma": @",", @"period": @".", @"minus": @"-", @"equal": @"=", @"slash": @"/"};
        s = chars[s] ?: s;
        TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
        CFDataRef data = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
        uint32_t found = 0xffff;
        for (int shift = 0; data && shift < 2 && found == 0xffff; shift++) {
            for (uint16_t code = 0; code <= 50; code++) { /* 65 and up is the keypad */
                UInt32 dead = 0;
                UniChar out[4];
                UniCharCount n = 0;
                UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(data), code, kUCKeyActionDown, shift ? shiftKey >> 8 : 0,
                               LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, out);
                if (n && [[NSString stringWithCharacters:out length:n].lowercaseString isEqual:s]) { found = code; break; }
            }
        }
        if (src) CFRelease(src);
        return found;
    }
}

#pragma mark - Caps Lock

static const uint64_t CAPS_USAGE = 0x700000039, F18_USAGE = 0x70000006D;

/* Maps Caps Lock to F18 as `hidutil` does, or undoes that. Other mappings stay. A restart of the
 * Mac undoes it too. */
bool hc_caps(bool on) {
    @autoreleasepool {
        IOHIDEventSystemClientRef c = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault);
        if (!c) return false;
        id now = CFBridgingRelease(IOHIDEventSystemClientCopyProperty(c, CFSTR(kIOHIDUserKeyUsageMapKey)));
        NSMutableArray *next = [NSMutableArray new];
        for (NSDictionary *m in [now isKindOfClass:NSArray.class] ? now : @[]) {
            uint64_t from = [m[@kIOHIDKeyboardModifierMappingSrcKey] unsignedLongLongValue], to = [m[@kIOHIDKeyboardModifierMappingDstKey] unsignedLongLongValue];
            if (from == CAPS_USAGE && (on || to == F18_USAGE)) continue;
            [next addObject:m];
        }
        if (on) [next addObject:@{@kIOHIDKeyboardModifierMappingSrcKey: @(CAPS_USAGE), @kIOHIDKeyboardModifierMappingDstKey: @(F18_USAGE)}];
        bool ok = IOHIDEventSystemClientSetProperty(c, CFSTR(kIOHIDUserKeyUsageMapKey), (__bridge CFArrayRef)next);
        CFRelease(c);
        caps_hypr = on && ok;
        return ok;
    }
}

#pragma mark - Overlays

static NSWindow *overlay(NSWindowLevel level) {
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 10, 10) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    w.opaque = NO;
    w.backgroundColor = NSColor.clearColor;
    w.hasShadow = NO;
    w.ignoresMouseEvents = YES;
    w.releasedWhenClosed = NO;
    w.level = level;
    w.animationBehavior = NSWindowAnimationBehaviorNone;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenNone;
    return w;
}

static NSColor *rgba(uint32_t c) {
    return [NSColor colorWithSRGBRed:(c >> 24) / 255.0 green:(c >> 16 & 255) / 255.0 blue:(c >> 8 & 255) / 255.0 alpha:(c & 255) / 255.0];
}

/* Draws the border just outside a rectangle; a width of 0 hides it. */
void hc_border(double x, double y, double w, double h, double thick, double radius, uint32_t a, uint32_t b) {
    @autoreleasepool {
        static NSWindow *win;
        static CAGradientLayer *grad;
        static CAShapeLayer *line;
        if (w <= 0 || thick <= 0) { [win orderOut:nil]; return; }
        if (!win) {
            win = overlay(NSFloatingWindowLevel);
            win.contentView.wantsLayer = YES;
            grad = [CAGradientLayer layer];
            grad.startPoint = CGPointMake(0, 1);
            grad.endPoint = CGPointMake(1, 0);
            line = [CAShapeLayer layer];
            line.fillColor = nil;
            line.strokeColor = NSColor.blackColor.CGColor;
            grad.mask = line;
            [win.contentView.layer addSublayer:grad];
        }
        NSRect r = NSMakeRect(x - thick, main_height() - y - h - thick, w + thick * 2, h + thick * 2);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [win setFrame:r display:NO];
        grad.frame = line.frame = CGRectMake(0, 0, r.size.width, r.size.height);
        grad.colors = @[(id)rgba(a).CGColor, (id)rgba(b).CGColor];
        line.lineWidth = thick;
        double round = MIN(radius + thick / 2, MIN(w, h) / 2);
        CGPathRef path = CGPathCreateWithRoundedRect(CGRectInset(line.frame, thick / 2, thick / 2), round, round, NULL);
        line.path = path;
        CGPathRelease(path);
        [CATransaction commit];
        [win orderFrontRegardless];
    }
}

static NSWindow *help;

/* Shows lines of `keys<tab>meaning` in the middle of a display, or hides them. */
void hc_help(const uint8_t *s, size_t n, double cx, double cy) {
    @autoreleasepool {
        if (help.visible || n == 0) { [help orderOut:nil]; return; }
        NSArray<NSString *> *lines = [text(s, n) componentsSeparatedByString:@"\n"];
        if (!help) help = overlay(NSStatusWindowLevel);
        NSUInteger cols = 3, per = (lines.count + cols - 1) / cols;
        double col = 330, row = 22, pad = 28;
        NSVisualEffectView *v = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, col * cols + pad * 2, row * per + pad * 2)];
        v.material = NSVisualEffectMaterialHUDWindow;
        v.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        v.state = NSVisualEffectStateActive;
        v.wantsLayer = YES;
        v.layer.cornerRadius = 20;
        v.layer.masksToBounds = YES;
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSArray<NSString *> *p = [lines[i] componentsSeparatedByString:@"\t"];
            double x = pad + col * (i / per), y = v.frame.size.height - pad - row * (i % per + 1);
            NSTextField *k = [NSTextField labelWithString:p[0]], *m = [NSTextField labelWithString:p.count > 1 ? p[1] : @""];
            k.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightSemibold];
            m.font = [NSFont systemFontOfSize:12];
            m.textColor = NSColor.secondaryLabelColor;
            m.lineBreakMode = NSLineBreakByTruncatingTail;
            k.frame = NSMakeRect(x, y, 105, 18);
            m.frame = NSMakeRect(x + 110, y, col - 125, 18);
            [v addSubview:k];
            [v addSubview:m];
        }
        NSSize z = v.frame.size; /* before the window makes the view its own size */
        [help setFrame:NSMakeRect(cx - z.width / 2, main_height() - cy - z.height / 2, z.width, z.height) display:NO];
        help.contentView = v;
        [help orderFrontRegardless];
    }
}

@interface HcButton : NSButton
@end
@implementation HcButton
/* Its window never has the keyboard, so the first click has to count. */
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
@end

@interface HcMenu : NSObject
@end
@implementation HcMenu
- (void)reload { push(HC_RELOAD, 0, 0, 0); }
- (void)quit { push(HC_QUIT, 0, 0, 0); }
- (void)tour { push(HC_TOUR, 0, 0, 0); }
- (void)endTour { push(HC_TOUR_END, 0, 0, 0); }
- (void)settings {
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:[@"~/.config/hyprblood/hyprblood.conf" stringByExpandingTildeInPath]]];
}
@end

/* The menu bar item; no text removes it. */
void hc_status(const uint8_t *s, size_t n) {
    @autoreleasepool {
        static NSStatusItem *item;
        static HcMenu *target;
        if (n == 0) { if (item) [NSStatusBar.systemStatusBar removeStatusItem:item]; item = nil; return; }
        if (!item) {
            target = [HcMenu new];
            item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
            item.button.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
            NSMenu *m = [NSMenu new];
            [m addItemWithTitle:@"Revoir le tutoriel" action:@selector(tour) keyEquivalent:@""].target = target;
            [m addItem:NSMenuItem.separatorItem];
            [m addItemWithTitle:@"Ouvrir les réglages" action:@selector(settings) keyEquivalent:@""].target = target;
            [m addItemWithTitle:@"Recharger les réglages" action:@selector(reload) keyEquivalent:@""].target = target;
            [m addItem:NSMenuItem.separatorItem];
            [m addItemWithTitle:@"Quitter hyprblood" action:@selector(quit) keyEquivalent:@""].target = target;
            item.menu = m;
        }
        NSString *t = text(s, n);
        if (![item.button.title isEqual:t]) item.button.title = t;
    }
}

#pragma mark - Welcome

bool hc_trusted(bool ask);

static NSTextField *label(NSString *s, double size, NSFontWeight weight, NSColor *color, double width) {
    NSTextField *t = [NSTextField wrappingLabelWithString:s];
    t.font = [NSFont systemFontOfSize:size weight:weight];
    t.textColor = color;
    t.selectable = NO;
    t.preferredMaxLayoutWidth = width;
    return t;
}

static NSStackView *stack(NSUserInterfaceLayoutOrientation way, double spacing, NSArray<NSView *> *views) {
    NSStackView *s = [NSStackView stackViewWithViews:views];
    s.orientation = way;
    s.spacing = spacing;
    s.alignment = way == NSUserInterfaceLayoutOrientationVertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
    return s;
}

/* A key as it looks on a keyboard. */
static NSView *keycap(NSString *s) {
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    NSBox *b = [NSBox new];
    b.boxType = NSBoxCustom;
    b.titlePosition = NSNoTitle;
    b.cornerRadius = 7;
    b.borderColor = NSColor.tertiaryLabelColor;
    b.fillColor = [NSColor.labelColor colorWithAlphaComponent:0.08];
    NSView *v = [NSView new];
    for (NSView *part in @[b, t]) {
        double x = part == t ? 11 : 0, y = part == t ? 5 : 0;
        part.translatesAutoresizingMaskIntoConstraints = NO;
        [v addSubview:part];
        [NSLayoutConstraint activateConstraints:@[
            [part.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:x], [part.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-x],
            [part.topAnchor constraintEqualToAnchor:v.topAnchor constant:y], [part.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-y],
        ]];
    }
    return v;
}

/* Shows a card of the tutorial, its bottom middle at a point; no text hides it. The lines are the
 * title, the text, the keys with tabs between them, the card's number, how many, and the button. */
void hc_card(const uint8_t *s, size_t n, double cx, double bottom) {
    @autoreleasepool {
        static NSPanel *win;
        static HcMenu *target;
        NSArray<NSString *> *p = [text(s, n) componentsSeparatedByString:@"\n"];
        if (p.count < 6) { [win orderOut:nil]; return; }
        if (!win) {
            target = [HcMenu new];
            win = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 10, 10) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
            win.opaque = NO;
            win.backgroundColor = NSColor.clearColor;
            win.hasShadow = YES;
            win.releasedWhenClosed = NO;
            win.hidesOnDeactivate = NO;
            win.level = NSStatusWindowLevel;
            win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
        }
        double width = 460;
        NSStackView *dots = stack(NSUserInterfaceLayoutOrientationHorizontal, 6, @[]);
        for (int i = 0; i < p[4].intValue; i++) {
            NSBox *d = [NSBox new];
            d.boxType = NSBoxCustom;
            d.titlePosition = NSNoTitle;
            d.borderWidth = 0;
            d.cornerRadius = 3;
            d.fillColor = i < p[3].intValue ? NSColor.systemGreenColor : i == p[3].intValue ? NSColor.labelColor : NSColor.quaternaryLabelColor;
            [d.widthAnchor constraintEqualToConstant:i == p[3].intValue ? 22 : 6].active = YES;
            [d.heightAnchor constraintEqualToConstant:6].active = YES;
            [dots addArrangedSubview:d];
        }
        NSStackView *keys_row = stack(NSUserInterfaceLayoutOrientationHorizontal, 8, @[]);
        if (p[2].length) for (NSString *k in [p[2] componentsSeparatedByString:@"\t"]) {
            if (keys_row.arrangedSubviews.count) [keys_row addArrangedSubview:label(@"+", 14, NSFontWeightRegular, NSColor.secondaryLabelColor, 20)];
            [keys_row addArrangedSubview:keycap(k)];
        }
        bool last = p[3].intValue >= p[4].intValue;
        HcButton *b = [HcButton buttonWithTitle:p[5] target:target action:@selector(endTour)];
        b.controlSize = NSControlSizeLarge;
        if (last) { b.bezelColor = NSColor.controlAccentColor; } else { b.bordered = NO; b.contentTintColor = NSColor.secondaryLabelColor; }
        NSView *gap = [NSView new];
        NSStackView *foot = stack(NSUserInterfaceLayoutOrientationHorizontal, 8, @[dots, gap, b]);
        [gap setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSMutableArray *all = [NSMutableArray arrayWithObjects:label(p[0], 20, NSFontWeightBold, NSColor.labelColor, width), label(p[1], 14, NSFontWeightRegular, NSColor.secondaryLabelColor, width), nil];
        if (p[2].length) [all addObject:keys_row];
        [all addObject:foot];
        NSStackView *col = stack(NSUserInterfaceLayoutOrientationVertical, 10, all);
        [col setCustomSpacing:16 afterView:all[1]];
        [col setCustomSpacing:18 afterView:keys_row];
        col.edgeInsets = NSEdgeInsetsMake(22, 26, 16, 26);
        [foot.widthAnchor constraintEqualToConstant:width].active = YES;
        [col.widthAnchor constraintEqualToConstant:width + 52].active = YES;
        NSSize z = col.fittingSize;
        NSVisualEffectView *v = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, z.width, z.height)];
        v.material = NSVisualEffectMaterialHUDWindow;
        v.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        v.state = NSVisualEffectStateActive;
        v.wantsLayer = YES;
        v.layer.cornerRadius = 20;
        v.layer.masksToBounds = YES;
        col.frame = v.bounds;
        col.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [v addSubview:col];
        [win setFrame:NSMakeRect(cx - z.width / 2, main_height() - bottom, z.width, z.height) display:NO];
        win.contentView = v;
        [win invalidateShadow];
        [win orderFrontRegardless];
    }
}

/* The app's icon, to drag into the list in System Settings. */
@interface HcIcon : NSImageView <NSDraggingSource>
@end
@implementation HcIcon
- (NSDragOperation)draggingSession:(NSDraggingSession *)d sourceOperationMaskForDraggingContext:(NSDraggingContext)c { return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseDown:(NSEvent *)e {
    NSDraggingItem *i = [[NSDraggingItem alloc] initWithPasteboardWriter:NSBundle.mainBundle.bundleURL];
    [i setDraggingFrame:self.bounds contents:self.image];
    [self beginDraggingSessionWithItems:@[i] event:e source:self];
}
@end

@interface HcWelcome : NSObject <NSWindowDelegate>
@end
@implementation HcWelcome
/* macOS keeps the permission of an older build in its list, switched on but without effect. Taking
 * that entry out first makes macOS ask again. It only concerns this app. */
- (void)allow:(NSButton *)b {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/tccutil"];
    t.arguments = @[@"reset", @"Accessibility", NSBundle.mainBundle.bundleIdentifier ?: @"fr.hyprblood.app"];
    t.standardOutput = t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if ([t launchAndReturnError:nil]) [t waitUntilExit];
    hc_trusted(true);
    /* Out of the way of System Settings. */
    NSRect s = b.window.screen.visibleFrame, f = b.window.frame;
    [b.window setFrameOrigin:NSMakePoint(NSMaxX(s) - f.size.width - 24, s.origin.y + 24)];
}
/* Without the permission there's nothing to run. */
- (BOOL)windowShouldClose:(NSWindow *)w { exit(0); }
@end

/* The window that asks for the Accessibility permission. */
void hc_welcome(bool on) {
    @autoreleasepool {
        static NSWindow *win;
        static HcWelcome *target;
        if (!on) { [win orderOut:nil]; win = nil; return; }
        if (win) return;
        target = [HcWelcome new];
        double width = 400;
        NSColor *ink = NSColor.labelColor, *soft = NSColor.secondaryLabelColor;
        NSImage *art = [NSWorkspace.sharedWorkspace iconForFile:NSBundle.mainBundle.bundlePath];
        art.size = NSMakeSize(128, 128);
        NSImageView *top = [NSImageView imageViewWithImage:art];
        [top.widthAnchor constraintEqualToConstant:80].active = YES;
        [top.heightAnchor constraintEqualToConstant:80].active = YES;
        NSTextField *title = label(@"Bienvenue dans hyprblood", 24, NSFontWeightBold, ink, width);
        NSTextField *what = label(@"Tes fenêtres se rangent toutes seules, et tu les pilotes au clavier avec Caps Lock. Pour les déplacer, hyprblood a besoin de l’autorisation Accessibilité.", 14, NSFontWeightRegular, soft, width);
        NSTextField *one = label(@"1.  Clique sur Autoriser, puis sur Ouvrir les réglages système.", 14, NSFontWeightRegular, ink, width);
        NSTextField *two = label(@"2.  Dans la liste, active Hyprblood.", 14, NSFontWeightRegular, ink, width);
        HcButton *b = [HcButton buttonWithTitle:@"Autoriser" target:target action:@selector(allow:)];
        b.controlSize = NSControlSizeLarge;
        b.keyEquivalent = @"\r";
        NSProgressIndicator *spin = [NSProgressIndicator new];
        spin.style = NSProgressIndicatorStyleSpinning;
        spin.controlSize = NSControlSizeSmall;
        [spin startAnimation:nil];
        NSStackView *wait = stack(NSUserInterfaceLayoutOrientationHorizontal, 8, @[b, spin, label(@"En attente de l’autorisation…", 13, NSFontWeightRegular, soft, 220)]);
        HcIcon *icon = [HcIcon new];
        icon.image = art;
        icon.toolTip = @"Glisse-moi dans la liste";
        [icon.widthAnchor constraintEqualToConstant:40].active = YES;
        [icon.heightAnchor constraintEqualToConstant:40].active = YES;
        NSStackView *drag = stack(NSUserInterfaceLayoutOrientationHorizontal, 10, @[icon, label(@"Hyprblood n’est pas dans la liste ? Glisse cette icône dedans.", 13, NSFontWeightRegular, soft, width - 60)]);
        NSBox *rule = [NSBox new];
        rule.boxType = NSBoxSeparator;
        NSStackView *col = stack(NSUserInterfaceLayoutOrientationVertical, 10, @[top, title, what, one, two, wait, rule, drag, label(@"Rien de ce que hyprblood voit ne quitte ton Mac.", 12, NSFontWeightRegular, NSColor.tertiaryLabelColor, width)]);
        [rule.widthAnchor constraintEqualToConstant:width].active = YES;
        [col setCustomSpacing:18 afterView:what];
        [col setCustomSpacing:18 afterView:two];
        [col setCustomSpacing:18 afterView:wait];
        col.edgeInsets = NSEdgeInsetsMake(36, 32, 24, 32);
        [col.widthAnchor constraintEqualToConstant:width + 64].active = YES;
        win = [[NSWindow alloc] initWithContentRect:(NSRect){.size = col.fittingSize} styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
        win.titlebarAppearsTransparent = YES;
        win.titleVisibility = NSWindowTitleHidden;
        win.title = @"hyprblood";
        win.movableByWindowBackground = YES;
        win.releasedWhenClosed = NO;
        win.level = NSFloatingWindowLevel;
        win.delegate = target;
        win.contentView = col;
        [win center];
        [NSApp activateIgnoringOtherApps:YES];
        [win makeKeyAndOrderFront:nil];
    }
}

#pragma mark - Commands

static NSString *const CHANNEL = @"fr.hyprblood.dispatch";
static NSMutableArray<NSString *> *commands;

uint64_t hc_command(uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!commands.count) return 0;
        NSString *s = commands[0];
        [commands removeObjectAtIndex:0];
        return copy_text(s, out, cap);
    }
}

void hc_post_command(const uint8_t *s, size_t n) {
    @autoreleasepool {
        [NSDistributedNotificationCenter.defaultCenter postNotificationName:CHANNEL object:text(s, n) userInfo:nil deliverImmediately:YES];
    }
}

void hc_exec(const uint8_t *s, size_t n) {
    @autoreleasepool {
        NSTask *t = [NSTask new];
        t.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
        t.arguments = @[@"-c", text(s, n)];
        t.standardInput = NSFileHandle.fileHandleWithNullDevice;
        NSMutableDictionary *env = NSProcessInfo.processInfo.environment.mutableCopy;
        env[@"PATH"] = [@"/opt/homebrew/bin:/usr/local/bin:" stringByAppendingString:env[@"PATH"] ?: @"/usr/bin:/bin:/usr/sbin:/sbin"];
        t.environment = env;
        t.currentDirectoryURL = [NSURL fileURLWithPath:NSHomeDirectory()];
        NSError *e = nil;
        if (![t launchAndReturnError:&e]) NSLog(@"exec: %@", e.localizedDescription);
    }
}

uint64_t hc_resource(const uint8_t *name, size_t n, uint8_t *out, size_t cap) {
    @autoreleasepool { return copy_text([NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:text(name, n)], out, cap); }
}

#pragma mark - Start and end

static pid_t guard;

/* Starts `hyprblood guard PID`, which runs a rescue if this process dies without `hc_restore`. A
 * Blood trap and `kill -9` both skip exit handlers, and would leave windows parked off screen. */
static void start_guard(void) {
    char pid[16];
    snprintf(pid, sizeof pid, "%d", getpid());
    const char *exe = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
    char *argv[] = {(char *)exe, "guard", pid, NULL};
    posix_spawnattr_t at;
    posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT); /* apart from Control-C in a terminal */
    posix_spawnattr_setpgroup(&at, 0);
    if (posix_spawn(&guard, exe, NULL, &at, argv, *_NSGetEnviron()) != 0) guard = 0;
    posix_spawnattr_destroy(&at);
}

void hc_wait_exit(uint32_t pid) {
    int q = kqueue();
    struct kevent e;
    EV_SET(&e, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    /* Fails at once when the process is already gone. */
    if (q >= 0 && kevent(q, &e, 1, NULL, 0, NULL) == 0) while (kevent(q, NULL, 0, &e, 1, NULL) < 0 && errno == EINTR) {}
    if (q >= 0) close(q);
}

/* Brings parked windows back and gives Caps Lock back. */
void hc_restore(void) {
    static bool done;
    if (done || !apps) return;
    done = true;
    if (guard > 0) kill(guard, SIGKILL);
    @autoreleasepool {
        if (caps_hypr) hc_caps(false);
        CGRect s = CGDisplayBounds(CGMainDisplayID());
        for (HcApp *a in apps.allValues) for (HcWin *w in a->wins.allValues) {
            if (!w->parked) continue;
            CGRect mid = CGRectMake(w->home.origin.x, w->home.origin.y, w->home.size.width, w->home.size.height);
            CGDirectDisplayID d;
            uint32_t n = 0;
            CGGetDisplaysWithPoint(CGPointMake(CGRectGetMidX(mid), CGRectGetMidY(mid)), 1, &d, &n);
            set_point(w->el, n ? w->home.origin : CGPointMake(s.origin.x + 80, s.origin.y + 80));
        }
    }
}

static void on_signal(int sig, uint32_t kind) {
    static NSMutableArray *kept;
    if (!kept) kept = [NSMutableArray new];
    signal(sig, SIG_IGN);
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(s, ^{ push(kind, 0, 0, 0); });
    dispatch_resume(s);
    [kept addObject:s];
}

void hc_app(void) {
    if (apps) return;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    apps = [NSMutableDictionary new];
    listed = [NSMutableArray new];
    commands = [NSMutableArray new];
}

/* Whether this is the only hyprblood. The lock lasts as long as the process. */
bool hc_alone(void) {
    @autoreleasepool {
        int fd = open([NSTemporaryDirectory() stringByAppendingPathComponent:@"hyprblood.lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        return fd < 0 || flock(fd, LOCK_EX | LOCK_NB) == 0;
    }
}

bool hc_trusted(bool ask) {
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @(ask)});
}

/* Lets AppKit run for a while, so the app stays alive while it waits for permission. */
void hc_wait(uint32_t ms) {
    @autoreleasepool {
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:ms / 1000.0];
        NSEvent *e;
        while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:end inMode:NSDefaultRunLoopMode dequeue:YES])) [NSApp sendEvent:e];
    }
}

void hc_watch(bool guarded) {
    if (guarded) { atexit(hc_restore); start_guard(); }
    on_signal(SIGINT, HC_QUIT);
    on_signal(SIGTERM, HC_QUIT);
    on_signal(SIGHUP, HC_RELOAD);
    NSNotificationCenter *ws = NSWorkspace.sharedWorkspace.notificationCenter;
    NSOperationQueue *q = NSOperationQueue.mainQueue;
    void (^app)(NSNotification *, void (^)(HcApp *)) = ^(NSNotification *n, void (^f)(HcApp *)) {
        HcApp *a = apps[@([n.userInfo[NSWorkspaceApplicationKey] processIdentifier])];
        if (a) f(a);
    };
    [ws addObserverForName:NSWorkspaceDidLaunchApplicationNotification object:nil queue:q usingBlock:^(NSNotification *n) { add_app(n.userInfo[NSWorkspaceApplicationKey]); }];
    [ws addObserverForName:NSWorkspaceDidTerminateApplicationNotification object:nil queue:q usingBlock:^(NSNotification *n) {
        [apps removeObjectForKey:@([n.userInfo[NSWorkspaceApplicationKey] processIdentifier])];
        push(HC_SYNC, 0, 0, 0);
    }];
    [ws addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:q usingBlock:^(NSNotification *n) {
        add_app(n.userInfo[NSWorkspaceApplicationKey]); /* some become regular apps late */
        app(n, ^(HcApp *a) { a->dirty = true; });
        push(HC_SYNC, 0, 0, 0);
        push(HC_FOCUS, 1, 0, 0);
    }];
    for (NSNotificationName name in @[NSWorkspaceDidHideApplicationNotification, NSWorkspaceDidUnhideApplicationNotification])
        [ws addObserverForName:name object:nil queue:q usingBlock:^(NSNotification *n) { app(n, ^(HcApp *a) { a->dirty = true; }); push(HC_SYNC, 0, 0, 0); }];
    [ws addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:q usingBlock:^(NSNotification *n) {
        for (HcApp *a in apps.allValues) a->dirty = true;
        push(HC_SYNC, 0, 0, 0);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:q usingBlock:^(NSNotification *n) { push(HC_DISPLAYS, 0, 0, 0); }];
    NSDistributedNotificationCenter *dc = NSDistributedNotificationCenter.defaultCenter;
    [dc addObserverForName:CHANNEL object:nil queue:q usingBlock:^(NSNotification *n) {
        if ([n.object isKindOfClass:NSString.class] && commands.count < 64) { [commands addObject:n.object]; push(HC_COMMAND, 0, 0, 0); }
    }];
    /* Letters move between keys when the layout changes. */
    [dc addObserverForName:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged object:nil queue:q usingBlock:^(NSNotification *n) { push(HC_RELOAD, 0, 0, 0); }];
    [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseUp handler:^(NSEvent *e) {
        if (!dragged) return;
        CGWindowID wid = dragged;
        CGPoint p = mouse();
        dragged = 0;
        /* The app gets the same mouse-up; let it finish its move. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ push(HC_DROP, wid, p.x, p.y); });
    }];
    [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved handler:^(NSEvent *e) {
        if (!watch_mouse) return;
        CGPoint p = mouse();
        push(HC_MOUSE, 0, p.x, p.y);
    }];
    for (NSRunningApplication *ra in NSWorkspace.sharedWorkspace.runningApplications) add_app(ra);
    NSTimer *t = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *_) { look(); }];
    t.tolerance = 0.05;
}

void hc_watch_mouse(bool on) { watch_mouse = on; }
