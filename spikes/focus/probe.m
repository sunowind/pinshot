#import <AppKit/AppKit.h>
#import <mach/mach.h>

void pinshot_probe(const uint8_t *label, size_t length) {
    @autoreleasepool {
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:0.25];
        while ([until timeIntervalSinceNow] > 0) {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
        }
        task_vm_info_data_t vm = {0};
        mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
        kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count);
        if (result != KERN_SUCCESS) abort();
        fprintf(stderr, "%-20.*s footprint=%.2f MiB active=%d", (int)length, label,
                vm.phys_footprint / 1048576.0, NSApp.isActive);
        for (NSWindow *w in NSApp.windows) {
            if ([w isKindOfClass:NSPanel.class] && w.visible)
                fprintf(stderr, " visible=%ld%s", (long)w.windowNumber, w.isKeyWindow ? "(key)" : "");
        }
        fprintf(stderr, "\n");
    }
}

// Public macOS host ABI from Blood v0.0.26, pkg/ui/mac/ui_abi.h.
extern void *blood_mac_nswindow(uint64_t host);

int32_t pinshot_restore(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(host);
        [window orderFrontRegardless];
        return window.visible;
    }
}

int32_t pinshot_is_key(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(host);
        return window.isKeyWindow;
    }
}
