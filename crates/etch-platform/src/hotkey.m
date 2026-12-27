#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>

// Carbon registrations and handlers run on the main event loop. A shared
// registration can succeed even when an exclusive owner consumes the key.
typedef void (*EtchShortcut)(void);
static const OSType signature = 0x45746368; // Etch
static EventHandlerRef handler;
static EventHotKeyRef active;
static UInt32 generation;
static EtchShortcut pressed;

static OSStatus receive_hotkey(__unused EventHandlerCallRef next, EventRef event,
                               __unused void *context) {
    EventHotKeyID tag;
    if (!active || GetEventClass(event) != kEventClassKeyboard ||
        GetEventKind(event) != kEventHotKeyPressed ||
        GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                          sizeof(tag), NULL, &tag) != noErr ||
        tag.signature != signature || tag.id != generation) {
        return eventNotHandledErr;
    }
    pressed();
    return noErr;
}

void *etch_hotkey_bind(bool alternate, EtchShortcut callback) {
    if (!NSThread.isMainThread || !callback) return NULL;
    if (!handler) {
        EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
        if (InstallEventHandler(GetApplicationEventTarget(), receive_hotkey, 1,
                                &spec, NULL, &handler) != noErr) return NULL;
    }
    // Reserve first. A failed switch leaves the original token and handler
    // intact. Ignore any queued notifications with an older generation.
    EventHotKeyID tag = {signature, generation + 1};
    EventHotKeyRef token = NULL;
    OSStatus status = RegisterEventHotKey(
        alternate ? kVK_ANSI_5 : kVK_Space,
        alternate ? (controlKey | shiftKey) : optionKey,
        tag, GetApplicationEventTarget(), kEventHotKeyExclusive, &token);
    if (status != noErr || !token) {
        if (token) UnregisterEventHotKey(token);
        if (!active) {
            RemoveEventHandler(handler);
            handler = NULL;
        }
        return NULL;
    }
    generation = tag.id;
    active = token;
    pressed = callback;
    return token;
}

void etch_hotkey_release(void *token) {
    if (!token || !NSThread.isMainThread) return;
    if (active == token) {
        active = NULL;
        pressed = NULL;
        RemoveEventHandler(handler);
        handler = NULL;
    }
    UnregisterEventHotKey(token);
}
