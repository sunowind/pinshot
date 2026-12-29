// Explicit desktop probe. Real registrations are held for milliseconds.
// Deliver Carbon events directly to this app. Never post system keystrokes.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <assert.h>

int32_t pinshot_hotkey_enable(int32_t, int32_t);
void pinshot_hotkey_disable(void);
int32_t pinshot_hotkey_poll(void);

static void sendKey(UInt32 kind, UInt32 letter) {
    EventRef event = NULL;
    EventHotKeyID key = {0x50534854, letter};
    assert(CreateEvent(NULL, kEventClassKeyboard, kind, GetCurrentEventTime(),
                       kEventAttributeNone, &event) == noErr);
    assert(SetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                             sizeof(key), &key) == noErr);
    assert(SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr);
    ReleaseEvent(event);
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        EventHotKeyRef conflict = NULL;
        EventHotKeyID owner = {0x54455354, 1};
        assert(RegisterEventHotKey(kVK_ANSI_K, cmdKey | shiftKey, owner,
                                   GetApplicationEventTarget(), 0, &conflict) == noErr);
        assert(pinshot_hotkey_enable('G', 'H') == 0);
        assert(pinshot_hotkey_enable('G', 'H') == 0);
        sendKey(kEventHotKeyPressed, 'G');
        sendKey(kEventHotKeyPressed, 'G');
        assert(pinshot_hotkey_poll() == 1 && !pinshot_hotkey_poll());
        sendKey(kEventHotKeyReleased, 'G');
        assert(pinshot_hotkey_enable('L', 'K') != 0);
        sendKey(kEventHotKeyPressed, 'H');
        assert(pinshot_hotkey_poll() == 2);
        sendKey(kEventHotKeyReleased, 'H');
        assert(pinshot_hotkey_enable('H', 'G') == 0);
        sendKey(kEventHotKeyPressed, 'G');
        assert(pinshot_hotkey_poll() == 2);
        sendKey(kEventHotKeyPressed, 'H');
        pinshot_hotkey_disable();
        assert(!pinshot_hotkey_poll());
        assert(UnregisterEventHotKey(conflict) == noErr);
        assert(pinshot_hotkey_enable('L', 'K') == 0);
        pinshot_hotkey_disable();
        puts("ok: Carbon hotkeys, repeat suppression, conflict rollback, swap and release");
    }
}
