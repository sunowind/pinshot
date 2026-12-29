#import <Carbon/Carbon.h>

#include <stdint.h>
#include <string.h>

// Releasable Command+Shift+letter global hotkeys for Pinshot.
//
// Registration goes through Carbon's RegisterEventHotKey and the application event target, so
// no keyboard event tap, Input Monitoring permission, or Accessibility permission is involved.
// Nothing registers at load time: only an explicit pinshot_hotkey_enable() call touches Carbon.
// All three entry points run on the main thread (the UI event loop).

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

typedef struct PinshotHotkeyRegistration {
    int32_t letter; // 0 when unused
    EventHotKeyRef ref;
    int32_t pressed;
} PinshotHotkeyRegistration;

static struct {
    EventHandlerRef handler;
    int handler_installed;
    int active;
    int32_t capture_letter;
    int32_t clipboard_letter;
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

static int32_t pinshot_action_for(int32_t letter) {
    if (!g_hotkey.active) return PINSHOT_HOTKEY_NONE;
    if (letter == g_hotkey.capture_letter) return PINSHOT_HOTKEY_CAPTURE;
    if (letter == g_hotkey.clipboard_letter) return PINSHOT_HOTKEY_CLIPBOARD;
    return PINSHOT_HOTKEY_NONE;
}

static PinshotHotkeyRegistration *pinshot_find_reg(int32_t letter) {
    for (size_t i = 0u; i < 2u; i++) {
        if (g_hotkey.regs[i].letter == letter && g_hotkey.regs[i].ref != NULL) {
            return &g_hotkey.regs[i];
        }
    }
    return NULL;
}

static PinshotHotkeyRegistration *pinshot_free_reg(void) {
    for (size_t i = 0u; i < 2u; i++) {
        if (g_hotkey.regs[i].letter == 0) {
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

    int32_t letter = (int32_t)hotkey_id.id;
    PinshotHotkeyRegistration *reg = pinshot_find_reg(letter);
    if (!reg) return noErr;

    if (kind == kEventHotKeyReleased) {
        reg->pressed = 0;
        return noErr;
    }

    int32_t action = pinshot_action_for(letter);
    if (action == PINSHOT_HOTKEY_NONE) return noErr;
    if (reg->pressed) return noErr;
    reg->pressed = 1;
    pinshot_queue_push(action);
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

static int32_t pinshot_register_letter(int32_t letter, EventHotKeyRef *out_ref) {
    EventHotKeyID hotkey_id;
    hotkey_id.signature = PINSHOT_HOTKEY_SIGNATURE;
    // The registration id is the letter, independent of its current capture/clipboard role, so
    // swapping roles can reuse one registration without unregistering and racing other apps.
    hotkey_id.id = (UInt32)letter;
    EventHotKeyRef ref = NULL;
    OSStatus status = RegisterEventHotKey((UInt32)pinshot_key_code(letter),
                                          (UInt32)(cmdKey | shiftKey),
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

int32_t pinshot_hotkey_enable(int32_t capture, int32_t clipboard) {
    if (!pinshot_is_letter(capture) || !pinshot_is_letter(clipboard)) {
        return PINSHOT_HOTKEY_ERR_INVALID;
    }
    if (capture == clipboard) {
        return PINSHOT_HOTKEY_ERR_DUPLICATE;
    }
    if (pinshot_key_code(capture) < 0 || pinshot_key_code(clipboard) < 0) {
        return PINSHOT_HOTKEY_ERR_INVALID;
    }

    // Repeated enable with the already active pair is idempotent and leaves queued presses.
    if (g_hotkey.active && g_hotkey.capture_letter == capture
        && g_hotkey.clipboard_letter == clipboard) {
        return PINSHOT_HOTKEY_OK;
    }

    int handler_was_installed = g_hotkey.handler_installed;
    if (!pinshot_ensure_handler()) {
        return PINSHOT_HOTKEY_ERR_SETUP;
    }

    // Keep old registrations alive until every newly requested key is registered, so a
    // conflict leaves the previous configuration untouched.
    int32_t new_ref_letters[2] = {0, 0};
    EventHotKeyRef new_refs[2] = {NULL, NULL};
    size_t new_ref_count = 0u;
    int32_t wanted[2] = {capture, clipboard};
    int32_t failed_code = PINSHOT_HOTKEY_OK;
    for (size_t i = 0u; i < 2u; i++) {
        int32_t letter = wanted[i];
        if (pinshot_find_reg(letter) != NULL) {
            continue; // already registered by the old configuration; reuse it
        }
        EventHotKeyRef ref = NULL;
        int32_t code = pinshot_register_letter(letter, &ref);
        if (code != PINSHOT_HOTKEY_OK) {
            failed_code = code;
            break;
        }
        new_ref_letters[new_ref_count] = letter;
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
        if (reg->letter == 0 || reg->ref == NULL) continue;
        if (reg->letter == capture || reg->letter == clipboard) continue;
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
        slot->letter = new_ref_letters[i];
        slot->ref = new_refs[i];
        slot->pressed = 0;
    }

    // A swapped pair keeps each key's registration and pressed state; the handler maps the
    // letter to its current role when the next event arrives.
    g_hotkey.active = 1;
    g_hotkey.capture_letter = capture;
    g_hotkey.clipboard_letter = clipboard;
    pinshot_queue_clear();
    return PINSHOT_HOTKEY_OK;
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
    g_hotkey.capture_letter = 0;
    g_hotkey.clipboard_letter = 0;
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
