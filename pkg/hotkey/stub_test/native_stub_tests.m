// Offline stub tests for pkg/hotkey/native.m.
//
// native.m is compiled against stub_test/Carbon/Carbon.h and the fake Carbon functions below.
// No Carbon framework is linked and no real global hotkey, keyboard event, screenshot or
// clipboard operation can occur.

#include <Carbon/Carbon.h>

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int32_t pinshot_hotkey_enable(int32_t capture, int32_t clipboard);
extern void pinshot_hotkey_disable(void);
extern int32_t pinshot_hotkey_poll(void);

#define OK_CODE 0
#define ERR_INVALID 1
#define ERR_DUPLICATE 2
#define ERR_CONFLICT 3
#define ERR_SETUP 4

struct PinshotFakeEvent {
    UInt32 cls;
    UInt32 kind;
    EventHotKeyID hotkey;
};

typedef struct FakeRegistration {
    int used;
    uintptr_t handle;
    UInt32 key_code;
    UInt32 modifiers;
    EventHotKeyID id;
} FakeRegistration;

#define MAX_FAKE_REGS 16

static EventHandlerUPP g_handler = NULL;
static FakeRegistration g_regs[MAX_FAKE_REGS];
static uintptr_t g_next_handle = 1u;

static uint64_t g_install_calls = 0u;
static uint64_t g_remove_calls = 0u;
static uint64_t g_register_calls = 0u;
static uint64_t g_unregister_calls = 0u;

static int g_fail_install = 0;
static int g_fail_register = 0;
static int32_t g_conflict_letter = 0;

static int reg_count(void) {
    int count = 0;
    for (int i = 0; i < MAX_FAKE_REGS; i++) {
        if (g_regs[i].used) count++;
    }
    return count;
}

static FakeRegistration *find_reg_by_letter(int32_t letter) {
    for (int i = 0; i < MAX_FAKE_REGS; i++) {
        if (g_regs[i].used && g_regs[i].id.id == (UInt32)letter) {
            return &g_regs[i];
        }
    }
    return NULL;
}

static int has_letter(int32_t letter) {
    return find_reg_by_letter(letter) != NULL;
}

EventTargetRef GetApplicationEventTarget(void) {
    static int target = 0;
    return &target;
}

OSStatus InstallEventHandler(EventTargetRef target, EventHandlerUPP handler, ItemCount count,
                             const EventTypeSpec *list, void *userData, EventHandlerRef *outRef) {
    (void)target;
    (void)list;
    (void)userData;
    g_install_calls++;
    if (g_fail_install || handler == NULL || count < 2u || outRef == NULL) {
        return -1;
    }
    if (g_handler != NULL) {
        return -1;
    }
    g_handler = handler;
    *outRef = (EventHandlerRef)(uintptr_t)0x1u;
    return noErr;
}

OSStatus RemoveEventHandler(EventHandlerRef ref) {
    if (g_handler == NULL || ref != (EventHandlerRef)(uintptr_t)0x1u) {
        return -1;
    }
    g_handler = NULL;
    g_remove_calls++;
    return noErr;
}

OSStatus RegisterEventHotKey(UInt32 keyCode, UInt32 modifiers, EventHotKeyID hotkeyID,
                             EventTargetRef target, OptionBits options, EventHotKeyRef *outRef) {
    (void)target;
    (void)options;
    g_register_calls++;
    if (g_fail_register) return -1;
    if (g_conflict_letter != 0 && hotkeyID.id == (UInt32)g_conflict_letter) {
        return eventHotKeyExistsErr;
    }
    for (int i = 0; i < MAX_FAKE_REGS; i++) {
        if (g_regs[i].used && g_regs[i].key_code == keyCode && g_regs[i].modifiers == modifiers) {
            return eventHotKeyExistsErr;
        }
    }
    for (int i = 0; i < MAX_FAKE_REGS; i++) {
        if (!g_regs[i].used) {
            uintptr_t handle = g_next_handle++;
            g_regs[i].used = 1;
            g_regs[i].handle = handle;
            g_regs[i].key_code = keyCode;
            g_regs[i].modifiers = modifiers;
            g_regs[i].id = hotkeyID;
            *outRef = (EventHotKeyRef)handle;
            return noErr;
        }
    }
    return -1;
}

OSStatus UnregisterEventHotKey(EventHotKeyRef ref) {
    g_unregister_calls++;
    for (int i = 0; i < MAX_FAKE_REGS; i++) {
        if (g_regs[i].used && g_regs[i].handle == (uintptr_t)ref) {
            memset(&g_regs[i], 0, sizeof(g_regs[i]));
            return noErr;
        }
    }
    return -1;
}

UInt32 GetEventClass(EventRef event) {
    return event ? event->cls : 0u;
}

UInt32 GetEventKind(EventRef event) {
    return event ? event->kind : 0u;
}

OSStatus GetEventParameter(EventRef event, UInt32 name, UInt32 desiredType, void *actualType,
                           UInt32 bufferSize, UInt32 *actualSize, void *data) {
    (void)actualType;
    if (event == NULL || name != kEventParamDirectObject || desiredType != typeEventHotKeyID
        || data == NULL || bufferSize < sizeof(EventHotKeyID)) {
        return -1;
    }
    memcpy(data, &event->hotkey, sizeof(EventHotKeyID));
    if (actualSize != NULL) *actualSize = sizeof(EventHotKeyID);
    return noErr;
}

static OSStatus fire_kind(UInt32 kind, UInt32 signature, int32_t letter) {
    if (g_handler == NULL) return -1;
    struct PinshotFakeEvent event;
    event.cls = kEventClassKeyboard;
    event.kind = kind;
    event.hotkey.signature = signature;
    event.hotkey.id = (UInt32)letter;
    return g_handler(NULL, &event, NULL);
}

static void press(int32_t letter) {
    assert(fire_kind(kEventHotKeyPressed, (UInt32)0x50534854u, letter) == noErr);
}

static void release(int32_t letter) {
    assert(fire_kind(kEventHotKeyReleased, (UInt32)0x50534854u, letter) == noErr);
}

int main(void) {
    // Idle and disable are safe before any registration.
    assert(pinshot_hotkey_poll() == 0);
    pinshot_hotkey_disable();
    assert(g_install_calls == 0u && g_register_calls == 0u);

    // Invalid and duplicate letters touch nothing.
    assert(pinshot_hotkey_enable('a', 'B') == ERR_INVALID);
    assert(pinshot_hotkey_enable('A', 'b') == ERR_INVALID);
    assert(pinshot_hotkey_enable('A', 'A') == ERR_DUPLICATE);
    assert(g_install_calls == 0u && reg_count() == 0 && g_handler == NULL);

    // First enable installs one handler and registers cmd+shift A/B.
    assert(pinshot_hotkey_enable('A', 'B') == OK_CODE);
    assert(g_install_calls == 1u && g_handler != NULL);
    assert(reg_count() == 2);
    assert(g_register_calls == 2u && g_unregister_calls == 0u);
    FakeRegistration *ra = find_reg_by_letter('A');
    FakeRegistration *rb = find_reg_by_letter('B');
    assert(ra != NULL && rb != NULL);
    assert(ra->key_code == kVK_ANSI_A && ra->modifiers == (cmdKey | shiftKey));
    assert(rb->key_code == kVK_ANSI_B && rb->modifiers == (cmdKey | shiftKey));

    // Repeated enable of the active pair is idempotent and preserves queued presses.
    press('A');
    assert(pinshot_hotkey_enable('A', 'B') == OK_CODE);
    assert(g_install_calls == 1u && g_register_calls == 2u && g_unregister_calls == 0u);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 0);
    release('A');

    // Long-press repeats are ignored until release.
    press('A');
    press('A');
    press('A');
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 0);
    release('A');
    press('A');
    assert(pinshot_hotkey_poll() == 1);
    release('A');

    press('B');
    press('B');
    assert(pinshot_hotkey_poll() == 2);
    assert(pinshot_hotkey_poll() == 0);
    release('B');
    press('B');
    assert(pinshot_hotkey_poll() == 2);
    release('B');

    // Queue is FIFO and bounded.
    press('A');
    release('A');
    press('B');
    release('B');
    press('A');
    release('A');
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 0);

    for (int i = 0; i < 40; i++) {
        press('A');
        release('A');
    }
    int queued = 0;
    while (pinshot_hotkey_poll() != 0) queued++;
    assert(queued == 32);

    // Failed change keeps old pair, registrations, handler and queued press.
    press('A');
    g_conflict_letter = 'D';
    assert(pinshot_hotkey_enable('C', 'D') == ERR_CONFLICT);
    assert(g_handler != NULL && reg_count() == 2);
    assert(has_letter('A') && has_letter('B'));
    assert(!has_letter('C') && !has_letter('D'));
    assert(pinshot_hotkey_poll() == 1);
    release('A');
    g_conflict_letter = 0;
    press('B');
    assert(pinshot_hotkey_poll() == 2);
    release('B');

    // Generic registration setup failure also keeps old pair.
    g_fail_register = 1;
    assert(pinshot_hotkey_enable('C', 'D') == ERR_SETUP);
    assert(g_handler != NULL && has_letter('A') && has_letter('B') && reg_count() == 2);
    g_fail_register = 0;

    // Successful change reuses overlap A, registers D, unregisters B and clears old queue.
    press('B');
    assert(pinshot_hotkey_enable('A', 'D') == OK_CODE);
    assert(pinshot_hotkey_poll() == 0);
    assert(reg_count() == 2 && has_letter('A') && has_letter('D') && !has_letter('B'));
    press('A');
    release('A');
    press('D');
    release('D');
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);

    // Swapping roles reuses both registrations and maps letters to their new actions.
    uint64_t reg_calls_before = g_register_calls;
    uint64_t unreg_calls_before = g_unregister_calls;
    assert(pinshot_hotkey_enable('D', 'A') == OK_CODE);
    assert(g_register_calls == reg_calls_before && g_unregister_calls == unreg_calls_before);
    press('D');
    release('D');
    press('A');
    release('A');
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);

    // Events for foreign signatures or unregistered letters are ignored.
    // The swapped pair maps A to clipboard and D to capture.
    press('A');
    assert(pinshot_hotkey_poll() == 2);
    release('A');
    fire_kind(kEventHotKeyPressed, (UInt32)0x58585858u, (int32_t)'A');
    assert(pinshot_hotkey_poll() == 0);
    fire_kind(kEventHotKeyPressed, (UInt32)0x50534854u, (int32_t)'Z');
    assert(pinshot_hotkey_poll() == 0);

    // Disable unregisters, removes the handler and drops queued presses.
    press('D');
    pinshot_hotkey_disable();
    assert(pinshot_hotkey_poll() == 0);
    assert(g_handler == NULL && reg_count() == 0);
    assert(fire_kind(kEventHotKeyPressed, (UInt32)0x50534854u, (int32_t)'D') == -1);
    assert(pinshot_hotkey_poll() == 0);
    pinshot_hotkey_disable(); // idempotent
    assert(g_handler == NULL && reg_count() == 0);

    // Handler installation failure reports setup error and leaves no registrations.
    g_fail_install = 1;
    assert(pinshot_hotkey_enable('A', 'B') == ERR_SETUP);
    assert(g_handler == NULL && reg_count() == 0);
    g_fail_install = 0;

    // First-enable registration conflict rolls back the earlier key and handler.
    g_conflict_letter = 'B';
    assert(pinshot_hotkey_enable('A', 'B') == ERR_CONFLICT);
    assert(g_handler == NULL && reg_count() == 0);
    g_conflict_letter = 0;

    // Re-enable after disable starts clean and works normally.
    assert(pinshot_hotkey_enable('A', 'B') == OK_CODE);
    assert(g_handler != NULL && reg_count() == 2);
    press('A');
    assert(pinshot_hotkey_poll() == 1);
    press('B');
    assert(pinshot_hotkey_poll() == 2);
    release('A');
    release('B');
    pinshot_hotkey_disable();
    assert(g_handler == NULL && reg_count() == 0);

    printf("ok: native.m stub tests passed (handler installs %llu, removes %llu, registrations %llu, unregistrations %llu)\n",
           (unsigned long long)g_install_calls, (unsigned long long)g_remove_calls,
           (unsigned long long)g_register_calls, (unsigned long long)g_unregister_calls);
    return 0;
}
