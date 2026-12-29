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
extern int32_t pinshot_hotkey_enable_spec(int32_t capture_spec, int32_t clipboard_spec);
extern void pinshot_hotkey_disable(void);
extern int32_t pinshot_hotkey_poll(void);

#define OK_CODE 0
#define ERR_INVALID 1
#define ERR_DUPLICATE 2
#define ERR_CONFLICT 3
#define ERR_SETUP 4

#define SPEC_VALID 0x10000
#define MOD_CMD 0x100
#define MOD_SHIFT 0x200
#define MOD_OPT 0x400
#define MOD_CTRL 0x800

static int32_t make_spec(int32_t keycode, int32_t mods) {
    return (int32_t)(SPEC_VALID | mods | (keycode & 0xFF));
}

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
static int32_t g_conflict_spec = 0;

static int reg_count(void) {
    int count = 0;
    for (int i = 0; i < MAX_FAKE_REGS; i++) {
        if (g_regs[i].used) count++;
    }
    return count;
}

static FakeRegistration *find_reg_by_spec(int32_t spec) {
    for (int i = 0; i < MAX_FAKE_REGS; i++) {
        if (g_regs[i].used && g_regs[i].id.id == (UInt32)spec) {
            return &g_regs[i];
        }
    }
    return NULL;
}

static int has_spec(int32_t spec) {
    return find_reg_by_spec(spec) != NULL;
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
    if (g_conflict_spec != 0 && hotkeyID.id == (UInt32)g_conflict_spec) {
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

static OSStatus fire_kind(UInt32 kind, UInt32 signature, int32_t spec) {
    if (g_handler == NULL) return -1;
    struct PinshotFakeEvent event;
    event.cls = kEventClassKeyboard;
    event.kind = kind;
    event.hotkey.signature = signature;
    event.hotkey.id = (UInt32)spec;
    return g_handler(NULL, &event, NULL);
}

static void press(int32_t spec) {
    assert(fire_kind(kEventHotKeyPressed, (UInt32)0x50534854u, spec) == noErr);
}

static void release(int32_t spec) {
    assert(fire_kind(kEventHotKeyReleased, (UInt32)0x50534854u, spec) == noErr);
}

int main(void) {
    const int32_t spec_a = make_spec(kVK_ANSI_A, MOD_CMD | MOD_SHIFT);
    const int32_t spec_b = make_spec(kVK_ANSI_B, MOD_CMD | MOD_SHIFT);
    const int32_t spec_c = make_spec(kVK_ANSI_C, MOD_CMD | MOD_SHIFT);
    const int32_t spec_d = make_spec(kVK_ANSI_D, MOD_CMD | MOD_SHIFT);
    const int32_t spec_z = make_spec(kVK_ANSI_Z, MOD_CMD | MOD_SHIFT);

    // Idle and disable are safe before any registration.
    assert(pinshot_hotkey_poll() == 0);
    pinshot_hotkey_disable();
    assert(g_install_calls == 0u && g_register_calls == 0u);

    // Invalid and duplicate letters touch nothing.
    assert(pinshot_hotkey_enable('a', 'B') == ERR_INVALID);
    assert(pinshot_hotkey_enable('A', 'b') == ERR_INVALID);
    assert(pinshot_hotkey_enable('A', 'A') == ERR_DUPLICATE);

    // Invalid specs touch nothing either.
    assert(pinshot_hotkey_enable_spec(MOD_CMD | kVK_ANSI_A, spec_b) == ERR_INVALID);
    assert(pinshot_hotkey_enable_spec(spec_a, 0) == ERR_INVALID);
    assert(pinshot_hotkey_enable_spec(-1, spec_b) == ERR_INVALID);
    assert(pinshot_hotkey_enable_spec(make_spec(kVK_ANSI_A, 0), spec_b) == ERR_INVALID);
    assert(pinshot_hotkey_enable_spec(make_spec(kVK_ANSI_A, MOD_SHIFT), spec_b) == ERR_INVALID);
    assert(pinshot_hotkey_enable_spec(make_spec(0x7F, MOD_CMD), spec_b) == ERR_INVALID);
    assert(pinshot_hotkey_enable_spec((int32_t)(SPEC_VALID | 0x1000 | MOD_CMD | kVK_ANSI_A),
                                      spec_b) == ERR_INVALID);
    assert(pinshot_hotkey_enable_spec(spec_a, spec_a) == ERR_DUPLICATE);
    assert(g_install_calls == 0u && g_register_calls == 0u && reg_count() == 0
           && g_handler == NULL);

    // First enable installs one handler and registers cmd+shift A/B.
    assert(pinshot_hotkey_enable('A', 'B') == OK_CODE);
    assert(g_install_calls == 1u && g_handler != NULL);
    assert(reg_count() == 2);
    assert(g_register_calls == 2u && g_unregister_calls == 0u);
    FakeRegistration *ra = find_reg_by_spec(spec_a);
    FakeRegistration *rb = find_reg_by_spec(spec_b);
    assert(ra != NULL && rb != NULL);
    assert(ra->key_code == kVK_ANSI_A && ra->modifiers == (cmdKey | shiftKey));
    assert(rb->key_code == kVK_ANSI_B && rb->modifiers == (cmdKey | shiftKey));

    // Repeated enable of the active pair is idempotent and preserves queued presses.
    press(spec_a);
    assert(pinshot_hotkey_enable('A', 'B') == OK_CODE);
    assert(g_install_calls == 1u && g_register_calls == 2u && g_unregister_calls == 0u);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 0);
    release(spec_a);

    // Long-press repeats are ignored until release.
    press(spec_a);
    press(spec_a);
    press(spec_a);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 0);
    release(spec_a);
    press(spec_a);
    assert(pinshot_hotkey_poll() == 1);
    release(spec_a);

    press(spec_b);
    press(spec_b);
    assert(pinshot_hotkey_poll() == 2);
    assert(pinshot_hotkey_poll() == 0);
    release(spec_b);
    press(spec_b);
    assert(pinshot_hotkey_poll() == 2);
    release(spec_b);

    // Queue is FIFO and bounded.
    press(spec_a);
    release(spec_a);
    press(spec_b);
    release(spec_b);
    press(spec_a);
    release(spec_a);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 0);

    for (int i = 0; i < 40; i++) {
        press(spec_a);
        release(spec_a);
    }
    int queued = 0;
    while (pinshot_hotkey_poll() != 0) queued++;
    assert(queued == 32);

    // Failed change keeps old pair, registrations, handler and queued press.
    press(spec_a);
    g_conflict_spec = spec_d;
    assert(pinshot_hotkey_enable('C', 'D') == ERR_CONFLICT);
    assert(g_handler != NULL && reg_count() == 2);
    assert(has_spec(spec_a) && has_spec(spec_b));
    assert(!has_spec(spec_c) && !has_spec(spec_d));
    assert(pinshot_hotkey_poll() == 1);
    release(spec_a);
    g_conflict_spec = 0;
    press(spec_b);
    assert(pinshot_hotkey_poll() == 2);
    release(spec_b);

    // Generic registration setup failure also keeps old pair.
    g_fail_register = 1;
    assert(pinshot_hotkey_enable('C', 'D') == ERR_SETUP);
    assert(g_handler != NULL && has_spec(spec_a) && has_spec(spec_b) && reg_count() == 2);
    g_fail_register = 0;

    // Successful change reuses overlap A, registers D, unregisters B and clears old queue.
    press(spec_b);
    assert(pinshot_hotkey_enable('A', 'D') == OK_CODE);
    assert(pinshot_hotkey_poll() == 0);
    assert(reg_count() == 2 && has_spec(spec_a) && has_spec(spec_d) && !has_spec(spec_b));
    press(spec_a);
    release(spec_a);
    press(spec_d);
    release(spec_d);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);

    // Swapping roles reuses both registrations and maps specs to their new actions.
    uint64_t reg_calls_before = g_register_calls;
    uint64_t unreg_calls_before = g_unregister_calls;
    assert(pinshot_hotkey_enable('D', 'A') == OK_CODE);
    assert(g_register_calls == reg_calls_before && g_unregister_calls == unreg_calls_before);
    press(spec_d);
    release(spec_d);
    press(spec_a);
    release(spec_a);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);

    // Events for foreign signatures or unregistered specs are ignored.
    // The swapped pair maps A to clipboard and D to capture.
    press(spec_a);
    assert(pinshot_hotkey_poll() == 2);
    release(spec_a);
    fire_kind(kEventHotKeyPressed, (UInt32)0x58585858u, spec_a);
    assert(pinshot_hotkey_poll() == 0);
    fire_kind(kEventHotKeyPressed, (UInt32)0x50534854u, spec_z);
    assert(pinshot_hotkey_poll() == 0);

    // Disable unregisters, removes the handler and drops queued presses.
    press(spec_d);
    pinshot_hotkey_disable();
    assert(pinshot_hotkey_poll() == 0);
    assert(g_handler == NULL && reg_count() == 0);
    assert(fire_kind(kEventHotKeyPressed, (UInt32)0x50534854u, spec_d) == -1);
    assert(pinshot_hotkey_poll() == 0);
    pinshot_hotkey_disable(); // idempotent
    assert(g_handler == NULL && reg_count() == 0);

    // Handler installation failure reports setup error and leaves no registrations.
    g_fail_install = 1;
    assert(pinshot_hotkey_enable('A', 'B') == ERR_SETUP);
    assert(g_handler == NULL && reg_count() == 0);
    g_fail_install = 0;

    // First-enable registration conflict rolls back the earlier key and handler.
    g_conflict_spec = spec_b;
    assert(pinshot_hotkey_enable('A', 'B') == ERR_CONFLICT);
    assert(g_handler == NULL && reg_count() == 0);
    g_conflict_spec = 0;

    // Re-enable after disable starts clean and works normally.
    assert(pinshot_hotkey_enable('A', 'B') == OK_CODE);
    assert(g_handler != NULL && reg_count() == 2);
    press(spec_a);
    assert(pinshot_hotkey_poll() == 1);
    press(spec_b);
    assert(pinshot_hotkey_poll() == 2);
    release(spec_a);
    release(spec_b);
    pinshot_hotkey_disable();
    assert(g_handler == NULL && reg_count() == 0);

    // New spec API: F1 without modifiers and Option+A are valid.
    const int32_t spec_f1 = make_spec(kVK_F1, 0);
    const int32_t spec_opt_a = make_spec(kVK_ANSI_A, MOD_OPT);
    const int32_t spec_cmd_a = make_spec(kVK_ANSI_A, MOD_CMD);
    uint64_t installs_before = g_install_calls;
    assert(pinshot_hotkey_enable_spec(spec_f1, spec_opt_a) == OK_CODE);
    assert(g_install_calls == installs_before + 1u && g_handler != NULL);
    assert(reg_count() == 2 && has_spec(spec_f1) && has_spec(spec_opt_a));
    FakeRegistration *rf1 = find_reg_by_spec(spec_f1);
    FakeRegistration *roa = find_reg_by_spec(spec_opt_a);
    assert(rf1 != NULL && rf1->key_code == kVK_F1 && rf1->modifiers == 0u);
    assert(roa != NULL && roa->key_code == kVK_ANSI_A && roa->modifiers == optionKey);

    // F-key long-press suppression and modifier mapping both work.
    press(spec_f1);
    press(spec_f1);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 0);
    release(spec_f1);
    press(spec_opt_a);
    assert(pinshot_hotkey_poll() == 2);
    release(spec_opt_a);

    // Same key with a different modifier is a distinct registration.
    assert(pinshot_hotkey_enable_spec(spec_cmd_a, spec_opt_a) == OK_CODE);
    assert(reg_count() == 2 && has_spec(spec_cmd_a) && has_spec(spec_opt_a)
           && !has_spec(spec_f1));
    FakeRegistration *rca = find_reg_by_spec(spec_cmd_a);
    assert(rca != NULL && rca->key_code == kVK_ANSI_A && rca->modifiers == cmdKey);
    press(spec_cmd_a);
    release(spec_cmd_a);
    press(spec_opt_a);
    release(spec_opt_a);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);

    // All four modifiers map to Carbon and Shift-only is valid for F12.
    const int32_t spec_all = make_spec(kVK_ANSI_1, MOD_CMD | MOD_SHIFT | MOD_OPT | MOD_CTRL);
    const int32_t spec_shift_f12 = make_spec(kVK_F12, MOD_SHIFT);
    uint64_t reg_before_all = g_register_calls;
    uint64_t unreg_before_all = g_unregister_calls;
    assert(pinshot_hotkey_enable_spec(spec_all, spec_shift_f12) == OK_CODE);
    assert(g_register_calls == reg_before_all + 2u
           && g_unregister_calls == unreg_before_all + 2u);
    assert(reg_count() == 2 && has_spec(spec_all) && has_spec(spec_shift_f12));
    FakeRegistration *rall = find_reg_by_spec(spec_all);
    FakeRegistration *rf12 = find_reg_by_spec(spec_shift_f12);
    assert(rall != NULL && rall->key_code == kVK_ANSI_1
           && rall->modifiers == (cmdKey | shiftKey | optionKey | controlKey));
    assert(rf12 != NULL && rf12->key_code == kVK_F12 && rf12->modifiers == shiftKey);

    // Failed spec change preserves active specs and queued presses.
    press(spec_all);
    const int32_t spec_space = make_spec(kVK_Space, MOD_CMD);
    const int32_t spec_opt_m = make_spec(kVK_ANSI_M, MOD_OPT);
    g_conflict_spec = spec_space;
    assert(pinshot_hotkey_enable_spec(spec_opt_m, spec_space) == ERR_CONFLICT);
    assert(g_handler != NULL && reg_count() == 2);
    assert(has_spec(spec_all) && has_spec(spec_shift_f12));
    assert(!has_spec(spec_opt_m) && !has_spec(spec_space));
    assert(pinshot_hotkey_poll() == 1);
    release(spec_all);
    g_conflict_spec = 0;

    // Swapping generic specs reuses registrations and remaps actions.
    reg_calls_before = g_register_calls;
    unreg_calls_before = g_unregister_calls;
    assert(pinshot_hotkey_enable_spec(spec_shift_f12, spec_all) == OK_CODE);
    assert(g_register_calls == reg_calls_before && g_unregister_calls == unreg_calls_before);
    press(spec_shift_f12);
    release(spec_shift_f12);
    press(spec_all);
    release(spec_all);
    assert(pinshot_hotkey_poll() == 1);
    assert(pinshot_hotkey_poll() == 2);

    pinshot_hotkey_disable();
    assert(g_handler == NULL && reg_count() == 0);

    printf("ok: native.m stub tests passed (handler installs %llu, removes %llu, registrations %llu, unregistrations %llu)\n",
           (unsigned long long)g_install_calls, (unsigned long long)g_remove_calls,
           (unsigned long long)g_register_calls, (unsigned long long)g_unregister_calls);
    return 0;
}
