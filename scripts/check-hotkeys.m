// Explicit desktop probe. Real registrations are held for milliseconds.
// Deliver Carbon events directly to this app. Never post system keystrokes.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <assert.h>

int32_t pinshot_hotkey_enable(int32_t, int32_t);
int32_t pinshot_hotkey_enable_spec(int32_t, int32_t);
void pinshot_hotkey_disable(void);
int32_t pinshot_hotkey_poll(void);

#define PINSHOT_HOTKEY_SIGNATURE ((UInt32)0x50534854u) // 'PSHT'
#define PINSHOT_HOTKEY_SPEC_VALID ((UInt32)0x10000u)
#define PINSHOT_HOTKEY_MOD_CMD ((UInt32)0x100u)
#define PINSHOT_HOTKEY_MOD_SHIFT ((UInt32)0x200u)
#define PINSHOT_HOTKEY_MOD_OPT ((UInt32)0x400u)
#define PINSHOT_HOTKEY_MOD_CTRL ((UInt32)0x800u)
#define PINSHOT_HOTKEY_KEYCODE_MASK ((UInt32)0xFFu)

static UInt32 keySpec(UInt32 mods, UInt32 keycode) {
    return PINSHOT_HOTKEY_SPEC_VALID | (mods & 0x0F00u)
        | (keycode & PINSHOT_HOTKEY_KEYCODE_MASK);
}

static void sendKey(UInt32 kind, UInt32 spec) {
    EventRef event = NULL;
    EventHotKeyID key = {PINSHOT_HOTKEY_SIGNATURE, spec};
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

        // Legacy letter API registers Command+Shift+<letter> packed as a KeySpec.
        const UInt32 legacyMods = PINSHOT_HOTKEY_MOD_CMD | PINSHOT_HOTKEY_MOD_SHIFT;
        UInt32 gSpec = keySpec(legacyMods, kVK_ANSI_G);
        UInt32 hSpec = keySpec(legacyMods, kVK_ANSI_H);

        assert(pinshot_hotkey_enable('G', 'H') == 0);
        assert(pinshot_hotkey_enable('G', 'H') == 0);
        sendKey(kEventHotKeyPressed, gSpec);
        sendKey(kEventHotKeyPressed, gSpec);
        assert(pinshot_hotkey_poll() == 1 && !pinshot_hotkey_poll());
        sendKey(kEventHotKeyReleased, gSpec);
        assert(pinshot_hotkey_enable('L', 'K') != 0);
        sendKey(kEventHotKeyPressed, hSpec);
        assert(pinshot_hotkey_poll() == 2);
        sendKey(kEventHotKeyReleased, hSpec);
        assert(pinshot_hotkey_enable('H', 'G') == 0);
        sendKey(kEventHotKeyPressed, gSpec);
        assert(pinshot_hotkey_poll() == 2);
        sendKey(kEventHotKeyPressed, hSpec);
        pinshot_hotkey_disable();
        assert(!pinshot_hotkey_poll());
        assert(UnregisterEventHotKey(conflict) == noErr);
        assert(pinshot_hotkey_enable('L', 'K') == 0);
        pinshot_hotkey_disable();

        // Direct KeySpec API: custom modifier combo and function key.
        UInt32 comboSpec = keySpec(PINSHOT_HOTKEY_MOD_CMD | PINSHOT_HOTKEY_MOD_OPT,
                                   kVK_ANSI_J);
        UInt32 functionSpec = keySpec(0u, kVK_F6);
        assert(pinshot_hotkey_enable_spec(comboSpec, functionSpec) == 0);
        assert(pinshot_hotkey_enable_spec(comboSpec, functionSpec) == 0);
        sendKey(kEventHotKeyPressed, comboSpec);
        sendKey(kEventHotKeyPressed, comboSpec);
        assert(pinshot_hotkey_poll() == 1 && !pinshot_hotkey_poll());
        sendKey(kEventHotKeyReleased, comboSpec);
        sendKey(kEventHotKeyPressed, functionSpec);
        sendKey(kEventHotKeyPressed, functionSpec);
        assert(pinshot_hotkey_poll() == 2 && !pinshot_hotkey_poll());
        sendKey(kEventHotKeyReleased, functionSpec);
        assert(pinshot_hotkey_enable_spec(functionSpec, comboSpec) == 0);
        sendKey(kEventHotKeyPressed, comboSpec);
        assert(pinshot_hotkey_poll() == 2);
        assert(pinshot_hotkey_enable_spec(comboSpec, functionSpec) == 0);
        assert(!pinshot_hotkey_poll());
        pinshot_hotkey_disable();
        assert(!pinshot_hotkey_poll());

        // Disable must unregister cleanly: another owner can claim the same combo.
        EventHotKeyRef verify = NULL;
        EventHotKeyID verifyId = {0x54455354, 2};
        assert(RegisterEventHotKey(kVK_ANSI_J, cmdKey | optionKey, verifyId,
                                   GetApplicationEventTarget(), 0, &verify) == noErr);
        assert(UnregisterEventHotKey(verify) == noErr);

        puts("ok: Carbon hotkeys, repeat suppression, conflict rollback, swap, spec API and release");
    }
}
