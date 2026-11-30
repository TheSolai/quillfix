# QuillFix TODO

## Priority 1 — Fix the Callback (THE BLOCKER)

- [x] Replace `Task { @MainActor }` with a `CFRunLoopSource` signal
  - Create `CFRunLoopSource` in `TabWatcher.start()`
  - Call `CFRunLoopSourceSignal()` from the tap thread to wake the main run loop
  - The source's `perform()` callback runs `onTab` closure + `reinjectTab()` on main thread
  - See `DESIGN.md` Option B for exact implementation

- [x] Verify the hand-over, without needing Accessibility permission
  - `./QuillFix --selftest` signals the source from another thread and checks
    the callback arrives on the main thread
  - Result: `selftest: PASS — the tap hand-over reaches the main thread`

- [x] Fail open rather than swallow the Tab
  - The tap asks the watcher first; if it cannot service the Tab, the Tab is
    passed straight through

- [ ] Verify Tab interception end-to-end works — **needs Accessibility
      permission, granted once by hand**
  - App starts, CGEvent tap logs "ACTIVE"
  - User presses Tab in TextEdit
  - Log shows "Tab key intercepted" → "processing Tab" → "main thread dispatch executing" → "Tab re-injected"
  - TextEdit shows corrected text, focus moves to next field

- [ ] Verify Ollama fix works — **needs the same manual step**
  - Type "i goes to the store yesterday" in TextEdit
  - Press Tab
  - Text changes to "I went to the store yesterday" (or similar correct grammar)
  - No crash, no error in log

## Priority 2 — Cleanup for Ship

- [ ] Remove heartbeat timer from AppDelegate
- [ ] Remove debug log statements (keep only error + status logs)
- [ ] Fix the warning: `try? _logHandle?.seekToEnd()` unused result

## Priority 3 — Shift+Tab Support

- [ ] Add Shift+Tab (keyCode 51) as alternative trigger
- [ ] Add toggle in settings: "Use Shift+Tab instead of Tab"

## Priority 4 — Polish

- [ ] Add "first launch" tutorial tooltip: "Press Tab in any text field to fix grammar!"
- [ ] Test in: Safari, Chrome, Notes, Mail, Slack, TextEdit, VSCode
- [ ] Add LaunchAgent plist for auto-start on login
- [ ] Codesign the app (optional): `codesign -f -s - ./build/QuillFix.app`
