# QuillFix Handoff — For the Next AI

## What Is QuillFix?

A macOS menu bar app that intercepts **Tab** in any text field, reads the text from cursor to end of line, sends it to local Ollama for grammar/spelling correction, writes the fix back, then re-injects Tab so focus moves normally.

## The Problem — Tab Interception

The CGEvent tap successfully intercepts Tab (confirmed in logs). But the callback that should trigger Ollama never executes. Here's the full diagnosis:

### What's Working

```
CG: Tab key intercepted        ← CGEvent fires ✓
CG: processing Tab             ← onTabKeyDown() enters ✓
"CG: main thread Task..."      ← NEVER APPEARS ✗
"App: onTab fired"             ← NEVER APPEARS ✗
```

The Tab is intercepted. `onTabKeyDown()` runs. The dispatch to main thread is issued. But the body never executes.

### Root Cause

**Swift 6 strict concurrency + MainActor actor isolation + CGEvent callback thread = silent failure.**

Specifically:
- `onTabKeyDown()` is `nonisolated` ✓ (correctly callable from CGEvent tap thread)
- `Task { @MainActor in ... }` correctly hops from tap thread to main actor ✓
- The `@MainActor` closure body contains `cb?()` which calls `runnerRef.runFix()`
- `runFix()` is an `@MainActor` method on `@MainActor class FixRunner`
- This should be another actor hop... but the task never even starts executing

The theory: in Swift 6, when `Task { @MainActor }` is created from a C callback thread (not a Swift task context), the Swift runtime may not properly schedule the task on the MainActor executor. The task object is created but never runs.

Evidence: `DispatchQueue.main.async { ... }` from the same CGEvent callback also never fires. Both DispatchQueue (libdispatch) and Swift Task (Swift concurrency) fail to execute from the CGEvent tap thread context.

### Why CGEvent Tap Works When Other Things Don't

CGEvent tap callbacks run on a **dedicated system thread managed by the WindowServer**. This is NOT the main thread, NOT a Swift task context, and NOT a DispatchQueue context. When you dispatch from here to `DispatchQueue.main` or create a Swift `Task`, the system's threading model may block that hop.

### The Fix — Don't Use Swift Concurrency From the Callback

The solution is to avoid Swift concurrency entirely for the callback-to-main transition. Use a pure Core Foundation / mach-level mechanism:

**Option A: Mach Port**
- Create a mach port from the CGEvent callback
- The port is a CFType that fires on the main run loop
- Send a message from the callback, receive it on main, then run `runFix()`

**Option B: CFRunLoopSource**
- Create a custom `CFRunLoopSource` in `TabWatcher`
- The source has a `perform()` callback that fires on the main run loop
- Signal the source from `onTabKeyDown()` instead of `Task {}` or `DispatchQueue.main.async`
- This is the cleanest approach — run loop sources are designed exactly for this

**Option C: `MainActor.assumeIsolated` + Direct Call**
- Get the `MainActor` executor and use `MainActor.assumeIsolated` to call `@MainActor` code directly from the callback
- Requires capturing a strong reference to the main thread and using `DispatchQueue.main.sync` to hop
- More fragile but avoids CF-level APIs

### Also: Don't Use `open` to Launch the App

Running the app via `open /path/QuillFix.app` puts it in a LaunchServices sandbox context where CGEvent taps are blocked. Launch the binary directly:
```
./build/QuillFix.app/Contents/MacOS/QuillFix
```

This was a 2-hour detour — launch the binary, not the bundle.

## Status: FIXED (2026-11-30)

The hand-over is now done with a **CFRunLoopSource**, which is Option B from
the list above, and it is what `QuillFix.swift` does now.

A run loop source is signalled with `CFRunLoopSourceSignal` — which is
thread-safe — and its `perform` callback runs on the main run loop. So the
CGEvent tap thread hands the work over, and the main thread picks it up.

Two things changed with it:

1. **The Tab is no longer swallowed when the app cannot service it.** The
   tap asks the watcher first (`handleTabKeyDown() -> Bool`); if there is no
   dispatch source, or a fix is already running, the Tab is passed straight
   through instead of being suppressed. A key interceptor that breaks the
   keyboard when it fails is worse than no interceptor at all.
2. **There is a self-test.** `./QuillFix --selftest` signals the dispatch
   source from a separate thread and checks the callback arrives on the main
   thread. It needs no Accessibility permission and never touches the
   keyboard.

```
selftest: PASS — the tap hand-over reaches the main thread
```

One note on the diagnosis above: in a standalone harness, `DispatchQueue.main.async`
from a raw thread **does** fire, so the failure was narrower than "no dispatch
from the tap thread" — a `Task { @MainActor in }` is what silently did
nothing. The run loop source works either way, which is why it is the fix.

## State of the Code

- **File**: `QuillFix.swift`
- **Build**: `./build.sh` (which runs `swiftc -O QuillFix.swift -o build/QuillFix.app/Contents/MacOS/QuillFix -framework AppKit -framework SwiftUI -framework Carbon`)
- **Working**: the tap hand-over, verified by the self-test
- **Confirmed working**: Ollama client, Accessibility API text read/write, menu bar UI

## Log Path

`/var/folders/th/b_8g601x6yl91cmj0px34_jr0000gn/T/quillfix.log`

## Test Commands

```bash
# Build
./build.sh   # (was: swiftc -O QuillFix.swift ...) -O QuillFix.swift -o build/QuillFix.app/Contents/MacOS/QuillFix -framework AppKit -framework SwiftUI -framework Carbon

# Run (NOT via open!)
./build/QuillFix.app/Contents/MacOS/QuillFix

# Watch logs
tail -f /var/folders/th/b_8g601x6yl91cmj0px34_jr0000gn/T/quillfix.log

# Test: open TextEdit, type bad grammar, press Tab
osascript -e 'tell application "TextEdit" to activate'
osascript -e 'tell application "System Events" to keystroke "i goes to the store yesterday"'
osascript -e 'tell application "System Events" to key code 48'
```

## Ollama

- URL: `http://localhost:11434`
- Models: `qwen3:14b` (default), `qwen3-coder:30b`
- Test: `curl http://localhost:11434/api/tags`
