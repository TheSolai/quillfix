// Diagnostic: test which event interception methods work on this system.
// Run: swiftc -o /tmp/test_intercept /tmp/test_intercept.swift && /tmp/test_intercept
// Then press Tab, Shift+Tab, and other keys. Press Ctrl+C to stop.

import AppKit
import Carbon

let TAB_KEYCODE: CGKeyCode = 48
let SHIFT_TAB_KEYCODE: CGKeyCode = 51

enum TapLocation: CaseIterable {
    case cgSessionEventTap
    case cgAnnotatedSessionEventTap

    var name: String {
        switch self {
        case .cgSessionEventTap: return "kCGSessionEventTap"
        case .cgAnnotatedSessionEventTap: return "kCGAnnotatedSessionEventTap"
        }
    }

    var tap: CGEventTapLocation {
        switch self {
        case .cgSessionEventTap: return .cgSessionEventTap
        case .cgAnnotatedSessionEventTap: return .cgAnnotatedSessionEventTap
        }
    }
}

func log(_ msg: String) {
    let line = "[\(Date())] \(msg)"
    print(line)
    fflush(stdout)
}

func testCGEventTap(location: TapLocation) -> Bool {
    let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
    log("Testing CGEvent tap at \(location.name)...")

    guard let tap = CGEvent.tapCreate(
        tap: location.tap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
            guard let refcon = refcon else { return Unmanaged.passRetained(event) }
            let name = String(cString: refcon.assumingMemoryBound(to: CChar.self))
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let typeName: String
            switch type {
            case .keyDown: typeName = "keyDown"
            case .keyUp: typeName = "keyUp"
            case .flagsChanged: typeName = "flagsChanged"
            default: typeName = "\(type)"
            }
            log("[\(name)] CGEvent keyCode=\(keyCode) type=\(typeName)")
            return Unmanaged.passRetained(event) // pass through, don't suppress
        },
        userInfo: UnsafeMutableRawPointer(strdup(location.name))
    ) else {
        log("✗ CGEvent.tapCreate(\(location.name)) returned nil — NOT AVAILABLE")
        return false
    }

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    log("✓ CGEvent tap ACTIVE at \(location.name)")
    return true
}

func testNSEventMonitor() {
    log("Testing NSEvent global monitor for .keyDown...")

    var count = 0
    let monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
        count += 1
        log("NSEVENT keyCode=\(event.keyCode) (count=\(count))")
    }

    if monitor != nil {
        log("✓ NSEvent global monitor SET UP successfully")
        log("  (Press Tab in another app — if nothing appears, the monitor isn't working)")
    } else {
        log("✗ NSEvent.addGlobalMonitorForEvents returned nil")
    }

    // Also test local monitor
    log("Testing NSEvent local monitor for .keyDown...")
    let localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        log("LOCAL keyCode=\(event.keyCode)")
        return event
    }
    if localMonitor != nil {
        log("✓ NSEvent local monitor SET UP successfully")
    }
}

// ── CGEvent types we care about ─────────────────────────────────────────────

log("=== QuillFix Event Interception Diagnostic ===")
log("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
log("Accessibility trusted: \(AXIsProcessTrusted())")
log("Press Tab/Shift+Tab in any app. Ctrl+C to stop.")
log("")

// Test CGEvent taps
var anyTapActive = false
for location in TapLocation.allCases {
    if testCGEventTap(location: location) {
        anyTapActive = true
    }
}

// Test NSEvent
testNSEventMonitor()

if !anyTapActive {
    log("")
    log("⚠ WARNING: No CGEvent tap is available!")
    log("  On macOS Sequoia, unsigned apps may be blocked from creating event taps.")
    log("  Try: System Settings → Privacy & Security → Accessibility → enable this app")
    log("  Or: sign the app with: codesign -d -v ./build/QuillFix.app")
}

log("")
log("Waiting for events... (press Tab/Shift+Tab anywhere)")
log("")

// Run the main run loop
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.run()
