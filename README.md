# QuillFix

**Press Tab to fix spelling and grammar in any text field.**

QuillFix sits in your menu bar. Whenever you press Tab in a text field — Mail, Safari, TextEdit, Notes, Slack, whatever — QuillFix silently intercepts it, fixes all text from the cursor to the end of the line using a local Ollama model (or Apple Intelligence), writes the correction back, then sends the Tab to the app so focus still moves normally.

No selecting, no copying, no pasting. Just type and Tab.

---

## Get it

**£5** — the built app, in one download:

**[amrree.gumroad.com/l/quillfix](https://amrree.gumroad.com/l/quillfix)**

[Store page](https://thesolai.github.io/store/quillfix/) · [See it running](https://thesolai.github.io/quillfix/)

```bash
unzip QuillFix-1.0.0-macos-arm64.zip
xattr -dr com.apple.quarantine "QuillFix.app"   # if macOS flagged the download
./QuillFix.app/Contents/MacOS/QuillFix
```

One small binary — 400 KB, native Swift, no runtime to install.

**Launch the binary, not the bundle.** `open QuillFix.app` puts the app in a
LaunchServices context where the event tap is blocked, and QuillFix then
appears to do nothing. Run
`./QuillFix.app/Contents/MacOS/QuillFix` instead. The Setup section below
says the same thing, and why.

The source is **MIT licensed and free on GitHub**, and the release carries it.
£5 buys the built app, an install that puts it where you want it, and an email
address when it breaks — not access to the code. If you would rather build it
yourself, the section below is how.

---

## Requirements

- macOS
- **Accessibility permission** — required for reading and writing text in other apps (System Settings → Privacy & Security → Accessibility → enable QuillFix)
- **Ollama** running locally (`ollama serve`) — or Apple Intelligence (macOS 26+)

## Setup

```bash
# Install Ollama and pull a model
brew install ollama
ollama pull gemma4:31b   # or any model you prefer

# Build the app
./build.sh

# Run it
./build/QuillFix.app/Contents/MacOS/QuillFix
```

> **Launch the binary, not the bundle.** `open QuillFix.app` puts the app in a
> LaunchServices context where the event tap is blocked, and QuillFix then
> appears to do nothing. Run
> `./build/QuillFix.app/Contents/MacOS/QuillFix` instead. This is a known
> macOS restriction, not a bug in the app.

On first launch, macOS will prompt you to grant Accessibility permission.
QuillFix won't work without it.

## Usage

1. Click into any text field and start typing.
2. Press **Tab** when you want to fix the text from the cursor to the end of the line.
3. QuillFix reads the text, sends it to the model, replaces it in place, then sends Tab to the app.
4. The menu bar icon shows status — click it to see what happened or change settings.

If the model makes no changes, QuillFix does nothing (Tab still moves focus normally).

If QuillFix cannot service a Tab — a fix is already running, or the app has
not been granted Accessibility — it **passes the Tab straight through**
instead of swallowing it. A key interceptor that breaks the keyboard when it
fails is worse than no interceptor at all.

## Settings

Click the menu bar icon → **Settings** to change:

- **Engine**: Ollama (local, default) or Apple Intelligence
- **Ollama URL**: defaults to `http://localhost:11434`
- **Model**: pick from whatever you have pulled (`ollama list`)
- **System prompt**: what the model is told to do
- **Temperature**: creativity vs precision (lower = more precise)
- **Notifications**: show status in the menu bar

## Engine notes

### Ollama
Runs entirely locally — no data leaves your machine. Any Ollama model works; smaller models like `gemma4:31b`, `qwen3:14b`, or `phi4-mini` are fast enough for real-time use.

### Apple Intelligence
Uses macOS Writing Tools when available (macOS 26+). Falls back to Ollama if AI is unavailable.

## The self-test

QuillFix intercepts a key **system-wide**, so the part that matters most is
the hand-over from the CGEvent tap's thread to the main thread. That hand-over
used to fail silently: the Tab was swallowed and nothing happened.

The app ships a self-test for it. It needs no Accessibility permission and
never touches the keyboard:

```bash
./build/QuillFix.app/Contents/MacOS/QuillFix --selftest
```

```
selftest: PASS — the tap hand-over reaches the main thread
```

It signals the run loop source from a separate thread and checks that the
callback arrives on the main thread — the same hand-over the event tap uses.

## Uninstall

```bash
# Remove the app
rm -rf /Applications/QuillFix.app
# Clear settings
defaults delete com.quillfix.app
```

## Licence

MIT — see `LICENSE`.
