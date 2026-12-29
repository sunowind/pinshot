#import <Carbon/Carbon.h>

#include <stdint.h>
#include <string.h>

// Weak fallback so standalone Carbon stub builds link with zero AppKit/Foundation
// dependency; in the app binary the strong definition in pkg/desktop_ui wins.
__attribute__((weak)) void pinshot_ui_post_wakeup(void) {}

// Releasable macOS global hotkeys for Pinshot.
//
// A 32-bit KeySpec packs a validity marker, Carbon modifier bits and a macOS virtual key code.
// Registration goes through Carbon's RegisterEventHotKey and the application event target, so
// no keyboard event tap, Input Monitoring permission, or Accessibility permission is involved.
// Nothing registers at load time: only an explicit pinshot_hotkey_enable*() call touches
// Carbon. All entry points run on the main thread (the UI event loop).

#define PINSHOT_HOTKEY_SIGNATURE ((UInt32)0x50534854u) // 'PSHT'
#define PINSHOT_HOTKEY_QUEUE_CAP 32u

#define PINSHOT_HOTKEY_OK 0
#define PINSHOT_HOTKEY_ERR_INVALID 1
#define PINSHOT_HOTKEY_ERR_DUPLICATE 2
#define PINSHOT_HOTKEY_ERR_CONFLICT 3
#define PINSHOT_HOTKEY_ERR_SETUP 4

#define PINSHOT_HOTKEY_NONE 0
#define PINSHOT_HOTKEY_CAPTURE 1
#define PINSHOT_HOTKEY_CLIPBOARD 2

#define PINSHOT_HOTKEY_SPEC_VALID 0x10000
#define PINSHOT_HOTKEY_MOD_CMD 0x100
#define PINSHOT_HOTKEY_MOD_SHIFT 0x200
#define PINSHOT_HOTKEY_MOD_OPT 0x400
#define PINSHOT_HOTKEY_MOD_CTRL 0x800
#define PINSHOT_HOTKEY_MOD_MASK 0x0F00
#define PINSHOT_HOTKEY_KEYCODE_MASK 0xFF

typedef struct PinshotHotkeyRegistration {
    int32_t spec; // 0 when unused; valid specs always carry SPEC_VALID
    EventHotKeyRef ref;
    int32_t pressed;
} PinshotHotkeyRegistration;

static struct {
    EventHandlerRef handler;
    int handler_installed;
    int active;
    int32_t capture_spec;
    int32_t clipboard_spec;
    PinshotHotkeyRegistration regs[2];
    int32_t queue[PINSHOT_HOTKEY_QUEUE_CAP];
    size_t queue_head;
    size_t queue_tail;
    size_t queue_count;
} g_hotkey = {0};

static int32_t pinshot_key_code(int32_t letter) {
    switch (letter) {
        case 'A': return kVK_ANSI_A;
        case 'B': return kVK_ANSI_B;
        case 'C': return kVK_ANSI_C;
        case 'D': return kVK_ANSI_D;
        case 'E': return kVK_ANSI_E;
        case 'F': return kVK_ANSI_F;
        case 'G': return kVK_ANSI_G;
        case 'H': return kVK_ANSI_H;
        case 'I': return kVK_ANSI_I;
        case 'J': return kVK_ANSI_J;
        case 'K': return kVK_ANSI_K;
        case 'L': return kVK_ANSI_L;
        case 'M': return kVK_ANSI_M;
        case 'N': return kVK_ANSI_N;
        case 'O': return kVK_ANSI_O;
        case 'P': return kVK_ANSI_P;
        case 'Q': return kVK_ANSI_Q;
        case 'R': return kVK_ANSI_R;
        case 'S': return kVK_ANSI_S;
        case 'T': return kVK_ANSI_T;
        case 'U': return kVK_ANSI_U;
        case 'V': return kVK_ANSI_V;
        case 'W': return kVK_ANSI_W;
        case 'X': return kVK_ANSI_X;
        case 'Y': return kVK_ANSI_Y;
        case 'Z': return kVK_ANSI_Z;
        default: return -1;
    }
}

static int pinshot_is_letter(int32_t code) {
    return code >= 'A' && code <= 'Z';
}

static int pinshot_is_function_keycode(int32_t keycode) {
    switch (keycode) {
        case kVK_F1:
        case kVK_F2:
        case kVK_F3:
        case kVK_F4:
        case kVK_F5:
        case kVK_F6:
        case kVK_F7:
        case kVK_F8:
        case kVK_F9:
        case kVK_F10:
        case kVK_F11:
        case kVK_F12:
            return 1;
        default:
            return 0;
    }
}

static int pinshot_is_supported_keycode(int32_t keycode) {
    switch (keycode) {
        case kVK_ANSI_A:
        case kVK_ANSI_B:
        case kVK_ANSI_C:
        case kVK_ANSI_D:
        case kVK_ANSI_E:
        case kVK_ANSI_F:
        case kVK_ANSI_G:
        case kVK_ANSI_H:
        case kVK_ANSI_I:
        case kVK_ANSI_J:
        case kVK_ANSI_K:
        case kVK_ANSI_L:
        case kVK_ANSI_M:
        case kVK_ANSI_N:
        case kVK_ANSI_O:
        case kVK_ANSI_P:
        case kVK_ANSI_Q:
        case kVK_ANSI_R:
        case kVK_ANSI_S:
        case kVK_ANSI_T:
        case kVK_ANSI_U:
        case kVK_ANSI_V:
        case kVK_ANSI_W:
        case kVK_ANSI_X:
        case kVK_ANSI_Y:
        case kVK_ANSI_Z:
        case kVK_ANSI_0:
        case kVK_ANSI_1:
        case kVK_ANSI_2:
        case kVK_ANSI_3:
        case kVK_ANSI_4:
        case kVK_ANSI_5:
        case kVK_ANSI_6:
        case kVK_ANSI_7:
        case kVK_ANSI_8:
        case kVK_ANSI_9:
        case kVK_ANSI_Minus:
        case kVK_ANSI_Equal:
        case kVK_ANSI_LeftBracket:
        case kVK_ANSI_RightBracket:
        case kVK_ANSI_Backslash:
        case kVK_ANSI_Semicolon:
        case kVK_ANSI_Quote:
        case kVK_ANSI_Comma:
        case kVK_ANSI_Period:
        case kVK_ANSI_Slash:
        case kVK_ANSI_Grave:
        case kVK_Space:
        case kVK_F1:
        case kVK_F2:
        case kVK_F3:
        case kVK_F4:
        case kVK_F5:
        case kVK_F6:
        case kVK_F7:
        case kVK_F8:
        case kVK_F9:
        case kVK_F10:
        case kVK_F11:
        case kVK_F12:
            return 1;
        default:
            return 0;
    }
}

static int pinshot_is_valid_spec(int32_t spec) {
    if (spec < PINSHOT_HOTKEY_SPEC_VALID
        || spec >= PINSHOT_HOTKEY_SPEC_VALID + 4096) {
        return 0;
    }
    int32_t low = spec - PINSHOT_HOTKEY_SPEC_VALID;
    int32_t keycode = low % 256;
    int32_t mods = low - keycode;
    if (!pinshot_is_supported_keycode(keycode)) {
        return 0;
    }
    if (pinshot_is_function_keycode(keycode)) {
        return 1;
    }
    return (mods & (PINSHOT_HOTKEY_MOD_CMD | PINSHOT_HOTKEY_MOD_OPT
                    | PINSHOT_HOTKEY_MOD_CTRL)) != 0;
}

static UInt32 pinshot_carbon_modifiers(int32_t spec) {
    int32_t mods = spec & PINSHOT_HOTKEY_MOD_MASK;
    UInt32 modifiers = 0;
    if ((mods & PINSHOT_HOTKEY_MOD_CMD) != 0) modifiers |= cmdKey;
    if ((mods & PINSHOT_HOTKEY_MOD_SHIFT) != 0) modifiers |= shiftKey;
    if ((mods & PINSHOT_HOTKEY_MOD_OPT) != 0) modifiers |= optionKey;
    if ((mods & PINSHOT_HOTKEY_MOD_CTRL) != 0) modifiers |= controlKey;
    return modifiers;
}

static int32_t pinshot_action_for(int32_t spec) {
    if (!g_hotkey.active) return PINSHOT_HOTKEY_NONE;
    if (spec == g_hotkey.capture_spec) return PINSHOT_HOTKEY_CAPTURE;
    if (spec == g_hotkey.clipboard_spec) return PINSHOT_HOTKEY_CLIPBOARD;
    return PINSHOT_HOTKEY_NONE;
}

static PinshotHotkeyRegistration *pinshot_find_reg(int32_t spec) {
    for (size_t i = 0u; i < 2u; i++) {
        if (g_hotkey.regs[i].spec == spec && g_hotkey.regs[i].ref != NULL) {
            return &g_hotkey.regs[i];
        }
    }
    return NULL;
}

static PinshotHotkeyRegistration *pinshot_free_reg(void) {
    for (size_t i = 0u; i < 2u; i++) {
        if (g_hotkey.regs[i].spec == 0) {
            return &g_hotkey.regs[i];
        }
    }
    return NULL;
}

static void pinshot_queue_clear(void) {
    g_hotkey.queue_head = 0u;
    g_hotkey.queue_tail = 0u;
    g_hotkey.queue_count = 0u;
}

static void pinshot_queue_push(int32_t action) {
    if (g_hotkey.queue_count >= PINSHOT_HOTKEY_QUEUE_CAP) return;
    g_hotkey.queue[g_hotkey.queue_tail] = action;
    g_hotkey.queue_tail = (g_hotkey.queue_tail + 1u) % PINSHOT_HOTKEY_QUEUE_CAP;
    g_hotkey.queue_count += 1u;
}

// Suppresses key-repeat presses: only the transition from released to pressed enqueues an
// action, and kEventHotKeyReleased re-arms the hotkey.
static OSStatus pinshot_hotkey_handler(EventHandlerCallRef call_ref, EventRef event, void *user_data) {
    (void)call_ref;
    (void)user_data;

    UInt32 cls = GetEventClass(event);
    UInt32 kind = GetEventKind(event);
    if (cls != kEventClassKeyboard) return eventNotHandledErr;
    if (kind != kEventHotKeyPressed && kind != kEventHotKeyReleased) return eventNotHandledErr;

    EventHotKeyID hotkey_id;
    memset(&hotkey_id, 0, sizeof(hotkey_id));
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                          sizeof(hotkey_id), NULL, &hotkey_id) != noErr) {
        return eventNotHandledErr;
    }
    if (hotkey_id.signature != PINSHOT_HOTKEY_SIGNATURE) return eventNotHandledErr;

    int32_t spec = (int32_t)hotkey_id.id;
    PinshotHotkeyRegistration *reg = pinshot_find_reg(spec);
    if (!reg) return noErr;

    if (kind == kEventHotKeyReleased) {
        reg->pressed = 0;
        return noErr;
    }

    int32_t action = pinshot_action_for(spec);
    if (action == PINSHOT_HOTKEY_NONE) return noErr;
    if (reg->pressed) return noErr;
    reg->pressed = 1;
    pinshot_queue_push(action);
    pinshot_ui_post_wakeup();
    return noErr;
}

static int pinshot_ensure_handler(void) {
    if (g_hotkey.handler_installed) return 1;
    static const EventTypeSpec events[] = {
        { kEventClassKeyboard, kEventHotKeyPressed },
        { kEventClassKeyboard, kEventHotKeyReleased },
    };
    EventHandlerRef handler = NULL;
    OSStatus status = InstallEventHandler(GetApplicationEventTarget(),
                                          pinshot_hotkey_handler,
                                          GetEventTypeCount(events),
                                          events,
                                          NULL,
                                          &handler);
    if (status != noErr || handler == NULL) {
        return 0;
    }
    g_hotkey.handler = handler;
    g_hotkey.handler_installed = 1;
    return 1;
}

static void pinshot_remove_handler(void) {
    if (g_hotkey.handler_installed && g_hotkey.handler != NULL) {
        (void)RemoveEventHandler(g_hotkey.handler);
    }
    g_hotkey.handler = NULL;
    g_hotkey.handler_installed = 0;
}

static int32_t pinshot_register_spec(int32_t spec, EventHotKeyRef *out_ref) {
    EventHotKeyID hotkey_id;
    hotkey_id.signature = PINSHOT_HOTKEY_SIGNATURE;
    // The registration id is the full KeySpec, independent of its current capture/clipboard
    // role, so swapping roles can reuse one registration without unregistering and racing
    // other apps.
    hotkey_id.id = (UInt32)spec;
    EventHotKeyRef ref = NULL;
    int32_t keycode = spec & PINSHOT_HOTKEY_KEYCODE_MASK;
    OSStatus status = RegisterEventHotKey((UInt32)keycode,
                                          pinshot_carbon_modifiers(spec),
                                          hotkey_id,
                                          GetApplicationEventTarget(),
                                          0,
                                          &ref);
    if (status == eventHotKeyExistsErr) {
        return PINSHOT_HOTKEY_ERR_CONFLICT;
    }
    if (status != noErr || ref == NULL) {
        return PINSHOT_HOTKEY_ERR_SETUP;
    }
    *out_ref = ref;
    return PINSHOT_HOTKEY_OK;
}

int32_t pinshot_hotkey_enable_spec(int32_t capture_spec, int32_t clipboard_spec) {
    if (!pinshot_is_valid_spec(capture_spec) || !pinshot_is_valid_spec(clipboard_spec)) {
        return PINSHOT_HOTKEY_ERR_INVALID;
    }
    if (capture_spec == clipboard_spec) {
        return PINSHOT_HOTKEY_ERR_DUPLICATE;
    }

    // Repeated enable with the already active pair is idempotent and leaves queued presses.
    if (g_hotkey.active && g_hotkey.capture_spec == capture_spec
        && g_hotkey.clipboard_spec == clipboard_spec) {
        return PINSHOT_HOTKEY_OK;
    }

    int handler_was_installed = g_hotkey.handler_installed;
    if (!pinshot_ensure_handler()) {
        return PINSHOT_HOTKEY_ERR_SETUP;
    }

    // Keep old registrations alive until every newly requested key is registered, so a
    // conflict leaves the previous configuration untouched.
    int32_t new_ref_specs[2] = {0, 0};
    EventHotKeyRef new_refs[2] = {NULL, NULL};
    size_t new_ref_count = 0u;
    int32_t wanted[2] = {capture_spec, clipboard_spec};
    int32_t failed_code = PINSHOT_HOTKEY_OK;
    for (size_t i = 0u; i < 2u; i++) {
        int32_t spec = wanted[i];
        if (pinshot_find_reg(spec) != NULL) {
            continue; // already registered by the old configuration; reuse it
        }
        EventHotKeyRef ref = NULL;
        int32_t code = pinshot_register_spec(spec, &ref);
        if (code != PINSHOT_HOTKEY_OK) {
            failed_code = code;
            break;
        }
        new_ref_specs[new_ref_count] = spec;
        new_refs[new_ref_count] = ref;
        new_ref_count += 1u;
    }

    if (failed_code != PINSHOT_HOTKEY_OK) {
        for (size_t i = 0u; i < new_ref_count; i++) {
            (void)UnregisterEventHotKey(new_refs[i]);
        }
        if (!g_hotkey.active && !handler_was_installed) {
            pinshot_remove_handler();
        }
        return failed_code;
    }

    // Release keys that the new pair no longer uses.
    for (size_t i = 0u; i < 2u; i++) {
        PinshotHotkeyRegistration *reg = &g_hotkey.regs[i];
        if (reg->spec == 0 || reg->ref == NULL) continue;
        if (reg->spec == capture_spec || reg->spec == clipboard_spec) continue;
        (void)UnregisterEventHotKey(reg->ref);
        memset(reg, 0, sizeof(*reg));
    }

    // Install any newly registered refs into free slots.
    for (size_t i = 0u; i < new_ref_count; i++) {
        PinshotHotkeyRegistration *slot = pinshot_free_reg();
        if (!slot) {
            (void)UnregisterEventHotKey(new_refs[i]);
            continue;
        }
        slot->spec = new_ref_specs[i];
        slot->ref = new_refs[i];
        slot->pressed = 0;
    }

    // A swapped pair keeps each key's registration and pressed state; the handler maps the
    // spec to its current role when the next event arrives.
    g_hotkey.active = 1;
    g_hotkey.capture_spec = capture_spec;
    g_hotkey.clipboard_spec = clipboard_spec;
    pinshot_queue_clear();
    return PINSHOT_HOTKEY_OK;
}

int32_t pinshot_hotkey_enable(int32_t capture, int32_t clipboard) {
    if (!pinshot_is_letter(capture) || !pinshot_is_letter(clipboard)) {
        return PINSHOT_HOTKEY_ERR_INVALID;
    }
    if (capture == clipboard) {
        return PINSHOT_HOTKEY_ERR_DUPLICATE;
    }
    int32_t capture_key = pinshot_key_code(capture);
    int32_t clipboard_key = pinshot_key_code(clipboard);
    if (capture_key < 0 || clipboard_key < 0) {
        return PINSHOT_HOTKEY_ERR_INVALID;
    }
    int32_t base = PINSHOT_HOTKEY_SPEC_VALID | PINSHOT_HOTKEY_MOD_CMD | PINSHOT_HOTKEY_MOD_SHIFT;
    int32_t capture_spec = base | (capture_key & PINSHOT_HOTKEY_KEYCODE_MASK);
    int32_t clipboard_spec = base | (clipboard_key & PINSHOT_HOTKEY_KEYCODE_MASK);
    return pinshot_hotkey_enable_spec(capture_spec, clipboard_spec);
}

void pinshot_hotkey_disable(void) {
    pinshot_queue_clear();
    for (size_t i = 0u; i < 2u; i++) {
        PinshotHotkeyRegistration *reg = &g_hotkey.regs[i];
        if (reg->ref != NULL) {
            (void)UnregisterEventHotKey(reg->ref);
        }
        memset(reg, 0, sizeof(*reg));
    }
    pinshot_remove_handler();
    g_hotkey.active = 0;
    g_hotkey.capture_spec = 0;
    g_hotkey.clipboard_spec = 0;
}

int32_t pinshot_hotkey_poll(void) {
    if (g_hotkey.queue_count == 0u) {
        return PINSHOT_HOTKEY_NONE;
    }
    int32_t action = g_hotkey.queue[g_hotkey.queue_head];
    g_hotkey.queue_head = (g_hotkey.queue_head + 1u) % PINSHOT_HOTKEY_QUEUE_CAP;
    g_hotkey.queue_count -= 1u;
    return action;
}
