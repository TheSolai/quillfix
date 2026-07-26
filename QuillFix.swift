// QuillFix — system-wide Tab-to-fix spelling & grammar.
//
// A standalone macOS menu bar app. When the user clicks the menu bar
// icon and chooses "Fix Selected Text", QuillFix:
//   1. Saves the current clipboard
//   2. Copies the user's selection via Cmd+C
//   3. Sends the copied text to a local Ollama model with a "fix
//      spelling and grammar" system prompt
//   4. Puts the corrected text back in the clipboard
//   5. Pastes it via Cmd+V
//   6. Restores the original clipboard
//
// The same logic as the in-Quill Tab-to-fix, but for any text field
// on macOS — TextEdit, Mail, browser compose windows, terminal, etc.
//
// Settings: Ollama URL, model, system prompt — all persisted via
// UserDefaults and edited in a SwiftUI settings window.
//
// Build:
//   swiftc QuillFix.swift -o QuillFix -framework AppKit -framework SwiftUI
//   Then wrap in a .app bundle (see build.sh).

import SwiftUI
import AppKit
import Carbon
import Foundation

// MARK: - Constants

let APP_NAME = "QuillFix"
let APP_VERSION = "1.0.0"

// MARK: - Settings

/// User-editable settings. Persisted via UserDefaults.
struct Settings: Codable {
    var ollamaURL: String = "http://localhost:11434"
    var model: String = "gemma4:31b"
    var systemPrompt: String =
        "You are a careful copy editor. Fix spelling, punctuation, and " +
        "obvious grammar mistakes in the user's text. Preserve the " +
        "writer's voice, formatting, line breaks, and content. " +
        "Do NOT rephrase, expand, or change the meaning. Return ONLY " +
        "the corrected text — no commentary, no quotes, no preamble."
    var hotkeyKeyCode: Int = 48  // Tab
    var hotkeyModifiers: Int = Int(NSEvent.ModifierFlags.control.rawValue)
    var temperature: Double = 0.1
    var autoCopyOnFix: Bool = true  // automatically Cmd+C + Cmd+V
    var showNotifications: Bool = true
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
    func reset() {
        settings = Settings()
    }
}

// MARK: - Ollama client

enum OllamaError: Error, LocalizedError {
    case network(String)
    case http(Int, String)
    case empty
    case decode(String)

    var errorDescription: String? {
        switch self {
        case .network(let s): return "Network: \(s)"
        case .http(let c, let b): return "HTTP \(c): \(b)"
        case .empty: return "Empty response from Ollama"
        case .decode(let s): return "Decode error: \(s)"
        }
    }
}

actor OllamaClient {
    let baseURL: String
    init(baseURL: String) { self.baseURL = baseURL }

    /// Test connectivity and list available models.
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

    /// Send text to Ollama for fixing. Uses /api/generate (simpler than chat).
    func fix(text: String, model: String, systemPrompt: String,
             temperature: Double) async throws -> String {
        let url = URL(string: baseURL + "/api/generate")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 60
        let body: [String: Any] = [
            "model": model,
            "system": systemPrompt,
            "prompt": "Fix the spelling, punctuation, and grammar in the following text. Return ONLY the corrected text.\n\n---\n\(text)\n---\n\nCorrected:",
            "stream": false,
            "options": [
                "temperature": temperature,
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw OllamaError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OllamaError.decode("invalid JSON from Ollama")
        }
        guard let resp = json["response"] as? String else {
            throw OllamaError.empty
        }
        // Strip a few common unwanted wrappers the model sometimes adds.
        return stripWrappers(resp)
    }

    /// Strip common wrapper text the model may emit despite instructions.
    private func stripWrappers(_ s: String) -> String {
        var out = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // Remove leading "Here is the corrected text:" or similar
        let leadingPatterns = [
            "^Here'?s? the corrected text:?\\s*",
            "^Corrected:?\\s*",
            "^Fixed:?\\s*",
            "^Here is the corrected version:?\\s*",
        ]
        for p in leadingPatterns {
            if let r = out.range(of: p, options: [.regularExpression, .caseInsensitive]) {
                out.removeSubrange(r)
            }
        }
        // Strip surrounding quotes
        if (out.hasPrefix("\"") && out.hasSuffix("\"")) ||
           (out.hasPrefix("'") && out.hasSuffix("'")) {
            out = String(out.dropFirst().dropLast())
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Accessibility-based text editor
//
// We use the macOS Accessibility API (AXUIElement) to read the user's
// selection and write back the corrected text. This works in *every*
// text input that supports standard accessibility — Mail compose,
// browser textareas, TextEdit, Notes, Slack, Finder rename, even
// Electron apps and most custom controls. Cmd+C/Cmd+V would also
// work, but it's brittle (depends on the app supporting standard
// copy/paste, fails in password fields, etc.). AX is the proper way.
//
// Required: user must grant Accessibility permission to the app
// in System Settings → Privacy & Security → Accessibility. We
// detect that and prompt the user to grant it if missing.

/// Bundle of state describing the focused text element.
@MainActor
struct FocusedText {
    let element: AXUIElement
    let role: String        // kAXTextFieldRole, kAXTextAreaRole, etc.
    let subrole: String?    // kAXSecureTextFieldSubrole for password fields
    let value: String       // full text content (if available)
    let selectedText: String
    let selectedRange: CFRange
    let appBundleID: String?
    let appName: String?
}

/// Errors raised by the AX-based fixer.
enum AXFixerError: Error, LocalizedError {
    case notTrusted
    case noFocus
    case notText
    case noSelection
    case passwordField
    case terminal
    case readOnly
    case notEditable
    case unsupportedRole
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .notTrusted: return "QuillFix needs Accessibility permission. Open System Settings → Privacy & Security → Accessibility and enable QuillFix."
        case .noFocus: return "No text field is focused. Click into a text field and try again."
        case .notText: return "The focused element isn't a text field."
        case .noSelection: return "No text selected. Select some text first."
        case .passwordField: return "Won't touch password fields."
        case .terminal: return "Won't touch Terminal command lines — too easy to break things."
        case .readOnly: return "The focused field is read-only."
        case .notEditable: return "The focused field can't be edited."
        case .unsupportedRole: return "This kind of text field isn't supported yet."
        case .writeFailed(let s): return "Couldn't write back the fix: \(s)"
        }
    }
}

@MainActor
enum AXFixer {
    /// Returns true if the app has been granted Accessibility permission.
    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Read the current selection (and the full text + range) from the
    /// focused text field. Throws if the user hasn't granted permission,
    /// if there's no focus, or if the focused element isn't suitable.
    static func readSelection() throws -> FocusedText {
        guard isTrusted else { throw AXFixerError.notTrusted }
        let systemWide = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        let focusErr = AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedUIElementAttribute as CFString, &focused
        )
        guard focusErr == .success, let focusedEl = focused else {
            throw AXFixerError.noFocus
        }
        // The focused element might be a UI element; descend until we find
        // something with a selectedText or a value.
        let textEl = descendToTextElement(focusedEl as! AXUIElement) ?? (focusedEl as! AXUIElement)
        // Read role + subrole
        var roleRef: AnyObject?
        AXUIElementCopyAttributeValue(textEl, kAXRoleAttribute as CFString, &roleRef)
        var subroleRef: AnyObject?
        AXUIElementCopyAttributeValue(textEl, kAXSubroleAttribute as CFString, &subroleRef)
        let role = (roleRef as? String) ?? ""
        let subrole = subroleRef as? String

        // Skip password fields
        if subrole == kAXSecureTextFieldSubrole as String {
            throw AXFixerError.passwordField
        }
        // Skip read-only
        if let editable = readBoolAttr(textEl, kAXEnabledAttribute),
           !editable {
            throw AXFixerError.notEditable
        }
        // Skip Terminal/iTerm
        if let bundleID = frontmostAppBundleID(),
           ["com.apple.Terminal", "com.googlecode.iterm2"].contains(bundleID) {
            throw AXFixerError.terminal
        }
        // Accept these text-ish roles
        let acceptedRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String,
            "AXSearchField",  // kAXSearchFieldRole isn't exposed in Swift; string literal
            kAXStaticTextRole as String,  // some apps allow editing these
        ]
        if !acceptedRoles.contains(role) {
            throw AXFixerError.unsupportedRole
        }
        // Read the full value
        var valueRef: AnyObject?
        AXUIElementCopyAttributeValue(textEl, kAXValueAttribute as CFString, &valueRef)
        let fullValue = (valueRef as? String) ?? ""
        // Read the selected text
        var selectedRef: AnyObject?
        let selErr = AXUIElementCopyAttributeValue(
            textEl, kAXSelectedTextAttribute as CFString, &selectedRef
        )
        let selectedText: String
        if selErr == .success, let s = selectedRef as? String {
            selectedText = s
        } else {
            selectedText = ""
        }
        // Read the selected range (NSValue containing CFRange)
        var rangeRef: AnyObject?
        let rangeErr = AXUIElementCopyAttributeValue(
            textEl, kAXSelectedTextRangeAttribute as CFString, &rangeRef
        )
        var selectedRange = CFRange(location: 0, length: 0)
        if rangeErr == .success, let nsValue = rangeRef as? NSValue {
            var r = CFRange()
            nsValue.getValue(&r)
            selectedRange = r
        }
        // If kAXSelectedTextAttribute returned nothing but we have a range
        // and full value, derive selectedText from the range.
        var derivedSelection = selectedText
        if derivedSelection.isEmpty && selectedRange.length > 0 && !fullValue.isEmpty {
            let ns = fullValue as NSString
            if selectedRange.location + selectedRange.length <= ns.length {
                derivedSelection = ns.substring(with: NSRange(location: selectedRange.location, length: selectedRange.length))
            }
        }
        // Get frontmost app info
        let app = frontmostAppInfo()
        return FocusedText(
            element: textEl,
            role: role,
            subrole: subrole,
            value: fullValue,
            selectedText: derivedSelection,
            selectedRange: selectedRange,
            appBundleID: app.bundleID,
            appName: app.name,
        )
    }

    /// Replace the current selection with `newText` in the same focused element.
    static func writeSelection(_ focused: FocusedText, newText: String) throws {
        // Two ways: (a) set the entire value + reset the cursor, or
        // (b) use kAXSelectedTextAttribute which is a writeable attribute
        // on most text fields and is the cleanest approach.
        let writeErr = AXUIElementSetAttributeValue(
            focused.element,
            kAXSelectedTextAttribute as CFString,
            newText as CFTypeRef
        )
        if writeErr != .success {
            // Fall back: replace the entire value, then put the cursor
            // at the end. (Worst-case: the user has to re-select.)
            let ns = focused.value as NSString
            let newFull = ns.replacingCharacters(
                in: NSRange(location: focused.selectedRange.location,
                            length: focused.selectedRange.length),
                with: newText
            )
            let valueErr = AXUIElementSetAttributeValue(
                focused.element, kAXValueAttribute as CFString, newFull as CFTypeRef
            )
            if valueErr != .success {
                throw AXFixerError.writeFailed("AXError \(writeErr.rawValue) → fallback failed (\(valueErr.rawValue))")
            }
        }
    }

    // MARK: - Helpers

    /// Descend through the accessibility tree to find an element that
    /// has kAXSelectedTextAttribute. Some apps wrap the actual text
    /// input in nested containers (NSToolbar > NSView > NSTextField).
    private static func descendToTextElement(_ start: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [start]
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(start)]
        while let el = queue.first {
            queue.removeFirst()
            // If this element has a selectedText or a value attribute, it
            // could be our target.
            var selRef: AnyObject?
            let selErr = AXUIElementCopyAttributeValue(
                el, kAXSelectedTextAttribute as CFString, &selRef
            )
            if selErr == .success, selRef != nil { return el }
            var valRef: AnyObject?
            let valErr = AXUIElementCopyAttributeValue(
                el, kAXValueAttribute as CFString, &valRef
            )
            if valErr == .success, let s = valRef as? String, !s.isEmpty { return el }
            // Recurse into children
            var childrenRef: AnyObject?
            let childErr = AXUIElementCopyAttributeValue(
                el, kAXChildrenAttribute as CFString, &childrenRef
            )
            if childErr == .success, let arr = childrenRef as? [AXUIElement] {
                for c in arr {
                    let oid = ObjectIdentifier(c)
                    if !seen.contains(oid) {
                        seen.insert(oid)
                        queue.append(c)
                    }
                }
            }
        }
        return nil
    }

    private static func readBoolAttr(_ el: AXUIElement, _ name: String) -> Bool? {
        var ref: AnyObject?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &ref)
        if err != .success { return nil }
        if let b = ref as? Bool { return b }
        if let n = ref as? NSNumber { return n.boolValue }
        return nil
    }

    private static func frontmostAppInfo() -> (bundleID: String?, name: String?) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return (nil, nil) }
        return (app.bundleIdentifier, app.localizedName)
    }
    private static func frontmostAppBundleID() -> String? {
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
}

// MARK: - Cmd+C / Cmd+V fallback
//
// Some text fields don't expose writable kAXSelectedTextAttribute. As
// a last resort we fall back to the clipboard: copy the selection via
// Cmd+C, do the fix, then paste the result back via Cmd+V. Slightly
// more disruptive (clobbers the clipboard) but works almost everywhere.

@MainActor
enum ClipboardFallback {
    static func runFix(transform: (String) async throws -> String) async throws -> String {
        let pb = NSPasteboard.general
        let saved = snapshot()
        defer { restore(saved) }
        pb.clearContents()
        sendKey(keyCode: 8, modifiers: .maskCommand)  // Cmd+C
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard let selected = pb.string(forType: .string), !selected.isEmpty else {
            throw AXFixerError.noSelection
        }
        let fixed = try await transform(selected)
        pb.clearContents()
        pb.setString(fixed, forType: .string)
        try? await Task.sleep(nanoseconds: 60_000_000)
        sendKey(keyCode: 9, modifiers: .maskCommand)  // Cmd+V
        try? await Task.sleep(nanoseconds: 200_000_000)
        return fixed
    }

    private struct Snapshot {
        let types: [NSPasteboard.PasteboardType]
        let data: [NSPasteboard.PasteboardType: Data]
    }
    private static func snapshot() -> Snapshot {
        let pb = NSPasteboard.general
        let types = pb.types?.map { $0 } ?? []
        var data: [NSPasteboard.PasteboardType: Data] = [:]
        for t in types {
            if let d = pb.data(forType: t) { data[t] = d }
        }
        return Snapshot(types: types, data: data)
    }
    private static func restore(_ snap: Snapshot) {
        let pb = NSPasteboard.general
        pb.clearContents()
        for t in snap.types {
            if let d = snap.data[t] { pb.setData(d, forType: t) }
        }
    }
    private static func sendKey(keyCode: CGKeyCode, modifiers: CGEventFlags) {
        let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)
        down?.flags = modifiers
        let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false)
        up?.flags = modifiers
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

// MARK: - Permission helper

@MainActor
enum Permission {
    /// Show the standard "QuillFix needs Accessibility permission" alert
    /// with a button that opens System Settings to the right pane.
    static func promptForAccessibility() {
        let alert = NSAlert()
        alert.messageText = "QuillFix needs Accessibility permission"
        alert.informativeText =
            "QuillFix uses the macOS Accessibility API to read the selected text from " +
            "any text field on your Mac and replace it with the corrected version.\n\n" +
            "Click Open System Settings, then enable QuillFix in the list, then come " +
            "back here and try again."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn {
            // Open the Accessibility pane in System Settings
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Fix runner

/// Orchestrates: read selection via AX → call Ollama → write back via AX.
/// Owns the busy state and surfaces status to the UI. If the AX API
/// isn't available (e.g. permission denied or a hostile text field),
/// falls back to the clipboard + Cmd+C/Cmd+V path.
@MainActor
final class FixRunner: ObservableObject {
    @Published var isFixing = false
    @Published var lastStatus: String = ""
    @Published var lastError: String? = nil

    private let client: OllamaClient
    init(client: OllamaClient) { self.client = client }

    func runFix(model: String, systemPrompt: String, temperature: Double) async {
        guard !isFixing else { return }
        isFixing = true
        lastError = nil
        defer { isFixing = false }

        // Step 1: try the AX path
        do {
            let focused = try AXFixer.readSelection()
            let trimmed = focused.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                lastStatus = "No text selected — select some text first"
                return
            }
            lastStatus = "Fixing \(trimmed.count) chars with \(model) in \(focused.appName ?? focused.role)…"
            let fixed = try await client.fix(
                text: focused.selectedText,
                model: model,
                systemPrompt: systemPrompt,
                temperature: temperature,
            )
            let fixedTrim = fixed.trimmingCharacters(in: .whitespacesAndNewlines)
            if fixedTrim.isEmpty {
                lastStatus = "Model returned empty response"
                return
            }
            if fixedTrim == trimmed {
                lastStatus = "No changes needed"
                return
            }
            try AXFixer.writeSelection(focused, newText: fixed)
            lastStatus = "Fixed — \(focused.selectedText.count) → \(fixed.count) chars"
        } catch let axError as AXFixerError {
            switch axError {
            case .notTrusted:
                // Show the permission prompt — user can grant it then retry
                lastError = axError.errorDescription
                lastStatus = "Needs Accessibility permission"
                Permission.promptForAccessibility()
                return
            case .noSelection, .noFocus, .notText, .unsupportedRole:
                // Try the clipboard fallback
                do {
                    let fixed = try await ClipboardFallback.runFix { selected in
                        try await client.fix(
                            text: selected, model: model,
                            systemPrompt: systemPrompt, temperature: temperature
                        )
                    }
                    let trimmed = fixed.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        lastStatus = "Fixed (clipboard fallback) — \(fixed.count) chars"
                    } else {
                        lastStatus = "No changes needed"
                    }
                } catch {
                    lastError = "\(axError.errorDescription ?? "no text field") — \(error.localizedDescription)"
                    lastStatus = "Couldn't fix: \(axError.errorDescription ?? "no text field")"
                }
            case .passwordField, .terminal, .readOnly, .notEditable:
                lastError = axError.errorDescription
                lastStatus = axError.errorDescription ?? "Skipped"
            case .writeFailed(let s):
                // Write-back failed — try the clipboard fallback
                do {
                    _ = try await ClipboardFallback.runFix { selected in
                        try await client.fix(
                            text: selected, model: model,
                            systemPrompt: systemPrompt, temperature: temperature
                        )
                    }
                    lastStatus = "Fixed (clipboard fallback) after AX write failed"
                } catch {
                    lastError = s + " — " + error.localizedDescription
                    lastStatus = "Couldn't write back: \(s)"
                }
            }
        } catch {
            // Unexpected error (probably the network / Ollama call)
            lastError = error.localizedDescription
            lastStatus = "Failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Settings window (SwiftUI)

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
            .padding(.bottom, 4)

            Group {
                Text("Ollama").font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                HStack {
                    Text("URL")
                        .frame(width: 70, alignment: .trailing)
                        .foregroundColor(.secondary)
                    TextField("http://localhost:11434", text: $store.settings.ollamaURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }
                HStack {
                    Text("Model")
                        .frame(width: 70, alignment: .trailing)
                        .foregroundColor(.secondary)
                    if loadingModels {
                        ProgressView().scaleEffect(0.5)
                    } else {
                        Picker("", selection: $store.settings.model) {
                            ForEach(availableModels, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }
                        .frame(width: 240)
                    }
                    Button("Refresh") {
                        Task { await loadModels() }
                    }
                    .controlSize(.small)
                }
                if !availableModels.isEmpty && !availableModels.contains(store.settings.model) {
                    HStack {
                        Text(" ")
                            .frame(width: 70, alignment: .trailing)
                        Text("(model '\(store.settings.model)' isn't in the list — type it manually if needed)")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                    }
                }
                HStack {
                    Text("Temperature")
                        .frame(width: 70, alignment: .trailing)
                        .foregroundColor(.secondary)
                    Slider(value: $store.settings.temperature, in: 0.0...1.0)
                    Text(String(format: "%.2f", store.settings.temperature))
                        .frame(width: 40)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                if let e = modelError {
                    Text(e).font(.system(size: 10)).foregroundColor(.red)
                }
                if let r = testResult {
                    Text(r).font(.system(size: 10)).foregroundColor(.green)
                }
                HStack {
                    Spacer()
                    Button(testing ? "Testing…" : "Test connection") {
                        Task { await testConnection() }
                    }
                    .disabled(testing)
                }
            }
            Divider()

            Group {
                Text("System prompt").font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                TextEditor(text: $store.settings.systemPrompt)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(height: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.gray.opacity(0.4), lineWidth: 1)
                    )
            }

            Divider()

            Group {
                Text("Behavior").font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                Toggle("Show notifications", isOn: $store.settings.showNotifications)
                Toggle("Auto copy / paste (Cmd+C → Cmd+V)", isOn: $store.settings.autoCopyOnFix)
            }

            HStack {
                Spacer()
                Button("Reset to defaults") {
                    store.reset()
                }
            }
            .padding(.top, 4)

            // Last status line
            if !runner.lastStatus.isEmpty {
                Divider()
                Text(runner.lastStatus)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(runner.lastError != nil ? .red : .secondary)
            }
        }
        .padding(20)
        .frame(width: 540, height: 540)
        .task { await loadModels() }
    }

    private func loadModels() async {
        loadingModels = true
        modelError = nil
        defer { loadingModels = false }
        let client = OllamaClient(baseURL: store.settings.ollamaURL)
        do {
            availableModels = try await client.listModels()
            if availableModels.isEmpty {
                modelError = "Ollama is up but returned no models. Pull one with: ollama pull gemma4"
            } else if !availableModels.contains(store.settings.model) {
                // Pick the first one as a sensible default if current isn't valid
                store.settings.model = availableModels[0]
            }
        } catch {
            modelError = "Couldn't reach Ollama at \(store.settings.ollamaURL): \(error.localizedDescription)"
        }
    }

    private func testConnection() async {
        testing = true
        testResult = nil
        defer { testing = false }
        let client = OllamaClient(baseURL: store.settings.ollamaURL)
        do {
            let models = try await client.listModels()
            testResult = "✓ Connected — \(models.count) model(s) available"
        } catch {
            modelError = "Test failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Status item / menu bar UI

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
            // Use the system "wand.and.stars" image; falls back to text
            if let img = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "QuillFix") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "Q"
            }
            button.toolTip = "QuillFix — system-wide spelling & grammar fix"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // Accessibility status (so the user can see at a glance whether
        // the app is trusted — and click to grant it if not).
        if !AXFixer.isTrusted {
            let permItem = NSMenuItem(
                title: "⚠︎  Grant Accessibility permission…",
                action: #selector(grantPermission),
                keyEquivalent: ""
            )
            permItem.target = self
            menu.addItem(permItem)
            menu.addItem(NSMenuItem.separator())
        }
        let fixItem = NSMenuItem(
            title: runner.isFixing ? "Fixing…" : "Fix Selected Text  ⌃⌥F",
            action: #selector(fixSelectedText),
            keyEquivalent: "f"
        )
        fixItem.keyEquivalentModifierMask = [.control, .option]
        fixItem.target = self
        fixItem.isEnabled = !runner.isFixing
        menu.addItem(fixItem)
        if !runner.lastStatus.isEmpty {
            let statusItem = NSMenuItem(title: runner.lastStatus, action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            menu.addItem(statusItem)
        }
        // Show which app+role is focused, so the user knows the AX API
        // actually saw something. (Only meaningful when trusted.)
        if AXFixer.isTrusted {
            if let info = frontmostInfo() {
                let infoItem = NSMenuItem(
                    title: "Focused: \(info.name ?? "?")",
                    action: nil, keyEquivalent: ""
                )
                infoItem.isEnabled = false
                menu.addItem(infoItem)
            }
        }
        menu.addItem(NSMenuItem.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem.separator())
        let aboutItem = NSMenuItem(title: "About QuillFix", action: #selector(about), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)
        let quitItem = NSMenuItem(title: "Quit QuillFix", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func frontmostInfo() -> (name: String?, bundleID: String?)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return (app.localizedName, app.bundleIdentifier)
    }

    @objc private func grantPermission() {
        Permission.promptForAccessibility()
    }

    @objc private func fixSelectedText() {
        Task { @MainActor in
            await runner.runFix(
                model: store.settings.model,
                systemPrompt: store.settings.systemPrompt,
                temperature: store.settings.temperature,
            )
            if store.settings.showNotifications {
                let n = NSUserNotification()
                n.title = "QuillFix"
                n.informativeText = runner.lastStatus
                n.deliveryDate = Date()
                NSUserNotificationCenter.default.deliver(n)
            }
        }
    }

    @objc private func openSettings() {
        if let w = settingsWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(store: store, runner: runner, onClose: {
            self.settingsWindow?.close()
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

    @objc private func about() {
        let alert = NSAlert()
        alert.messageText = "QuillFix"
        alert.informativeText =
            "v\(APP_VERSION) — system-wide spelling & grammar fix using a local Ollama model.\n\n" +
            "Select text anywhere on your Mac, then choose Fix Selected Text from the menu bar icon " +
            "(or press ⌃⌥F). The selected text is sent to your local Ollama instance and replaced with " +
            "the corrected version."
        alert.runModal()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - App delegate + main

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusItemController?
    private var store: SettingsStore?
    private var runner: FixRunner?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // No dock icon — this is a menu bar app.
        NSApp.setActivationPolicy(.accessory)
        let store = SettingsStore()
        self.store = store
        let url = store.settings.ollamaURL
        let runner = FixRunner(client: OllamaClient(baseURL: url))
        self.runner = runner
        statusController = StatusItemController(store: store, runner: runner)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // No-op; nothing to clean up.
    }
}

// Swift script entry point — top-level await isn't available, so we
// hand off to NSApp via the standard run loop pattern.
@MainActor
func bootApp() {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}

// Dispatch the boot on the main actor. dispatchMain() at the end
// keeps the process alive while the dispatch queue is processed.
DispatchQueue.main.async {
    MainActor.assumeIsolated { bootApp() }
}
dispatchMain()
