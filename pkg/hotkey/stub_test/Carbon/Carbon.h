// Offline Carbon stand-in for pkg/hotkey/native.m stub tests.
// It exposes only the Carbon types and symbols native.m uses, so the test binary links no
// Carbon framework and cannot register real system-wide hotkeys.
#ifndef PINSHOT_HOTKEY_FAKE_CARBON_H
#define PINSHOT_HOTKEY_FAKE_CARBON_H

#include <stddef.h>
#include <stdint.h>

typedef int32_t OSStatus;
typedef uint32_t UInt32;
typedef uint32_t OptionBits;
typedef uint32_t ItemCount;

typedef void *EventTargetRef;
typedef void *EventHandlerRef;
typedef void *EventHotKeyRef;

typedef struct PinshotFakeEvent *EventRef;
typedef struct PinshotFakeHandlerCall *EventHandlerCallRef;

typedef struct EventHotKeyID {
    UInt32 signature;
    UInt32 id;
} EventHotKeyID;

typedef struct EventTypeSpec {
    UInt32 eventClass;
    UInt32 eventKind;
} EventTypeSpec;

typedef OSStatus (*EventHandlerProcPtr)(EventHandlerCallRef, EventRef, void *);
typedef EventHandlerProcPtr EventHandlerUPP;

#define noErr ((OSStatus)0)
#define eventNotHandledErr ((OSStatus)-9874)
#define eventHotKeyExistsErr ((OSStatus)-9878)

#define kEventClassKeyboard ((UInt32)0x6b657962u) // 'keyb'
#define kEventHotKeyPressed ((UInt32)5u)
#define kEventHotKeyReleased ((UInt32)6u)
#define kEventParamDirectObject ((UInt32)0x2d2d2d2du) // '----'
#define typeEventHotKeyID ((UInt32)0x686b6964u) // 'hkid'

#define cmdKey ((UInt32)0x0100u)
#define shiftKey ((UInt32)0x0200u)
#define optionKey ((UInt32)0x0800u)
#define controlKey ((UInt32)0x1000u)

#define kVK_ANSI_A ((UInt32)0x00u)
#define kVK_ANSI_B ((UInt32)0x0bu)
#define kVK_ANSI_C ((UInt32)0x08u)
#define kVK_ANSI_D ((UInt32)0x02u)
#define kVK_ANSI_E ((UInt32)0x0eu)
#define kVK_ANSI_F ((UInt32)0x03u)
#define kVK_ANSI_G ((UInt32)0x05u)
#define kVK_ANSI_H ((UInt32)0x04u)
#define kVK_ANSI_I ((UInt32)0x22u)
#define kVK_ANSI_J ((UInt32)0x26u)
#define kVK_ANSI_K ((UInt32)0x28u)
#define kVK_ANSI_L ((UInt32)0x25u)
#define kVK_ANSI_M ((UInt32)0x2eu)
#define kVK_ANSI_N ((UInt32)0x2du)
#define kVK_ANSI_O ((UInt32)0x1fu)
#define kVK_ANSI_P ((UInt32)0x23u)
#define kVK_ANSI_Q ((UInt32)0x0cu)
#define kVK_ANSI_R ((UInt32)0x0fu)
#define kVK_ANSI_S ((UInt32)0x01u)
#define kVK_ANSI_T ((UInt32)0x11u)
#define kVK_ANSI_U ((UInt32)0x20u)
#define kVK_ANSI_V ((UInt32)0x09u)
#define kVK_ANSI_W ((UInt32)0x0du)
#define kVK_ANSI_X ((UInt32)0x07u)
#define kVK_ANSI_Y ((UInt32)0x10u)
#define kVK_ANSI_Z ((UInt32)0x06u)

#define kVK_ANSI_0 ((UInt32)0x1du)
#define kVK_ANSI_1 ((UInt32)0x12u)
#define kVK_ANSI_2 ((UInt32)0x13u)
#define kVK_ANSI_3 ((UInt32)0x14u)
#define kVK_ANSI_4 ((UInt32)0x15u)
#define kVK_ANSI_5 ((UInt32)0x17u)
#define kVK_ANSI_6 ((UInt32)0x16u)
#define kVK_ANSI_7 ((UInt32)0x1au)
#define kVK_ANSI_8 ((UInt32)0x1cu)
#define kVK_ANSI_9 ((UInt32)0x19u)

#define kVK_ANSI_Minus ((UInt32)0x1bu)
#define kVK_ANSI_Equal ((UInt32)0x18u)
#define kVK_ANSI_LeftBracket ((UInt32)0x21u)
#define kVK_ANSI_RightBracket ((UInt32)0x1eu)
#define kVK_ANSI_Backslash ((UInt32)0x2au)
#define kVK_ANSI_Semicolon ((UInt32)0x29u)
#define kVK_ANSI_Quote ((UInt32)0x27u)
#define kVK_ANSI_Comma ((UInt32)0x2bu)
#define kVK_ANSI_Period ((UInt32)0x2fu)
#define kVK_ANSI_Slash ((UInt32)0x2cu)
#define kVK_ANSI_Grave ((UInt32)0x32u)
#define kVK_Space ((UInt32)0x31u)

#define kVK_F1 ((UInt32)0x7au)
#define kVK_F2 ((UInt32)0x78u)
#define kVK_F3 ((UInt32)0x63u)
#define kVK_F4 ((UInt32)0x76u)
#define kVK_F5 ((UInt32)0x60u)
#define kVK_F6 ((UInt32)0x61u)
#define kVK_F7 ((UInt32)0x62u)
#define kVK_F8 ((UInt32)0x64u)
#define kVK_F9 ((UInt32)0x65u)
#define kVK_F10 ((UInt32)0x6du)
#define kVK_F11 ((UInt32)0x67u)
#define kVK_F12 ((UInt32)0x6fu)

#define GetEventTypeCount(list) ((ItemCount)(sizeof(list) / sizeof((list)[0])))

EventTargetRef GetApplicationEventTarget(void);
OSStatus InstallEventHandler(EventTargetRef target, EventHandlerUPP handler, ItemCount count,
                             const EventTypeSpec *list, void *userData, EventHandlerRef *outRef);
OSStatus RemoveEventHandler(EventHandlerRef ref);
OSStatus RegisterEventHotKey(UInt32 keyCode, UInt32 modifiers, EventHotKeyID hotkeyID,
                             EventTargetRef target, OptionBits options, EventHotKeyRef *outRef);
OSStatus UnregisterEventHotKey(EventHotKeyRef ref);
UInt32 GetEventClass(EventRef event);
UInt32 GetEventKind(EventRef event);
OSStatus GetEventParameter(EventRef event, UInt32 name, UInt32 desiredType, void *actualType,
                           UInt32 bufferSize, UInt32 *actualSize, void *data);

#endif
