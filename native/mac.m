// The macOS edge of Zi: only what has to be Objective-C or run on a real-time thread.
// Everything that decides something lives in the .blood files.
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <ServiceManagement/ServiceManagement.h>
#include <os/lock.h>

static NSString *text_of(const uint8_t *s, size_t n) {
    return [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] ?: @"";
}

double mac_now(void) { return NSProcessInfo.processInfo.systemUptime; }

// ---- files ---------------------------------------------------------------------------------

// Copies the path of a bundled file into `out`. Returns its length, or 0 when it's missing.
size_t mac_resource(const uint8_t *name, size_t n, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *path = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:text_of(name, n)];
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) return 0;
        const char *c = path.fileSystemRepresentation;
        size_t len = strlen(c);
        if (len > cap) return 0;
        memcpy(out, c, len);
        return len;
    }
}

// ---- audio ---------------------------------------------------------------------------------
// One growing buffer of 16 kHz mono floats, filled by the microphone or by a file.

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static float *g_pcm;
static size_t g_len, g_cap, g_read;

static void pcm_append(const float *x, size_t n) {
    os_unfair_lock_lock(&g_lock);
    if (g_len + n > g_cap) {
        size_t cap = (g_len + n) * 2;
        float *p = realloc(g_pcm, cap * sizeof(float));
        if (p) { g_pcm = p; g_cap = cap; }
    }
    if (g_len + n <= g_cap) { memcpy(g_pcm + g_len, x, n * sizeof(float)); g_len += n; }
    os_unfair_lock_unlock(&g_lock);
}

static void pcm_reset(void) {
    os_unfair_lock_lock(&g_lock);
    g_len = g_read = 0;
    os_unfair_lock_unlock(&g_lock);
}

// Moves up to `cap` unread samples into `out`; returns how many.
size_t mac_audio_read(float *out, size_t cap) {
    os_unfair_lock_lock(&g_lock);
    size_t n = g_len - g_read;
    if (n > cap) n = cap;
    if (n) memcpy(out, g_pcm + g_read, n * sizeof(float));
    g_read += n;
    if (g_read == g_len) g_read = g_len = 0;
    os_unfair_lock_unlock(&g_lock);
    return n;
}

static AudioStreamBasicDescription pcm_format(void) {
    return (AudioStreamBasicDescription){
        .mSampleRate = 16000, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
        .mChannelsPerFrame = 1, .mBitsPerChannel = 32,
    };
}

// Decodes any audio file macOS can read. 0 on success, else an OSStatus.
int32_t mac_audio_load(const uint8_t *path, size_t n) {
    @autoreleasepool {
        pcm_reset();
        ExtAudioFileRef f = NULL;
        OSStatus e = ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:text_of(path, n)], &f);
        if (e) return e;
        AudioStreamBasicDescription fmt = pcm_format();
        e = ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof fmt, &fmt);
        float buf[4096];
        while (!e) {
            UInt32 frames = 4096;
            AudioBufferList l = {1, {{1, sizeof buf, buf}}};
            e = ExtAudioFileRead(f, &frames, &l);
            if (e || frames == 0) break;
            pcm_append(buf, frames);
        }
        ExtAudioFileDispose(f);
        return e;
    }
}

static AudioQueueRef g_queue;

static void on_audio(void *user, AudioQueueRef q, AudioQueueBufferRef b, const AudioTimeStamp *t, UInt32 np,
                     const AudioStreamPacketDescription *d) {
    if (b->mAudioDataByteSize) pcm_append(b->mAudioData, b->mAudioDataByteSize / sizeof(float));
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

// The Mac's own microphone, so AirPods stay in their good playback mode; nil on a Mac without one.
static NSString *builtin_mic(void) {
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    AudioDeviceID ids[128];
    UInt32 size = sizeof ids;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, ids)) return nil;
    for (UInt32 i = 0; i < size / sizeof *ids; i++) {
        UInt32 transport = 0, s = sizeof transport, streams = 0;
        AudioObjectPropertyAddress t = {kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain};
        AudioObjectPropertyAddress in = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput,
                                         kAudioObjectPropertyElementMain};
        AudioObjectPropertyAddress u = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain};
        if (AudioObjectGetPropertyData(ids[i], &t, 0, NULL, &s, &transport)) continue;
        if (transport != kAudioDeviceTransportTypeBuiltIn) continue;
        if (AudioObjectGetPropertyDataSize(ids[i], &in, 0, NULL, &streams) || streams == 0) continue;
        CFStringRef uid = NULL;
        s = sizeof uid;
        if (!AudioObjectGetPropertyData(ids[i], &u, 0, NULL, &s, &uid) && uid) return CFBridgingRelease(uid);
    }
    return nil;
}

// Stops after `tail` more seconds: the last syllable is still in the microphone's buffers at key-up.
void mac_mic_stop(double tail) {
    if (!g_queue) return;
    if (tail > 0) usleep((useconds_t)(tail * 1e6));
    AudioQueueStop(g_queue, true);
    AudioQueueDispose(g_queue, true);
    g_queue = NULL;
}

// Starts recording. 0 on success, else an OSStatus.
int32_t mac_mic_start(void) {
    @autoreleasepool {
        mac_mic_stop(0);
        pcm_reset();
        AudioStreamBasicDescription fmt = pcm_format();
        OSStatus e = AudioQueueNewInput(&fmt, on_audio, NULL, NULL, NULL, 0, &g_queue);
        if (e) { g_queue = NULL; return e; }
        NSString *mic = builtin_mic();
        if (mic) {
            CFStringRef uid = (__bridge CFStringRef)mic;
            AudioQueueSetProperty(g_queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof uid); // else the default mic
        }
        for (int i = 0; i < 4 && !e; i++) {
            AudioQueueBufferRef b;
            e = AudioQueueAllocateBuffer(g_queue, 800 * sizeof(float), &b); // 50 ms
            if (!e) e = AudioQueueEnqueueBuffer(g_queue, b, 0, NULL);
        }
        if (!e) e = AudioQueueStart(g_queue, NULL);
        if (e) mac_mic_stop(0);
        return e;
    }
}

// 0: not asked yet, 1: refused, 2: allowed.
int32_t mac_mic_permission(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
        case AVAuthorizationStatusNotDetermined: return 0;
        case AVAuthorizationStatusAuthorized: return 2;
        default: return 1;
    }
}

void mac_mic_ask(void) {
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {}];
}

// ---- events --------------------------------------------------------------------------------
// The numbers match `Event.of_code` in app.blood.

enum { EV_DOWN = 1, EV_UP, EV_CANCEL, EV_COPY_LAST, EV_LOGIN, EV_ACCESS, EV_QUIT };
static int32_t g_events[64];
static double g_times[64];
static unsigned g_head, g_tail;

static void push_event(int32_t e, double at) {
    if (g_tail - g_head < 64) { g_events[g_tail % 64] = e; g_times[g_tail % 64] = at; g_tail++; }
    // Wakes `mac_wait`, which may be sleeping in nextEventMatchingMask.
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                       timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}

// Runs the app for up to `seconds`, or until something happened.
void mac_wait(double seconds) {
    @autoreleasepool {
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
        while (g_head == g_tail) {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
            if (!e) return;
            [NSApp sendEvent:e];
        }
    }
}

// The next event and when it happened, or 0.
int32_t mac_event(double *at) {
    if (g_head == g_tail) return 0;
    *at = g_times[g_head % 64];
    return g_events[g_head++ % 64];
}

// ---- shortcut ------------------------------------------------------------------------------

enum { HOT_TALK = 1, HOT_ESC };
static EventHotKeyRef g_esc;

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef ev, void *user) {
    EventHotKeyID id;
    GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof id, NULL, &id);
    BOOL down = GetEventKind(ev) == kEventHotKeyPressed;
    if (id.id == HOT_TALK) push_event(down ? EV_DOWN : EV_UP, GetEventTime(ev));
    else if (down) push_event(EV_CANCEL, GetEventTime(ev));
    return noErr;
}

// Option+Space, everywhere. 0 on success.
int32_t mac_hotkey(void) {
    EventTypeSpec kinds[] = {{kEventClassKeyboard, kEventHotKeyPressed}, {kEventClassKeyboard, kEventHotKeyReleased}};
    InstallEventHandler(GetEventDispatcherTarget(), on_hotkey, 2, kinds, NULL, NULL);
    EventHotKeyRef ref;
    return RegisterEventHotKey(kVK_Space, optionKey, (EventHotKeyID){'zizi', HOT_TALK}, GetEventDispatcherTarget(), 0, &ref);
}

// Escape belongs to other apps, except while recording.
void mac_escape(bool on) {
    if (on && !g_esc) {
        // Option is usually still held.
        RegisterEventHotKey(kVK_Escape, optionKey, (EventHotKeyID){'zizi', HOT_ESC}, GetEventDispatcherTarget(), 0, &g_esc);
    } else if (!on && g_esc) {
        UnregisterEventHotKey(g_esc);
        g_esc = NULL;
    }
}

// ---- menu bar ------------------------------------------------------------------------------

@interface ZiMenu : NSObject <NSMenuDelegate>
@end

static NSStatusItem *g_item;
static ZiMenu *g_menu;
static NSMenuItem *g_copy, *g_login, *g_access;

@implementation ZiMenu
- (void)picked:(NSMenuItem *)i { push_event((int32_t)i.tag, mac_now()); }
- (void)menuNeedsUpdate:(NSMenu *)m {
    g_login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
    g_access.hidden = AXIsProcessTrusted();
}
@end

static NSMenuItem *add_item(NSMenu *m, NSString *title, int32_t event) {
    NSMenuItem *i = [m addItemWithTitle:title action:@selector(picked:) keyEquivalent:@""];
    i.target = g_menu;
    i.tag = event;
    return i;
}

void mac_app_start(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
        [NSApp finishLaunching];
        g_menu = [ZiMenu new];
        NSMenu *m = [NSMenu new];
        m.delegate = g_menu;
        m.autoenablesItems = NO;
        [m addItemWithTitle:@"Hold ⌥Space and speak Romanian" action:nil keyEquivalent:@""].enabled = NO;
        [m addItem:NSMenuItem.separatorItem];
        g_copy = add_item(m, @"Copy Last Dictation", EV_COPY_LAST);
        g_copy.enabled = NO;
        g_access = add_item(m, @"Allow Pasting…", EV_ACCESS);
        g_login = add_item(m, @"Start at Login", EV_LOGIN);
        [m addItem:NSMenuItem.separatorItem];
        add_item(m, @"Quit Zi", EV_QUIT);
        g_item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
        g_item.menu = m;
    }
}

void mac_icon(bool recording) {
    @autoreleasepool {
        NSImage *i = [NSImage imageWithSystemSymbolName:recording ? @"waveform.circle.fill" : @"waveform"
                               accessibilityDescription:@"Zi"];
        i.template = YES;
        g_item.button.image = i;
    }
}

void mac_can_copy(bool on) { g_copy.enabled = on; }

void mac_toggle_login(void) {
    SMAppService *s = SMAppService.mainAppService;
    if (s.status == SMAppServiceStatusEnabled) [s unregisterAndReturnError:nil];
    else [s registerAndReturnError:nil];
}

bool mac_can_paste(void) { return AXIsProcessTrusted(); }

// Asks for Accessibility, which macOS requires before one app may press Command+V in another.
void mac_ask_paste(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
}

// ---- overlay -------------------------------------------------------------------------------

static NSPanel *g_panel;
static NSTextField *g_label;
static unsigned g_shown;

static void make_panel(void) {
    g_panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 100, 40)
                                         styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                           backing:NSBackingStoreBuffered defer:NO];
    g_panel.level = NSStatusWindowLevel;
    g_panel.opaque = NO;
    g_panel.backgroundColor = NSColor.clearColor;
    g_panel.hidesOnDeactivate = NO;
    g_panel.ignoresMouseEvents = YES;
    g_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    NSView *back = g_panel.contentView;
    back.wantsLayer = YES;
    back.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.92].CGColor;
    back.layer.cornerRadius = 14;
    g_label = [NSTextField wrappingLabelWithString:@""];
    g_label.font = [NSFont systemFontOfSize:15];
    g_label.selectable = NO;
    [back addSubview:g_label];
}

// Shows `text` at the bottom of the screen with the pointer; `dim` for hints rather than words.
void mac_overlay(const uint8_t *text, size_t n, bool dim) {
    @autoreleasepool {
        if (!g_panel) make_panel();
        g_shown++;
        NSScreen *screen = NSScreen.mainScreen;
        for (NSScreen *s in NSScreen.screens)
            if (NSMouseInRect(NSEvent.mouseLocation, s.frame, NO)) screen = s;
        NSRect area = screen.visibleFrame;
        CGFloat most = MIN(620, area.size.width - 80), padx = 18, pady = 11;
        g_label.stringValue = text_of(text, n);
        g_label.textColor = dim ? [NSColor colorWithWhite:0.65 alpha:1] : NSColor.whiteColor;
        g_label.preferredMaxLayoutWidth = most;
        NSSize size = [g_label.cell cellSizeForBounds:NSMakeRect(0, 0, most, 10000)];
        size.width = ceil(size.width);
        size.height = ceil(size.height);
        NSRect frame = NSMakeRect(NSMidX(area) - (size.width + 2 * padx) / 2, NSMinY(area) + 48,
                                  size.width + 2 * padx, size.height + 2 * pady);
        [g_panel setFrame:frame display:NO];
        g_label.frame = NSMakeRect(padx, pady, size.width, size.height);
        [g_panel display];
        [g_panel orderFrontRegardless];
    }
}

// Hides the overlay after `seconds`, unless something else is shown first.
void mac_overlay_hide(double seconds) {
    if (seconds <= 0) { g_shown++; [g_panel orderOut:nil]; return; }
    unsigned mine = g_shown;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (mine == g_shown) [g_panel orderOut:nil];
    });
}

// ---- output --------------------------------------------------------------------------------

void mac_copy(const uint8_t *text, size_t n) {
    @autoreleasepool {
        NSPasteboard *p = NSPasteboard.generalPasteboard;
        [p clearContents];
        [p setString:text_of(text, n) forType:NSPasteboardTypeString];
    }
}

static void press_cmd_v(void) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate); // ignores a held Option
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(src, kVK_ANSI_V, down);
        CGEventSetFlags(e, kCGEventFlagMaskCommand);
        CGEventPost(kCGSessionEventTap, e);
        CFRelease(e);
    }
    CFRelease(src);
}

// Pastes into the focused app, then puts the old clipboard back unless something else was copied.
void mac_paste(const uint8_t *text, size_t n) {
    @autoreleasepool {
        NSPasteboard *p = NSPasteboard.generalPasteboard;
        NSMutableArray<NSPasteboardItem *> *old = [NSMutableArray new];
        for (NSPasteboardItem *i in p.pasteboardItems) {
            NSPasteboardItem *c = [NSPasteboardItem new];
            for (NSPasteboardType t in i.types) {
                NSData *d = [i dataForType:t];
                if (d) [c setData:d forType:t];
            }
            [old addObject:c];
        }
        NSPasteboardItem *mine = [NSPasteboardItem new];
        [mine setString:text_of(text, n) forType:NSPasteboardTypeString];
        [mine setString:@"" forType:@"org.nspasteboard.TransientType"]; // clipboard managers skip it
        [p clearContents];
        [p writeObjects:@[mine]];
        NSInteger change = p.changeCount;
        press_cmd_v();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (p.changeCount != change) return;
            [p clearContents];
            if (old.count) [p writeObjects:old];
        });
    }
}
