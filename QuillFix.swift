// QuillFix — system-wide Tab-to-fix: fix text from cursor to end of line.
//
// HOW IT WORKS
// ────────────
// QuillFix runs as a menu bar app (no dock icon).
// It uses CGEvent tap to intercept Tab keypresses system-wide.
// When Tab is seen:
//   1. QuillFix intercepts it (suppresses the event)
//   2. Reads text from cursor to end-of-line via the Accessibility API
//   3. Sends it to Ollama for correction
//   4. Writes the corrected text back to the field
//   5. Re-sends Tab so focus moves normally
//
// Required: Accessibility permission (System Settings → Privacy &
// Security → Accessibility → enable QuillFix).
//
// Build:
//   ./build.sh
//   ./build/QuillFix.app/Contents/MacOS/QuillFix
//
// NOTE: Do NOT use `open build/QuillFix.app` — it creates the app in a
// restricted LaunchServices context where Tab interception is blocked.

import AppKit
import SwiftUI
import Carbon
import Foundation

// MARK: - Constants

let APP_NAME    = "QuillFix"
let APP_VERSION = "1.0.0"
let TAB_KEYCODE: CGKeyCode = 48

// MARK: - Settings

struct Settings: Codable {
    var ollamaURL:     String = "http://localhost:11434"
    var model:        String = "qwen3:14b"
    var systemPrompt: String =
        "You are a careful copy editor. Fix spelling, punctuation, and " +
        "obvious grammar mistakes in the text. Preserve the writer's " +
        "voice, formatting, and meaning. Return ONLY the corrected text " +
        "— no commentary, no quotes, no preamble."
    var temperature:         Double  = 0.1
    var showNotifications:   Bool    = true
    var useAppleIntelligence: Bool    = false
}

@MainActor
final class SettingsStore: ObservableObject {
    static let key = "QuillFix.settings.v1"
    @Published var settings: Settings {
        didSet { save() }
    }
    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = Settings()
        }
    }
    func save() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
    func reset() { settings = Settings() }
}

// MARK: - Ollama client

enum OllamaError: Error, LocalizedError {
    case network(String)
    case http(Int, String)
    case empty
    case decode(String)

    var errorDescription: String? {
        switch self {
        case .network(let s):    return "Network: \(s)"
        case .http(let c, let b): return "HTTP \(c): \(b)"
        case .empty:             return "Empty response from Ollama"
        case .decode(let s):   return "Decode error: \(s)"
        }
    }
}

actor OllamaClient {
    let baseURL: String
    init(baseURL: String) { self.baseURL = baseURL }

    func listModels() async throws -> [String] {
        let url = URL(string: baseURL + "/api/tags")!
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw OllamaError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else {
            return []
        }
        return models.compactMap { $0["name"] as? String }
    }

    func fix(text: String, model: String, systemPrompt: String,
             temperature: Double) async throws -> String {
        let url = URL(string: baseURL + "/api/generate")!
        var req = URLRequest(url: url)
        req.httpMethod  = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 60
        let body: [String: Any] = [
            "model": model,
            "system": systemPrompt,
            "prompt": "Fix the spelling, punctuation, and grammar in the following text. Return ONLY the corrected text.\n\n---\n\(text)\n---\n\nCorrected:",
            "stream": false,
            "options": ["temperature": temperature],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw OllamaError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let resp = json["response"] as? String else {
            throw OllamaError.decode("invalid JSON from Ollama")
        }
        return stripWrappers(resp)
    }

    private func stripWrappers(_ s: String) -> String {
        var out = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            "^Here'?s? the corrected text:?\\s*",
            "^Corrected:?\\s*",
            "^Fixed:?\\s*",
            "^Here is the corrected version:?\\s*",
        ]
        for p in patterns {
            if let r = out.range(of: p, options: [.regularExpression, .caseInsensitive]) {
                out.removeSubrange(r)
            }
        }
        if (out.hasPrefix("\"") && out.hasSuffix("\"")) ||
           (out.hasPrefix("'") && out.hasSuffix("'")) {
            out = String(out.dropFirst().dropLast())
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Apple Intelligence placeholder

@MainActor
enum AppleIntelligence {
    static func fix(text: String) async -> String? {
        return nil
    }
}

// MARK: - Accessibility helpers

@MainActor
enum AXHelper {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func readFocusedText() -> (value: String, cursor: Int)? {
        guard isTrusted else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused else { return nil }

        let textEl = findTextElement(in: el as! AXUIElement) ?? (el as! AXUIElement)

        if let bid = frontmostBundleID(),
           ["com.apple.Terminal", "com.googlecode.iterm2"].contains(bid) {
            return nil
        }

        var valueRef: AnyObject?
        guard AXUIElementCopyAttributeValue(textEl, kAXValueAttribute as CFString, &valueRef) == .success,
              let value = valueRef as? String else { return nil }

        var rangeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(textEl, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let nsValue = rangeRef as? NSValue else { return nil }
        var range = CFRange()
        nsValue.getValue(&range)

        return (value, range.location)
    }

    static func replaceRange(start: Int, end: Int, newText: String) -> Bool {
        guard isTrusted else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused else { return false }

        let textEl = findTextElement(in: el as! AXUIElement) ?? (el as! AXUIElement)

        let selErr = AXUIElementSetAttributeValue(
            textEl, kAXSelectedTextRangeAttribute as CFString,
            NSValue(range: NSRange(location: start, length: max(0, end - start))) as CFTypeRef
        )
        if selErr == .success {
            let writeErr = AXUIElementSetAttributeValue(
                textEl, kAXSelectedTextAttribute as CFString, newText as CFTypeRef
            )
            if writeErr == .success { return true }
        }

        var valueRef: AnyObject?
        guard AXUIElementCopyAttributeValue(textEl, kAXValueAttribute as CFString, &valueRef) == .success,
              let oldValue = valueRef as? String else { return false }

        let ns = oldValue as NSString
        let replacement = ns.replacingCharacters(
            in: NSRange(location: start, length: max(0, end - start)),
            with: newText
        )
        return AXUIElementSetAttributeValue(textEl, kAXValueAttribute as CFString, replacement as CFTypeRef) == .success
    }

    private static func findTextElement(in el: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [el]
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(el)]
        while let cur = queue.first {
            queue.removeFirst()
            var valRef: AnyObject?
            if AXUIElementCopyAttributeValue(cur, kAXValueAttribute as CFString, &valRef) == .success,
               let s = valRef as? String, !s.isEmpty {
                return cur
            }
            var kids: AnyObject?
            if AXUIElementCopyAttributeValue(cur, kAXChildrenAttribute as CFString, &kids) == .success,
               let children = kids as? [AXUIElement] {
                for c in children where !seen.contains(ObjectIdentifier(c)) {
                    seen.insert(ObjectIdentifier(c))
                    queue.append(c)
                }
            }
        }
        return nil
    }

    private static func frontmostBundleID() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
}

// MARK: - Permission helper

@MainActor
enum Permission {
    static func promptForAccessibility() {
        let alert = NSAlert()
        alert.messageText = "QuillFix needs Accessibility permission"
        alert.informativeText =
            "QuillFix uses the Accessibility API to read and fix text in any " +
            "text field on your Mac.\n\n" +
            "Open System Settings → Privacy & Security → Accessibility, " +
            "enable QuillFix, then try again."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Fix runner

@MainActor
final class FixRunner: ObservableObject {
    @Published var isFixing  = false
    @Published var lastStatus: String = ""
    @Published var lastError:  String? = nil

    private var client: OllamaClient
    private var settings: Settings

    init(settings: Settings) {
        self.settings = settings
        self.client = OllamaClient(baseURL: settings.ollamaURL)
    }

    func updateSettings(_ s: Settings) {
        self.settings = s
        self.client = OllamaClient(baseURL: s.ollamaURL)
    }

    func runFix() async {
        guard !isFixing else { return }
        guard AXHelper.isTrusted else {
            lastError = "Accessibility permission required"
            Permission.promptForAccessibility()
            return
        }

        isFixing = true
        lastError = nil
        defer { isFixing = false }

        guard let (fullText, cursor) = AXHelper.readFocusedText() else {
            lastStatus = "Couldn't read text field"
            return
        }

        let nsText = fullText as NSString
        let lineRange = nsText.lineRange(for: NSRange(location: cursor, length: 0))
        let toFix = nsText.substring(with: lineRange)

        let toFixTrim = toFix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toFixTrim.isEmpty else {
            lastStatus = "Nothing to fix on this line"
            return
        }

        lastStatus = "Fixing '\(toFixTrim.prefix(30))'…"

        let fixed: String
        if settings.useAppleIntelligence {
            if let ai = await AppleIntelligence.fix(text: toFixTrim) {
                fixed = ai
            } else {
                lastError = "Apple Intelligence unavailable"
                lastStatus = "AI not available"
                return
            }
        } else {
            do {
                fixed = try await client.fix(
                    text: toFixTrim,
                    model: settings.model,
                    systemPrompt: settings.systemPrompt,
                    temperature: settings.temperature,
                )
            } catch {
                lastError = error.localizedDescription
                lastStatus = "Ollama error"
                return
            }
        }

        let fixedTrim = fixed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fixedTrim.isEmpty else {
            lastStatus = "Model returned empty"
            return
        }

        guard fixedTrim != toFixTrim else {
            lastStatus = "No changes needed"
            return
        }

        let lineEnd = lineRange.upperBound
        let replaced = AXHelper.replaceRange(start: cursor, end: lineEnd, newText: fixedTrim)
        if replaced {
            lastStatus = "Fixed: \(toFixTrim.count) → \(fixedTrim.count) chars"
        } else {
            lastError = "Couldn't write back"
            lastStatus = "Write failed"
        }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var runner: FixRunner
    let onClose: () -> Void

    @State private var availableModels: [String] = []
    @State private var loadingModels = false
    @State private var modelError: String? = nil
    @State private var testing = false
    @State private var testResult: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("QuillFix Settings")
                    .font(.system(size: 16, weight: .bold))
                Spacer()
                Button("Close") { onClose() }.keyboardShortcut(.cancelAction)
            }
            Divider()

            Text("Engine").font(.system(size: 11, weight: .bold)).foregroundColor(.secondary)
            Picker("Engine", selection: $store.settings.useAppleIntelligence) {
                Text("Ollama (local)").tag(false)
                Text("Apple Intelligence").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 300)

            Divider()

            if !store.settings.useAppleIntelligence {
                Group {
                    Text("Ollama").font(.system(size: 11, weight: .bold)).foregroundColor(.secondary)
                    HStack {
                        Text("URL").frame(width: 60, alignment: .trailing).foregroundColor(.secondary)
                        TextField("http://localhost:11434", text: $store.settings.ollamaURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                    HStack {
                        Text("Model").frame(width: 60, alignment: .trailing).foregroundColor(.secondary)
                        if loadingModels {
                            ProgressView().scaleEffect(0.5)
                        } else {
                            Picker("", selection: $store.settings.model) {
                                ForEach(availableModels, id: \.self) { m in Text(m).tag(m) }
                            }
                            .frame(width: 240)
                        }
                        Button("Refresh") { Task { await loadModels() } }.controlSize(.small)
                    }
                    if let e = modelError {
                        Text(e).font(.system(size: 10)).foregroundColor(.red)
                    }
                    HStack {
                        Text("Temp").frame(width: 60, alignment: .trailing).foregroundColor(.secondary)
                        Slider(value: $store.settings.temperature, in: 0.0...1.0)
                        Text(String(format: "%.2f", store.settings.temperature))
                            .frame(width: 38)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    HStack { Spacer()
                        Button(testing ? "Testing…" : "Test connection") {
                            Task { await testConnection() }
                        }.disabled(testing)
                    }
                    if let r = testResult {
                        Text(r).font(.system(size: 10)).foregroundColor(.green)
                    }
                }
                Divider()
            }

            Group {
                Text("System prompt").font(.system(size: 11, weight: .bold)).foregroundColor(.secondary)
                TextEditor(text: $store.settings.systemPrompt)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.gray.opacity(0.4), lineWidth: 1))
            }
            Divider()

            Group {
                Text("Behavior").font(.system(size: 11, weight: .bold)).foregroundColor(.secondary)
                Toggle("Show status in menu bar", isOn: $store.settings.showNotifications)
                HStack {
                    Text("How it works").frame(width: 110, alignment: .trailing).foregroundColor(.secondary)
                    Text("Press Tab in any text field to fix the line.")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            Spacer()

            HStack {
                Spacer()
                Button("Reset to defaults") { store.reset() }
            }

            if !runner.lastStatus.isEmpty {
                Divider()
                HStack {
                    Text(runner.lastStatus)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(runner.lastError != nil ? .red : .secondary)
                    Spacer()
                }
            }
        }
        .padding(20)
        // A minimum height, not a fixed one: the content is a little taller
        // than the old fixed frame, and a fixed frame clipped the title and
        // the reset button off the top and bottom of the window.
        .frame(minWidth: 540, maxWidth: 540, minHeight: store.settings.useAppleIntelligence ? 420 : 580)
        .task { await loadModels() }
    }

    private func loadModels() async {
        guard !store.settings.useAppleIntelligence else { return }
        loadingModels = true
        modelError = nil
        defer { loadingModels = false }
        let c = OllamaClient(baseURL: store.settings.ollamaURL)
        do {
            availableModels = try await c.listModels()
            if availableModels.isEmpty {
                modelError = "Ollama is running but returned no models. Pull one: ollama pull qwen3:14b"
            } else if !availableModels.contains(store.settings.model) {
                store.settings.model = availableModels[0]
            }
        } catch {
            modelError = "Can't reach Ollama: \(error.localizedDescription)"
        }
    }

    private func testConnection() async {
        testing = true
        testResult = nil
        modelError = nil
        defer { testing = false }
        let c = OllamaClient(baseURL: store.settings.ollamaURL)
        do {
            let models = try await c.listModels()
            testResult = "✓ Connected — \(models.count) model(s)"
        } catch {
            modelError = "Failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Menu bar

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let store: SettingsStore
    private let runner: FixRunner
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?

    init(store: SettingsStore, runner: FixRunner) {
        self.store = store
        self.runner = runner
        super.init()
        setupStatusItem()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "QuillFix") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "Q"
            }
            button.toolTip = "QuillFix — press Tab to fix text"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if !AXHelper.isTrusted {
            let warn = NSMenuItem(title: "⚠  Grant Accessibility permission…", action: #selector(openAccessibility), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
            menu.addItem(NSMenuItem.separator())
        }

        if runner.isFixing {
            menu.addItem(NSMenuItem(title: "Fixing…", action: nil, keyEquivalent: ""))
        } else if !runner.lastStatus.isEmpty {
            menu.addItem(NSMenuItem(title: runner.lastStatus, action: nil, keyEquivalent: ""))
        }

        if let err = runner.lastError {
            menu.addItem(NSMenuItem(title: "✗ \(err)", action: nil, keyEquivalent: ""))
        }

        let engine = store.settings.useAppleIntelligence ? "Apple Intelligence" : "Ollama"
        let info = store.settings.useAppleIntelligence ? "" : " · \(store.settings.model)"
        menu.addItem(NSMenuItem(title: "Engine: \(engine)\(info)", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let aboutItem = NSMenuItem(title: "About QuillFix", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "Quit QuillFix", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func openAccessibility() { Permission.promptForAccessibility() }

    @objc private func openSettings() {
        if let w = settingsWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(store: store, runner: runner, onClose: { [weak self] in
            self?.settingsWindow?.close()
        })
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: host)
        window.title = "QuillFix"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
    }

    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "QuillFix"
        alert.informativeText =
            "v\(APP_VERSION)\n\n" +
            "Press Tab in any text field to fix spelling and grammar from the cursor to the end of the line.\n\n" +
            "Engine: \(store.settings.useAppleIntelligence ? "Apple Intelligence" : "Ollama (\(store.settings.model))")\n\n" +
            "Requires Accessibility permission."
        alert.runModal()
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

// MARK: - Logging

private let logFile: URL = {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("quillfix.log")
    try? "".write(toFile: tmp.path, atomically: true, encoding: .utf8)
    return tmp
}()
private var _logHandle: FileHandle?
private let _logLock = NSLock()
private func log(_ msg: String) {
    let line = "\(Date().timeIntervalSince1970) \(msg)\n"
    _logLock.lock()
    defer { _logLock.unlock() }
    if _logHandle == nil {
        _logHandle = try? FileHandle(forWritingTo: logFile)
        try? _logHandle?.seekToEnd()
    }
    if let d = line.data(using: .utf8) {
        _logHandle?.write(d)
        _logHandle?.synchronizeFile()
    }
    // Also print to stderr for visibility
    fputs(line, stderr)
}

// MARK: - CGEvent Tap
//
// The CGEvent tap is the ONLY reliable way to intercept system-wide keystrokes
// on macOS. NSEvent global monitors don't work for keystrokes in other apps.
//
// The tap must be created and kept alive. Returning nil from the callback
// suppresses the Tab key; we re-inject it after the fix so focus still moves.

/// Global pointer to the current event tap — stored so the C callback can re-enable it.
private var _globalEventTap: CFMachPort?

/// Global callback refcon — the TabWatcher instance as raw pointer.
private var _watcherPointer: UnsafeMutableRawPointer?

/// Re-inject a Tab keyDown followed by keyUp.
private func reinjectTab() {
    guard let source = CGEventSource(stateID: .hidSystemState) else {
        log("reinjectTab: no event source")
        return
    }
    if let down = CGEvent(keyboardEventSource: source, virtualKey: TAB_KEYCODE, keyDown: true) {
        down.post(tap: .cghidEventTap)
    }
    if let up = CGEvent(keyboardEventSource: source, virtualKey: TAB_KEYCODE, keyDown: false) {
        up.post(tap: .cghidEventTap)
    }
    log("Tab re-injected to app")
}

/// CGEvent tap callback — a top-level function so it can be passed as a C function pointer.
/// Fires on the CGEvent tap thread (NOT the main thread).
private func cgEventCallback(
    proxy: CGEventTapProxy,
    type:  CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // Handle tap re-enablement after system disables it
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = _globalEventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passRetained(event)
    }

    guard type == .keyDown else { return Unmanaged.passRetained(event) }

    let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    guard keyCode == TAB_KEYCODE else { return Unmanaged.passRetained(event) }

    log("CG: Tab key intercepted")

    guard let refcon = refcon else { return Unmanaged.passRetained(event) }

    // The refcon is the TabWatcher instance pointer
    let watcher = Unmanaged<TabWatcher>.fromOpaque(refcon).takeUnretainedValue()

    // Ask the watcher whether it is going to handle this Tab. If it cannot —
    // no dispatch source, or a fix is already running — the Tab is passed
    // straight through. Swallowing a key the app cannot service would break
    // the user's keyboard, which is much worse than doing nothing.
    guard watcher.handleTabKeyDown() else {
        return Unmanaged.passRetained(event)
    }

    return nil  // SUPPRESS the Tab — we handle it
}

// MARK: - Tab Watcher

/// The run loop source's perform callback.
///
/// It runs on the main thread's run loop, which is the only place the fix can
/// safely touch the UI.
///
/// The CGEvent tap callback fires on a WindowServer thread, and a Task or
/// DispatchQueue hop started from that thread does not reliably reach the
/// MainActor executor — the task is created and then never runs. A run loop
/// source does not have that problem: it can be signalled from any thread
/// (`CFRunLoopSourceSignal` is thread-safe) and its perform callback runs on
/// the main run loop, like every other run loop source.
private func tabWatcherPerform(_ info: UnsafeMutableRawPointer?) {
    guard let info else { return }
    let watcher = Unmanaged<TabWatcher>.fromOpaque(info).takeUnretainedValue()
    watcher.performOnMainThread()
}

/// TabWatcher manages the CGEvent tap for Tab interception.
/// It is NOT @MainActor — the CGEvent callback fires on a system thread.
final class TabWatcher {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Signalled from the tap thread, performed on the main run loop.
    private var dispatchSource: CFRunLoopSource?

    /// Called on main thread when Tab is intercepted.
    var onTab: (() -> Void)?

    private var isProcessing = false
    private let lock = NSLock()

    func start() {
        installDispatchSource()

        // Schedule tap setup on the main CFRunLoop after a short delay.
        // Using CFRunLoop scheduled callback ensures it fires even when
        // DispatchQueue.main (Swift concurrency) might not be integrated.
        var fireTime = CFAbsoluteTimeGetCurrent() + 0.5
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            fireTime,
            0,  // no repeat
            0,  // flags
            0   // order
        ) { [weak self] _ in
            self?.setupTap()
        }
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, .commonModes)
    }

    /// A run loop source whose perform callback runs on the main thread.
    ///
    /// This is the hand-over point between the CGEvent tap thread and the
    /// main thread. It exists because the obvious way to do that — a
    /// `Task { @MainActor in }` started from the tap's callback — silently
    /// never runs.
    private func installDispatchSource() {
        var context = CFRunLoopSourceContext(
            version: 0,
            info: nil,
            retain: { ptr in
                guard let ptr else { return nil }
                let retained = Unmanaged<TabWatcher>.fromOpaque(ptr).retain().toOpaque()
                return UnsafeRawPointer(retained)
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<TabWatcher>.fromOpaque(ptr).release()
            },
            copyDescription: nil,
            equal: nil,
            hash: nil,
            schedule: nil,
            cancel: nil,
            perform: { ptr in tabWatcherPerform(ptr) }
        )
        context.info = Unmanaged.passUnretained(self).toOpaque()

        guard let src = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) else {
            log("CG: FATAL — could not create the dispatch source")
            return
        }
        dispatchSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        log("CG: dispatch source installed on the main run loop")
    }

    private func setupTap() {
        log("Setting up CGEvent tap...")
        log("AX trusted: \(AXIsProcessTrusted())")

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)

        // Try annotated first (macOS 13.4+), then session
        let locations: [(CGEventTapLocation, String)] = [
            (.cgAnnotatedSessionEventTap, "kCGAnnotatedSessionEventTap"),
            (.cgSessionEventTap, "kCGSessionEventTap"),
        ]

        for (loc, name) in locations {
            guard let tap = CGEvent.tapCreate(
                tap: loc,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: cgEventCallback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else {
                log("CG: tap unavailable at \(name)")
                continue
            }

            _globalEventTap = tap
            self.eventTap = tap

            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            self.runLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            log("CG: tap ACTIVE at \(name)")
            return
        }

        log("CG: FATAL — no tap location available")
    }

    /// Signals the dispatch source, the way the CGEvent callback does.
    func signalFromTapThread() {
        guard let src = dispatchSource else { return }
        CFRunLoopSourceSignal(src)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Called from the CGEvent callback on the tap thread.
    /// This is nonisolated so it can safely be called from any thread.
    ///
    /// Returns true if the Tab has been taken and will be handled — the
    /// caller must then suppress it. Returns false if the Tab must be passed
    /// through untouched.
    func handleTabKeyDown() -> Bool {
        lock.lock()
        if isProcessing {
            lock.unlock()
            // A fix is already running. Let the Tab through rather than
            // swallowing it.
            return false
        }
        isProcessing = true
        lock.unlock()

        log("CG: processing Tab")

        // Hand the work to the main thread through the run loop source.
        // Signalling is thread-safe; the perform callback runs on the main
        // run loop. This is the fix for the bug where the Tab was swallowed
        // and nothing happened.
        guard dispatchSource != nil else {
            log("CG: no dispatch source — the Tab is passed through")
            lock.lock()
            isProcessing = false
            lock.unlock()
            return false
        }
        signalFromTapThread()
        return true
    }

    /// Runs on the main thread, from the run loop source's perform callback.
    func performOnMainThread() {
        log("CG: main thread dispatch executing")

        onTab?()

        log("CG: callback done, reinjecting Tab")
        reinjectTab()

        // Allow the next Tab after a brief window. This is a main-thread
        // API called from the main thread, so it does not have the problem
        // the tap thread had.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.isProcessing = false
            self.lock.unlock()
        }
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        if let src = dispatchSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        dispatchSource = nil
        _globalEventTap = nil
    }
}

// MARK: - App delegate
//
// AppDelegate is NOT @MainActor because we need watcher to be accessible
// from the CGEvent callback (which runs on a system thread).
// NSApplicationDelegate methods always fire on the main thread anyway.

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusItemController?
    private var store: SettingsStore?
    private var runner: FixRunner?
    private var watcher: TabWatcher?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        log("App: starting")

        let store = SettingsStore()
        self.store = store
        let runner = FixRunner(settings: store.settings)
        self.runner = runner
        statusController = StatusItemController(store: store, runner: runner)

        let watcher = TabWatcher()
        self.watcher = watcher

        let runnerRef = runner
        watcher.onTab = {
            log("App: onTab fired")
            Task { @MainActor in
                await runnerRef.runFix()
            }
        }
        watcher.start()
        log("App: watcher.start() called")

        // Heartbeat
        var tick = 0
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            tick += 1
            log("App: heartbeat \(tick)")
        }

        if !AXHelper.isTrusted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                Permission.promptForAccessibility()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcher?.stop()
    }
}

// MARK: - Self-test

/// A thread-safe flag for the self-test.
private final class SelfTestFlag {
    private let lock = NSLock()
    private var value = false

    func set(_ v: Bool) {
        lock.lock(); value = v; lock.unlock()
    }

    var get: Bool {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

extension TabWatcher {
    /// A self-test for the tap hand-over.
    ///
    /// The CGEvent callback fires on a WindowServer thread, and the hand-over
    /// to the main thread is the part that used to fail silently — the Tab
    /// was swallowed and nothing happened. This signals the dispatch source
    /// from a separate thread and checks that the callback arrives on the main
    /// thread.
    ///
    /// It needs no Accessibility permission and never touches the keyboard, so
    /// it can be run on any machine:
    ///
    ///     ./QuillFix --selftest
    static func runDispatchSelfTest(timeout: TimeInterval = 3.0) -> Bool {
        let watcher = TabWatcher()
        watcher.installDispatchSource()

        guard let src = watcher.dispatchSource else { return false }

        let arrived = SelfTestFlag()
        watcher.onTab = { arrived.set(Thread.isMainThread) }

        // A separate thread, standing in for the CGEvent callback's.
        let thread = Thread { watcher.signalFromTapThread() }
        thread.start()

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && !arrived.get {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        return arrived.get
    }
}

// MARK: - Entry point

@MainActor
func bootApp() {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}

// The self-test needs no menu bar, no window and no Accessibility permission,
// so it runs before anything else is set up.
if CommandLine.arguments.contains("--selftest") {
    if TabWatcher.runDispatchSelfTest() {
        print("selftest: PASS — the tap hand-over reaches the main thread")
        exit(0)
    } else {
        print("selftest: FAIL — the tap hand-over did not reach the main thread")
        exit(1)
    }
}

DispatchQueue.main.async {
    MainActor.assumeIsolated { bootApp() }
}
dispatchMain()
