// Local regression for the private registration state machine. No event is
// posted to the OS, applications or input queues. Run with Etch closed.
#import "../../crates/etch-platform/src/hotkey.m"
#include <assert.h>
#include <stdio.h>

static int calls;
static void count_press(void) { ++calls; }

static OSStatus check(UInt32 id, UInt32 kind) {
    EventRef record = NULL;
    assert(CreateEvent(NULL, kEventClassKeyboard, kind, 0, 0, &record) == noErr);
    EventHotKeyID tag = {signature, id};
    assert(SetEventParameter(record, kEventParamDirectObject, typeEventHotKeyID,
                             sizeof(tag), &tag) == noErr);
    OSStatus result = receive_hotkey(NULL, record, NULL);
    ReleaseEvent(record);
    return result;
}

int main(void) {
    @autoreleasepool {
        void *first = etch_hotkey_bind(false, count_press);
        if (!first) return 2;
        UInt32 original = generation;
        assert(check(original, kEventHotKeyReleased) == eventNotHandledErr);
        assert(check(original, kEventHotKeyPressed) == noErr && calls == 1);
        EventHotKeyRef conflict = NULL;
        EventHotKeyID other = {0x4374726C, 1};
        if (RegisterEventHotKey(kVK_ANSI_5, controlKey | shiftKey, other,
                                GetApplicationEventTarget(), kEventHotKeyExclusive,
                                &conflict) != noErr) {
            etch_hotkey_release(first);
            return 2;
        }
        assert(!etch_hotkey_bind(true, count_press));
        assert(active == first && generation == original);
        assert(check(original, kEventHotKeyPressed) == noErr && calls == 2);
        assert(UnregisterEventHotKey(conflict) == noErr);
        void *second = etch_hotkey_bind(true, count_press);
        assert(second && active == second);
        etch_hotkey_release(first);
        assert(check(original, kEventHotKeyPressed) == eventNotHandledErr);
        assert(check(generation, kEventHotKeyPressed) == noErr && calls == 3);
        etch_hotkey_release(second);
        assert(!active && !pressed && !handler);
        assert(check(generation, kEventHotKeyPressed) == eventNotHandledErr);
        first = etch_hotkey_bind(false, count_press);
        assert(first && generation != original);
        etch_hotkey_release(first);
        puts("passed: press, release filtering, conflict, switch, stale event, cleanup and rebind");
    }
}
