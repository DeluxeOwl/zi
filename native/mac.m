// The macOS edge of Zi: only what has to be Objective-C or run on a real-time thread.
// Everything that decides something lives in the .blood files.
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <ServiceManagement/ServiceManagement.h>
#include <CommonCrypto/CommonDigest.h>
#include <os/lock.h>
#include <zlib.h>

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

static AudioObjectPropertyAddress prop(AudioObjectPropertySelector what, AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress){what, scope, kAudioObjectPropertyElementMain};
}

static NSString *device_text(AudioDeviceID id, AudioObjectPropertySelector what) {
    AudioObjectPropertyAddress a = prop(what, kAudioObjectPropertyScopeGlobal);
    CFStringRef t = NULL;
    UInt32 size = sizeof t;
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &size, &t) || !t) return @"";
    return CFBridgingRelease(t);
}

// Every microphone as @[uid, name], the Mac's own first.
static NSArray<NSArray<NSString *> *> *all_mics(bool *has_builtin) {
    NSMutableArray *found = [NSMutableArray new];
    AudioObjectPropertyAddress a = prop(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    AudioDeviceID ids[128];
    UInt32 size = sizeof ids;
    *has_builtin = false;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, ids)) return found;
    for (UInt32 i = 0; i < size / sizeof *ids; i++) {
        AudioObjectPropertyAddress in = prop(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
        AudioObjectPropertyAddress t = prop(kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal);
        UInt32 streams = 0, transport = 0, s = sizeof transport;
        if (AudioObjectGetPropertyDataSize(ids[i], &in, 0, NULL, &streams) || streams == 0) continue;
        AudioObjectGetPropertyData(ids[i], &t, 0, NULL, &s, &transport);
        NSString *uid = device_text(ids[i], kAudioDevicePropertyDeviceUID);
        if (!uid.length || transport == kAudioDeviceTransportTypeAggregate) continue;
        NSArray *mic = @[uid, device_text(ids[i], kAudioObjectPropertyName)];
        if (transport == kAudioDeviceTransportTypeBuiltIn && !*has_builtin) {
            [found insertObject:mic atIndex:0];
            *has_builtin = true;
        } else {
            [found addObject:mic];
        }
    }
    return found;
}

static size_t copy_out(NSString *t, uint8_t *out, size_t cap) {
    NSData *d = [t dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length > cap) return 0;
    memcpy(out, d.bytes, d.length);
    return d.length;
}

// Copies the uid (or the name) of microphone `i` into `out`. Returns its length, 0 past the last one.
size_t mac_mic_info(uint32_t i, bool name, uint8_t *out, size_t cap) {
    @autoreleasepool {
        bool builtin;
        NSArray *mics = all_mics(&builtin);
        return i < mics.count ? copy_out(mics[i][name ? 1 : 0], out, cap) : 0;
    }
}

// Stops after `tail` more seconds: the last syllable is still in the microphone's buffers at key-up.
void mac_mic_stop(double tail) {
    if (!g_queue) return;
    if (tail > 0) usleep((useconds_t)(tail * 1e6));
    AudioQueueStop(g_queue, true);
    AudioQueueDispose(g_queue, true);
    g_queue = NULL;
}

// Starts recording from `want`: a microphone's uid, "builtin" or "default". 0 on success, else an OSStatus.
int32_t mac_mic_start(const uint8_t *want, size_t want_len) {
    @autoreleasepool {
        mac_mic_stop(0);
        pcm_reset();
        AudioStreamBasicDescription fmt = pcm_format();
        OSStatus e = AudioQueueNewInput(&fmt, on_audio, NULL, NULL, NULL, 0, &g_queue);
        if (e) { g_queue = NULL; return e; }
        NSString *mic = text_of(want, want_len);
        if ([mic isEqual:@"builtin"]) {
            bool builtin;
            NSArray *mics = all_mics(&builtin);
            mic = builtin ? mics[0][0] : @"default";
        }
        if (![mic isEqual:@"default"]) {
            CFStringRef uid = (__bridge CFStringRef)mic;
            AudioQueueSetProperty(g_queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof uid); // unplugged: the default mic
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

enum { EV_DOWN = 1, EV_UP, EV_CANCEL, EV_COPY_LAST, EV_SETTINGS, EV_ACCESS, EV_QUIT, EV_LOADING, EV_LOADED, EV_FIELD = 100 };
static int32_t g_events[64], g_values[64];
static double g_times[64];
static unsigned g_head, g_tail;

static void push_event(int32_t e, double at, int32_t value) {
    if (g_tail - g_head < 64) { g_events[g_tail % 64] = e; g_values[g_tail % 64] = value; g_times[g_tail % 64] = at; g_tail++; }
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

// The next event, when it happened and the setting's new value, or 0.
int32_t mac_event(double *at, int32_t *value) {
    if (g_head == g_tail) return 0;
    *at = g_times[g_head % 64];
    *value = g_values[g_head % 64];
    return g_events[g_head++ % 64];
}

// ---- shortcut ------------------------------------------------------------------------------

enum { HOT_TALK = 1, HOT_ESC };
static EventHotKeyRef g_talk, g_esc[2];
static uint32_t g_mods;

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef ev, void *user) {
    EventHotKeyID id;
    GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof id, NULL, &id);
    BOOL down = GetEventKind(ev) == kEventHotKeyPressed;
    if (id.id == HOT_TALK) push_event(down ? EV_DOWN : EV_UP, GetEventTime(ev), 0);
    else if (down) push_event(EV_CANCEL, GetEventTime(ev), 0);
    return noErr;
}

static OSStatus hot(uint32_t key, uint32_t mods, uint32_t id, EventHotKeyRef *ref) {
    return RegisterEventHotKey(key, mods, (EventHotKeyID){'zizi', id}, GetEventDispatcherTarget(), 0, ref);
}

static void unhot(EventHotKeyRef *ref) {
    if (*ref) UnregisterEventHotKey(*ref);
    *ref = NULL;
}

// Makes this key, with these Carbon modifiers, the shortcut everywhere. 0 on success.
int32_t mac_hotkey(uint32_t key, uint32_t mods) {
    static bool installed;
    if (!installed) {
        EventTypeSpec kinds[] = {{kEventClassKeyboard, kEventHotKeyPressed}, {kEventClassKeyboard, kEventHotKeyReleased}};
        InstallEventHandler(GetEventDispatcherTarget(), on_hotkey, 2, kinds, NULL, NULL);
        installed = true;
    }
    unhot(&g_talk);
    g_mods = mods;
    return hot(key, mods, HOT_TALK, &g_talk);
}

// Escape belongs to other apps, except while recording. The shortcut's modifiers may still be held.
void mac_escape(bool on) {
    unhot(&g_esc[0]);
    unhot(&g_esc[1]);
    if (!on) return;
    hot(kVK_Escape, 0, HOT_ESC, &g_esc[0]);
    if (g_mods) hot(kVK_Escape, g_mods, HOT_ESC, &g_esc[1]);
}

// "⌥Space", for a key code and Carbon modifiers.
static NSString *shortcut_name(uint32_t key, uint32_t mods) {
    NSMutableString *t = [NSMutableString new];
    if (mods & controlKey) [t appendString:@"⌃"];
    if (mods & optionKey) [t appendString:@"⌥"];
    if (mods & shiftKey) [t appendString:@"⇧"];
    if (mods & cmdKey) [t appendString:@"⌘"];
    NSDictionary *named = @{@(kVK_Space): @"Space", @(kVK_Return): @"↩", @(kVK_Tab): @"⇥", @(kVK_Delete): @"⌫",
        @(kVK_LeftArrow): @"←", @(kVK_RightArrow): @"→", @(kVK_UpArrow): @"↑", @(kVK_DownArrow): @"↓",
        @(kVK_F1): @"F1", @(kVK_F2): @"F2", @(kVK_F3): @"F3", @(kVK_F4): @"F4", @(kVK_F5): @"F5", @(kVK_F6): @"F6",
        @(kVK_F7): @"F7", @(kVK_F8): @"F8", @(kVK_F9): @"F9", @(kVK_F10): @"F10", @(kVK_F11): @"F11", @(kVK_F12): @"F12",
        @(kVK_F13): @"F13", @(kVK_F14): @"F14", @(kVK_F15): @"F15", @(kVK_F16): @"F16", @(kVK_F17): @"F17",
        @(kVK_F18): @"F18", @(kVK_F19): @"F19", @(kVK_F20): @"F20"};
    if (named[@(key)]) { [t appendString:named[@(key)]]; return t; }
    TISInputSourceRef src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    CFDataRef layout = src ? TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) : NULL;
    UniChar c[4];
    UniCharCount n = 0;
    UInt32 dead = 0;
    if (layout) UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(layout), key, kUCKeyActionDisplay, 0,
                               LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, c);
    if (src) CFRelease(src);
    if (n) [t appendString:[NSString stringWithCharacters:c length:n].uppercaseString];
    else [t appendFormat:@"key %u", key];
    return t;
}

// ---- menu bar ------------------------------------------------------------------------------

@interface ZiMenu : NSObject <NSMenuDelegate, NSApplicationDelegate>
@end

static NSStatusItem *g_item;
static ZiMenu *g_menu;
static NSMenuItem *g_copy, *g_hint, *g_access;

@implementation ZiMenu
- (void)picked:(NSMenuItem *)i { push_event((int32_t)i.tag, mac_now(), 0); }
- (void)menuNeedsUpdate:(NSMenu *)m {
    g_access.hidden = AXIsProcessTrusted();
}
// Opening Zi again shows its settings, also when the menu bar has no room for the icon.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)a hasVisibleWindows:(BOOL)v {
    push_event(EV_SETTINGS, mac_now(), 0);
    return NO;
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
        g_menu = [ZiMenu new];
        NSApp.delegate = g_menu;
        // Never visible, but it's what makes ⌘W and ⌘Q work in the settings window.
        NSMenu *bar = [NSMenu new], *app = [NSMenu new];
        [bar addItemWithTitle:@"" action:nil keyEquivalent:@""].submenu = app;
        [app addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
        NSMenuItem *quit = add_item(app, @"Quit Zi", EV_QUIT);
        quit.keyEquivalent = @"q";
        NSApp.mainMenu = bar;
        [NSApp finishLaunching];
        NSMenu *m = [NSMenu new];
        m.delegate = g_menu;
        m.autoenablesItems = NO;
        g_hint = [m addItemWithTitle:@"" action:nil keyEquivalent:@""];
        g_hint.enabled = NO;
        [m addItem:NSMenuItem.separatorItem];
        g_copy = add_item(m, @"Copy Last Dictation", EV_COPY_LAST);
        g_copy.enabled = NO;
        g_access = add_item(m, @"Allow Pasting…", EV_ACCESS);
        add_item(m, @"Settings…", EV_SETTINGS).keyEquivalent = @",";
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

// The menu's first line: how to dictate.
void mac_hint(uint32_t key, uint32_t mods, bool toggle) {
    @autoreleasepool {
        g_hint.title = [NSString stringWithFormat:toggle ? @"Press %@ to start and stop" : @"Hold %@ and speak",
                                                  shortcut_name(key, mods)];
    }
}

bool mac_login(void) { return SMAppService.mainAppService.status == SMAppServiceStatusEnabled; }

void mac_set_login(bool on) {
    if (on) [SMAppService.mainAppService registerAndReturnError:nil];
    else [SMAppService.mainAppService unregisterAndReturnError:nil];
}

bool mac_can_paste(void) { return AXIsProcessTrusted(); }

// Asks for Accessibility, which macOS requires before one app may press Command+V in another.
void mac_ask_paste(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
}

static NSPanel *g_help;

// A picture of the switch to turn on. It floats beside System Settings until Zi is allowed, or it's closed.
static void show_help(void) {
    NSString *name = @"allow";
    if (@available(macOS 27.0, *)) name = @"allow-27"; // the list has a new name there
    NSImage *picture = [NSBundle.mainBundle imageForResource:name];
    if (!picture || AXIsProcessTrusted()) return;
    if (!g_help) {
        NSSize size = NSMakeSize(448, round(448 * picture.size.height / picture.size.width));
        NSImageView *v = [NSImageView imageViewWithImage:picture];
        v.imageScaling = NSImageScaleProportionallyUpOrDown;
        v.frame = NSMakeRect(0, 0, size.width, size.height);
        v.accessibilityLabel = @"In System Settings, find Zi in the list and turn its switch on.";
        g_help = [[NSPanel alloc] initWithContentRect:v.frame
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskNonactivatingPanel
              backing:NSBackingStoreBuffered defer:NO];
        g_help.title = @"Let Zi paste";
        g_help.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        g_help.level = NSFloatingWindowLevel;
        g_help.hidesOnDeactivate = NO;
        g_help.releasedWhenClosed = NO;
        g_help.contentView = v;
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
            if (g_help.visible && !AXIsProcessTrusted()) return;
            [t invalidate];
            [g_help close];
            g_help = nil;
        }];
    }
    NSRect s = NSScreen.mainScreen.visibleFrame;
    [g_help setFrameOrigin:NSMakePoint(NSMaxX(s) - g_help.frame.size.width - 24, NSMinY(s) + 24)];
    [g_help orderFrontRegardless];
}

// Opens the Accessibility list, which macOS 27 calls Device Control and Data Access, and shows what to do there.
// macOS may show the prompt above only once, so a button can't rely on it.
bool mac_access_settings(void) {
    show_help();
    return [NSWorkspace.sharedWorkspace openURL:
        [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

// ---- glass ---------------------------------------------------------------------------------

static bool g_light;
static NSWindow *g_window; // the settings

// Liquid Glass around `content`; before macOS 26, the blur that came before it.
static NSView *glass_around(NSView *content, CGFloat radius) {
    if (@available(macOS 26.0, *)) {
        NSGlassEffectView *g = [NSGlassEffectView new];
        g.cornerRadius = radius;
        g.contentView = content;
        return g;
    }
    NSVisualEffectView *v = [NSVisualEffectView new];
    v.material = NSVisualEffectMaterialHUDWindow;
    v.state = NSVisualEffectStateActive;
    v.wantsLayer = YES;
    v.layer.cornerRadius = radius;
    v.layer.masksToBounds = YES;
    content.frame = v.bounds;
    content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [v addSubview:content];
    return v;
}

// Always the regular, frosted glass: the clear style shows the page behind sharply, over the words.
static void set_look(NSWindow *w) {
    w.appearance = [NSAppearance appearanceNamed:g_light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
}

// ---- overlay -------------------------------------------------------------------------------

static NSPanel *g_panel;
static NSView *g_shade;
static NSTextField *g_label;
static NSImageView *g_wave;
static unsigned g_shown;
static bool g_top, g_restyle;

static void make_panel(void) {
    g_panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 100, 44)
                                         styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                           backing:NSBackingStoreBuffered defer:NO];
    g_panel.level = NSStatusWindowLevel;
    g_panel.opaque = NO;
    g_panel.backgroundColor = NSColor.clearColor;
    g_panel.hidesOnDeactivate = NO;
    g_panel.ignoresMouseEvents = YES;
    g_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    g_shade = [NSView new];
    g_shade.wantsLayer = YES;
    g_shade.layer.cornerRadius = 22;
    g_shade.layer.cornerCurve = kCACornerCurveContinuous;
    g_label = [NSTextField wrappingLabelWithString:@""];
    g_label.font = [NSFont systemFontOfSize:15 weight:NSFontWeightMedium];
    g_label.selectable = NO;
    g_wave = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"waveform" accessibilityDescription:nil]];
    g_wave.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightSemibold];
    g_wave.contentTintColor = NSColor.systemRedColor;
    [g_shade addSubview:g_wave];
    [g_shade addSubview:g_label];
    g_panel.contentView = glass_around(g_shade, 22);
}

void mac_overlay_look(bool light, bool top) {
    g_light = light;
    g_top = top;
    g_restyle = true;
    if (g_window) set_look(g_window);
}

// Shows `text` on the screen with the pointer; `live` while the microphone is on.
void mac_overlay(const uint8_t *text, size_t n, bool live) {
    @autoreleasepool {
        if (!g_panel) make_panel();
        g_shown++;
        NSString *t = text_of(text, n);
        bool was_live = !g_wave.hidden;
        if (!g_restyle && g_panel.visible && was_live == live && [g_label.stringValue isEqual:t]) return;
        NSScreen *screen = NSScreen.mainScreen;
        for (NSScreen *s in NSScreen.screens)
            if (NSMouseInRect(NSEvent.mouseLocation, s.frame, NO)) screen = s;
        NSRect area = screen.visibleFrame;
        CGFloat most = MIN(620, area.size.width - 120), padx = 18, pady = 12, left = padx + (live ? 28 : 0);
        g_restyle = false;
        set_look(g_panel);
        // Glass takes on the brightness of the page behind it; this keeps the words readable on any.
        g_shade.layer.backgroundColor = [NSColor colorWithWhite:g_light ? 1 : 0 alpha:0.4].CGColor;
        g_label.stringValue = t;
        g_label.textColor = NSColor.labelColor;
        NSSize size = [g_label.cell cellSizeForBounds:NSMakeRect(0, 0, most, 10000)];
        size.width = ceil(size.width);
        size.height = ceil(size.height);
        NSRect frame = {{0, 0}, {left + size.width + padx, size.height + 2 * pady}};
        frame.origin.x = round(NSMidX(area) - frame.size.width / 2);
        frame.origin.y = g_top ? NSMaxY(area) - 24 - frame.size.height : NSMinY(area) + 48;
        g_wave.hidden = !live;
        if (live && !(g_panel.visible && was_live))
            [g_wave addSymbolEffect:[NSSymbolVariableColorEffect effect]
                            options:[NSSymbolEffectOptions optionsWithRepeating]];
        g_label.frame = NSMakeRect(left, pady, size.width, size.height);
        g_wave.frame = NSMakeRect(padx, frame.size.height - pady - 19, 20, 20);
        [g_panel setFrame:frame display:YES];
        [g_panel invalidateShadow];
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

// ---- settings window -----------------------------------------------------------------------
// Blood says which rows there are; a change comes back as event EV_FIELD + id with its new value.

static NSGridView *g_grid;
static bool g_trusted; // whether pasting was allowed when the rows were made

@interface ZiForm : NSObject <NSWindowDelegate>
@end
static ZiForm *g_form;

static void field_changed(NSInteger id, int32_t value) { push_event(EV_FIELD + (int32_t)id, mac_now(), value); }

@implementation ZiForm
- (void)flipped:(NSSwitch *)s { field_changed(s.tag, s.state == NSControlStateValueOn); }
- (void)segment:(NSSegmentedControl *)s { field_changed(s.tag, (int32_t)s.selectedSegment); }
- (void)popup:(NSPopUpButton *)p { field_changed(p.tag, (int32_t)p.indexOfSelectedItem); }
- (void)pressed:(NSButton *)b { field_changed(b.tag, 1); }
// Back from System Settings: the row that asks for permission may have to go.
- (void)windowDidBecomeKey:(NSNotification *)n {
    if (AXIsProcessTrusted() != g_trusted) push_event(EV_SETTINGS, mac_now(), 0);
}
@end

// Click it, then press the new shortcut. Escape keeps the old one.
@interface ZiRecorder : NSButton
@property uint32_t key, mods;
@property (strong) id monitor;
@end

@implementation ZiRecorder
- (void)showName { self.title = shortcut_name(self.key, self.mods); }
- (void)finish {
    if (!self.monitor) return;
    [NSEvent removeMonitor:self.monitor];
    self.monitor = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self showName];
    field_changed(self.tag, (int32_t)(self.key | self.mods << 8)); // turns the shortcut back on too
}
- (void)record {
    if (self.monitor) { [self finish]; return; }
    unhot(&g_talk); // so the current shortcut can be pressed as well
    self.title = @"Press keys…";
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(finish)
                                               name:NSWindowDidResignKeyNotification object:self.window];
    __weak ZiRecorder *me = self;
    self.monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        uint32_t mods = 0;
        if (e.modifierFlags & NSEventModifierFlagControl) mods |= controlKey;
        if (e.modifierFlags & NSEventModifierFlagOption) mods |= optionKey;
        if (e.modifierFlags & NSEventModifierFlagShift) mods |= shiftKey;
        if (e.modifierFlags & NSEventModifierFlagCommand) mods |= cmdKey;
        unichar c = e.charactersIgnoringModifiers.length ? [e.charactersIgnoringModifiers characterAtIndex:0] : 0;
        bool fkey = c >= NSF1FunctionKey && c <= NSF35FunctionKey;
        if (e.keyCode == kVK_Escape) { [me finish]; return nil; }
        // A plain letter as a shortcut would make it impossible to type.
        if (!fkey && !(mods & (controlKey | optionKey | cmdKey))) { NSBeep(); return nil; }
        me.key = e.keyCode;
        me.mods = mods;
        [me finish];
        return nil;
    }];
}
@end

static void add_row(const uint8_t *label, size_t n, NSView *control) {
    NSTextField *l = [NSTextField labelWithString:text_of(label, n)];
    [g_grid addRowWithViews:@[l, control]];
}

void mac_form_begin(void) {
    @autoreleasepool {
        if (!g_form) g_form = [ZiForm new];
        g_trusted = AXIsProcessTrusted();
        g_grid = [NSGridView gridViewWithNumberOfColumns:2 rows:0];
        g_grid.rowSpacing = 14;
        g_grid.columnSpacing = 28;
        g_grid.rowAlignment = NSGridRowAlignmentFirstBaseline;
        [g_grid columnAtIndex:1].xPlacement = NSGridCellPlacementTrailing;
    }
}

void mac_form_switch(int32_t id, const uint8_t *label, size_t n, bool on) {
    @autoreleasepool {
        NSSwitch *s = [NSSwitch new];
        s.state = on ? NSControlStateValueOn : NSControlStateValueOff;
        s.tag = id;
        s.target = g_form;
        s.action = @selector(flipped:);
        s.accessibilityLabel = text_of(label, n);
        add_row(label, n, s);
        [g_grid rowAtIndex:g_grid.numberOfRows - 1].rowAlignment = NSGridRowAlignmentNone;
        [g_grid rowAtIndex:g_grid.numberOfRows - 1].yPlacement = NSGridCellPlacementCenter;
    }
}

// `options` are separated by newlines: a few become segments, a list becomes a menu.
void mac_form_choice(int32_t id, const uint8_t *label, size_t n, const uint8_t *options, size_t on, int32_t picked,
                     bool menu) {
    @autoreleasepool {
        NSArray<NSString *> *names = [text_of(options, on) componentsSeparatedByString:@"\n"];
        NSControl *c;
        if (menu) {
            NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            for (NSString *name in names) [p.menu addItemWithTitle:name action:nil keyEquivalent:@""];
            [p selectItemAtIndex:picked];
            [p.widthAnchor constraintLessThanOrEqualToConstant:240].active = YES;
            p.action = @selector(popup:);
            c = p;
        } else {
            NSSegmentedControl *s = [NSSegmentedControl segmentedControlWithLabels:names
                                        trackingMode:NSSegmentSwitchTrackingSelectOne target:nil action:@selector(segment:)];
            s.selectedSegment = picked;
            c = s;
        }
        c.tag = id;
        c.target = g_form;
        c.accessibilityLabel = text_of(label, n);
        add_row(label, n, c);
    }
}

void mac_form_shortcut(int32_t id, const uint8_t *label, size_t n, uint32_t key, uint32_t mods) {
    @autoreleasepool {
        ZiRecorder *r = [ZiRecorder buttonWithTitle:@"" target:nil action:@selector(record)];
        r.target = r;
        r.tag = id;
        r.key = key;
        r.mods = mods;
        [r showName];
        add_row(label, n, r);
    }
}

void mac_form_button(int32_t id, const uint8_t *label, size_t n, const uint8_t *title, size_t tn) {
    @autoreleasepool {
        NSButton *b = [NSButton buttonWithTitle:text_of(title, tn) target:g_form action:@selector(pressed:)];
        b.tag = id;
        add_row(label, n, b);
    }
}

// Puts the rows on a glass window and brings it to the front.
void mac_form_show(void) {
    @autoreleasepool {
        bool first = !g_window;
        if (first) {
            g_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView
                  backing:NSBackingStoreBuffered defer:NO];
            g_window.title = @"Zi";
            g_window.titlebarAppearsTransparent = YES;
            g_window.releasedWhenClosed = NO;
            g_window.delegate = g_form;
            g_window.movableByWindowBackground = YES;
            g_window.opaque = NO;
            g_window.backgroundColor = NSColor.clearColor;
        }
        NSView *content = [NSView new];
        g_grid.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:g_grid];
        [NSLayoutConstraint activateConstraints:@[
            [g_grid.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:28],
            [g_grid.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-28],
            [g_grid.topAnchor constraintEqualToAnchor:content.topAnchor constant:52],
            [g_grid.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-28],
            [g_grid.widthAnchor constraintGreaterThanOrEqualToConstant:380],
        ]];
        NSSize size = content.fittingSize;
        g_window.contentView = glass_around(content, 16); // the corner macOS gives a titled window
        set_look(g_window);
        [g_window setContentSize:size];
        if (first) [g_window center];
        [NSApp activate];
        [g_window makeKeyAndOrderFront:nil];
    }
}

bool mac_form_open(void) { return g_window.visible; }

// ---- downloads -----------------------------------------------------------------------------
// One at a time. Events: EV_LOADING with the percentage, then EV_LOADED with 1 or 0.

// Whether `d` has this git blob hash, which is how the repository it comes from names it.
static bool is_blob(NSData *d, NSString *sha) {
    char head[64];
    int n = snprintf(head, sizeof head, "blob %lu", (unsigned long)d.length) + 1; // with its NUL
    CC_SHA1_CTX c;
    unsigned char out[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Init(&c);
    CC_SHA1_Update(&c, head, n);
    CC_SHA1_Update(&c, d.bytes, (CC_LONG)d.length);
    CC_SHA1_Final(out, &c);
    NSMutableString *hex = [NSMutableString new];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", out[i]];
    return [hex isEqual:sha];
}

static NSData *gunzip(NSData *d) {
    z_stream z = {.next_in = (Bytef *)d.bytes, .avail_in = (uInt)d.length};
    if (inflateInit2(&z, 31) != Z_OK) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:d.length * 3 / 2];
    int e;
    do {
        if (z.total_out == out.length) out.length *= 2;
        z.next_out = (Bytef *)out.mutableBytes + z.total_out;
        z.avail_out = (uInt)(out.length - z.total_out);
        e = inflate(&z, Z_NO_FLUSH);
    } while (e == Z_OK);
    out.length = z.total_out;
    inflateEnd(&z);
    return e == Z_STREAM_END ? out : nil;
}

@interface ZiDownload : NSObject <NSURLSessionDownloadDelegate>
@property (copy) NSString *sha, *path;
@property int percent;
@property bool saved;
@end

static ZiDownload *g_download;
static NSURLSession *g_session;

@implementation ZiDownload
// Called off the main thread; a cancelled download has nothing more to say.
- (void)tell:(int32_t)event value:(int32_t)value {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_download == self) push_event(event, mac_now(), value);
    });
}
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didWriteData:(int64_t)n
    totalBytesWritten:(int64_t)done totalBytesExpectedToWrite:(int64_t)all {
    int p = all > 0 ? (int)(done * 100 / all) : 0;
    if (p == self.percent) return;
    self.percent = p;
    [self tell:EV_LOADING value:p];
}
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didFinishDownloadingToURL:(NSURL *)at {
    NSData *d = [NSData dataWithContentsOfURL:at];
    if (!d || !is_blob(d, self.sha)) return;
    NSData *model = gunzip(d);
    [NSFileManager.defaultManager createDirectoryAtPath:self.path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:nil];
    self.saved = model && [model writeToFile:self.path atomically:YES];
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e {
    [self tell:EV_LOADED value:self.saved];
}
@end

void mac_download_cancel(void) {
    [g_session invalidateAndCancel];
    g_session = nil;
    g_download = nil;
}

// Downloads a .gz, checks its hash and unpacks it to `to`.
void mac_download(const uint8_t *url, size_t un, const uint8_t *sha, size_t sn, const uint8_t *to, size_t tn) {
    @autoreleasepool {
        mac_download_cancel();
        g_download = [ZiDownload new];
        g_download.sha = text_of(sha, sn);
        g_download.path = text_of(to, tn);
        g_session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration
                                                  delegate:g_download delegateQueue:nil];
        [[g_session downloadTaskWithURL:[NSURL URLWithString:text_of(url, un)]] resume];
        [g_session finishTasksAndInvalidate];
    }
}

void mac_open(const uint8_t *path, size_t n) {
    @autoreleasepool { [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:text_of(path, n)]]; }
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
