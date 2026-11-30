# QuillFix — Design Doc

## Architecture

```
User presses Tab
       │
       ▼
CGEvent tap (kCGAnnotatedSessionEventTap)
       │
       ▼
cgEventCallback() — fires on CGEvent tap thread
       │
       ▼
TabWatcher.onTabKeyDown() — nonisolated, called from tap thread
       │
       ├─ os_unfair_lock: set isProcessing=true
       │
       ▼
CFRunLoopSourceSignal() — wake main run loop (no actor isolation)
       │
       ▼
return nil from cgEventCallback — Tab suppressed
       │
       ▼
Main run loop processes CFRunLoopSource
       │
       ▼
CFRunLoopSource.perform() — fires on main thread, NOT via Swift concurrency
       │
       ├─ runFix() via Task { @MainActor } (now safe — we're already on main)
       ├─ reinjectTab() — CGEvent post Tab keyDown+keyUp
       └─ os_unfair_lock: set isProcessing=false
```

## The CFRunLoopSource Fix (Exact Implementation)

Replace the `Task { @MainActor }` block in `onTabKeyDown()` with a `CFRunLoopSource`. Here's the complete refactor:

### 1. Add a custom source context and callback

```swift
// In TabWatcher, replace the `onTab: (() -> Void)?` with:
private var _sourceContext: CFRunLoopSourceContext?
private var _runLoopSource: CFRunLoopSource?
private var _pendingCallback: (() -> Void)?
```

### 2. Create the source when starting

```swift
func start() {
    _pendingCallback = nil
    _sourceContext = CFRunLoopSourceContext(
        version: 0,
        info: Unmanaged.passUnretained(self).toOpaque(),
        retain: nil,
        release: nil,
        copyDescription: nil,
        equal: nil,
        hash: nil,
        schedule: nil,
        deschedule: nil,
        perform: { (info: UnsafeMutableRawPointer?) in
            // This fires on the main run loop thread
            guard let info = info else { return }
            let watcher = Unmanaged<TabWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.handleSourceFire()
        }
    )
    _runLoopSource = CFRunLoopSourceCreate(
        kCFAllocatorDefault,
        0,  // order
        _sourceContext!
    )
    CFRunLoopAddSource(CFRunLoopGetMain(), _runLoopSource, .commonModes)

    // Also register for CGEvent tap
    setupCGEventTap()
}
```

### 3. Signal the source from the callback

```swift
func onTabKeyDown() {
    os_unfair_lock_lock(&_lock)
    if _isProcessing {
        os_unfair_lock_unlock(&_lock)
        return
    }
    _isProcessing = true
    os_unfair_lock_unlock(&_lock)

    // Capture the callback
    _pendingCallback = onTab

    // Wake the main run loop — this calls handleSourceFire() on main thread
    CFRunLoopSourceSignal(_runLoopSource)

    // Also add the source to the run loop if not already
    CFRunLoopAddSource(CFRunLoopGetMain(), _runLoopSource, .commonModes)
}
```

### 4. Handle the fire on main thread

```swift
func handleSourceFire() {
    guard let cb = _pendingCallback else { return }
    _pendingCallback = nil

    log("Tab: running fix on main thread")
    cb()

    // Reinject Tab key
    reinjectTab()

    // Allow next Tab
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
        os_unfair_lock_lock(&_lock)
        _isProcessing = false
        os_unfair_lock_unlock(&_lock)
    }
}
```

### 5. Cleanup

```swift
func stop() {
    if let src = _runLoopSource {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
    }
    _runLoopSource = nil
    // ... CGEvent tap cleanup
}
```

## Why CFRunLoopSource Works

`CFRunLoopSourceSignal()` + `CFRunLoopAddSource()` is a Core Foundation mechanism for waking the main run loop from any thread. When you call `Signal()`, the source becomes "signaled" and the run loop will invoke its `perform()` callback on the next pass. This happens on the main thread's run loop, NOT through Swift concurrency or DispatchQueue.

The key insight: **CFRunLoopSource is a C API that predates Swift and works independently of Swift's actor system.**

## Alternative: Mach Port (More Complex)

A mach port is even lower-level — you can `mach_msg()` send from the callback thread and `mach_msg()` receive on the main run loop. More powerful but significantly more code. Not needed for this use case.

## Alternative: NSTimer (Less Reliable)

`Timer.scheduledTimer(withTimeInterval: 0, repeats: false)` scheduled on `RunLoop.main` could also work, but `0` interval timers aren't guaranteed to fire immediately and may coalesce with other events. CFRunLoopSource is more deterministic.

## Key Files

- `QuillFix.swift` — everything in one file (~900 lines)
- Entry: `DispatchQueue.main.async { MainActor.assumeIsolated { bootApp() } }`
- AppDelegate: `applicationDidFinishLaunching` creates TabWatcher
- TabWatcher: manages CGEvent tap + CFRunLoopSource
- FixRunner: `@MainActor class` — runs Ollama + writes fix
- OllamaClient: `actor` — HTTP calls to local Ollama
- AXHelper: `@MainActor enum` — Accessibility API helpers

## Constraints

- **macOS 13+** (Swift 6 / arm64 Apple Silicon Mac)
- **No Xcode** — build with `swiftc` directly
- **Menu bar app** — `LSUIElement = true`, no dock icon
- **No sandbox** — must access Accessibility API and intercept keys
- **Local Ollama** — no cloud dependencies
- **Apple Intelligence** — placeholder toggle, not yet implemented
