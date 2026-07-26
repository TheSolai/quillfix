# QuillFix

A tiny macOS menu bar app that fixes spelling and grammar in **any**
text field on your Mac, using a local Ollama model. The same idea as
Quill's in-editor Tab-to-fix, but system-wide.

## What it does

- Lives in your menu bar (no dock icon, no window).
- Reads your selection using the **macOS Accessibility API**
  (works in Mail compose, browser textareas, TextEdit, Notes, Slack,
  Finder rename, Terminal is intentionally skipped, password fields
  are skipped, anywhere a text input has focus and supports AX).
- Sends the text to your local Ollama with a "fix spelling and
  grammar only" prompt.
- Writes the corrected text back into the same field.
- All in one click. Or ⌃⌥F.

## Quick start

```bash
cd ~/Projects/QuillFix
./build.sh
open build/QuillFix.app
```

Then grant Accessibility permission when prompted (or via the menu bar
→ "Grant Accessibility permission…"). Make sure Ollama is running
locally with a model pulled. Click the menu bar icon, choose
**Fix Selected Text** (or press ⌃⌥F) with text selected in any app.
Done.

## How it works

When you trigger a fix:

1. The app checks if it has Accessibility permission. If not, it shows
   a prompt that opens System Settings → Privacy & Security →
   Accessibility so you can grant it.
2. The app asks macOS for the currently focused accessibility element.
3. If that element is a text-like role (text field, text area, search
   field, combo box, or editable static text) — and it's not a
   password field or Terminal — it reads the selected text.
4. The text is sent to Ollama with a careful system prompt that
   constrains the model to fixing only — no rephrasing, no
   commentary.
5. The corrected text is written back into the same focused element
   via `kAXSelectedTextAttribute` (replaces the selection in place).
6. If the AX write fails for any reason, the app falls back to a
   clipboard + Cmd+C/Cmd+V path.

## Where it works

Tested mentally against: Mail compose windows, TextEdit, Notes,
Safari/Chrome textareas, Slack message box, Finder file rename,
Spotlight search, browser URL bars (with selection), VS Code, Atom,
Sublime, terminal emulators are **deliberately skipped**, password
fields are **deliberately skipped**.

If a focused field doesn't expose `kAXSelectedTextAttribute` as
writable, the app falls back to clipboard-based fix (Cmd+C then
Cmd+V). The user's clipboard is preserved.

## Settings

Stored in `UserDefaults` under `QuillFix.settings.v1`. Edit via the
menu bar → **Settings…**.

| Setting | Default | Notes |
|---|---|---|
| Ollama URL | `http://localhost:11434` | Any Ollama-compatible server |
| Model | `gemma4:31b` | Dropdown auto-populates from `/api/tags` |
| Temperature | 0.1 | Low — keeps the fix conservative |
| System prompt | *(see Settings)* | Tuned for "fix only" behaviour |

## Files

- `QuillFix.swift` — single-file app (SettingsStore, OllamaClient,
  AXFixer, ClipboardFallback, FixRunner, SwiftUI settings view,
  menu bar status item).
- `build.sh` — compiles the Swift and wraps it in a `.app` bundle
  with the right Info.plist (including `NSAccessibilityUsageDescription`).

## Hotkey

⌃⌥F (Control + Option + F). The menu bar item always shows whether
the app has Accessibility permission, and clicking the warning row
opens System Settings.

## Requirements

- macOS 13+
- Ollama running locally (`ollama serve`)
- A pulled model, e.g. `ollama pull gemma4:31b`
- Accessibility permission granted to `QuillFix.app`

## Roadmap

- Configurable global hotkey
- Inline diff preview before applying
- Multiple named profiles (e.g. "fix only" vs "rewrite" vs "summarize")
- Service-menu entry ("Services → Fix Selection") as a second
  invocation path

## License

Personal project. Use freely.
