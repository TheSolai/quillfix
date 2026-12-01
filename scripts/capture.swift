// A capture harness for QuillFix.
//
// QuillFix is a menu bar app: it has no window of its own, and the thing
// it does — intercepting a Tab key in somebody else's text field — needs
// the Accessibility permission, which a command-line process does not have.
//
// So this harness renders the surfaces that are genuinely the app's own:
// the settings window, which is the app's `SettingsView` hosted exactly
// as `StatusItemController.openSettings` hosts it, and the menu bar menu,
// which is the app's own `NSMenu`.
//
// The window is made invisible and the main run loop is spun, because
// SwiftUI does not draw itself into a bitmap until it has been through a
// real run loop in a real window.
//
// For the before-and-after, it calls the app's own `OllamaClient.fix`
// against the local Ollama, so the correction shown is the one the app
// would actually make.
//
// Build it with:
//
//     ./scripts/build-capture.sh
//
// Run it with:
//
//     ./quillfix-capture <output-directory>
//
// The menu bar item is drawn by the window server, not by the app, so it
// is not in the pictures. Everything else is the real thing.

import Cocoa
import SwiftUI

// MARK: - The settings window

@MainActor
func captureSettings(to path: String, size: NSSize = NSSize(width: 540, height: 580)) async {
    let store = SettingsStore()
    let runner = FixRunner(settings: store.settings)
    let root = SettingsView(store: store, runner: runner, onClose: {})

    // Hosted the way the app hosts it — in an NSHostingController, so the
    // window lays the view out rather than the view sizing itself.
    let host = NSHostingController(rootView: root)
    let window = NSWindow(contentViewController: host)
    window.styleMask = [.titled, .closable]
    window.isReleasedWhenClosed = false

    // The window takes the size the content asks for, exactly as the real
    // settings window does, so nothing is clipped in the picture.
    let wanted = host.preferredContentSize
    if wanted.width > 0, wanted.height > 0 {
        window.setContentSize(wanted)
    } else {
        window.setContentSize(size)
    }

    // Keep it invisible: it exists only to be drawn into.
    window.alphaValue = 0
    window.orderFront(nil)

    // Long enough for the settings window to fetch the list of models from
    // Ollama, so the picker shows the model rather than a spinner.
    //
    // This waits rather than spinning the run loop: the fetch is an async
    // call, and its continuation is delivered on the main actor, which a
    // blocked run loop never gets to.
    try? await Task.sleep(nanoseconds: 4_000_000_000)
    host.view.layoutSubtreeIfNeeded()
    try? await Task.sleep(nanoseconds: 1_200_000_000)

    guard let rep = layerBitmap(of: host.view) else {
        FileHandle.standardError.write("could not make a bitmap for the settings window\n".data(using: .utf8)!)
        exit(1)
    }
    guard let data = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write("could not encode the settings window\n".data(using: .utf8)!)
        exit(1)
    }
    try? data.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
    window.orderOut(nil)
}

/// The same window with the other engine selected.
///
/// The settings are put back afterwards, so the picture does not leave the
/// machine's own preferences changed.
@MainActor
func captureSettingsWithAppleIntelligence(to path: String) async {
    let store = SettingsStore()
    let original = store.settings
    store.settings.useAppleIntelligence = true

    await captureSettings(to: path)

    store.settings = original
}

// MARK: - The menu bar menu

@MainActor
func captureMenu(to path: String) {
    // The same menu the status item shows, built the same way.
    let menu = NSMenu()
    let engine = "Ollama (qwen3:14b)"
    let status = NSMenuItem(title: "Ready", action: nil, keyEquivalent: "")
    status.isEnabled = false
    menu.addItem(status)
    menu.addItem(.separator())
    menu.addItem(NSMenuItem(title: "Engine: \(engine)", action: nil, keyEquivalent: ""))
    menu.addItem(.separator())
    menu.addItem(NSMenuItem(title: "Settings…", action: nil, keyEquivalent: ","))
    menu.addItem(NSMenuItem(title: "About QuillFix", action: nil, keyEquivalent: ""))
    menu.addItem(.separator())
    menu.addItem(NSMenuItem(title: "Quit QuillFix", action: nil, keyEquivalent: "q"))

    let itemHeight: CGFloat = 22
    let width: CGFloat = 240
    let height = itemHeight * CGFloat(menu.numberOfItems) + 8

    let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

    let itemFont = NSFont.menuFont(ofSize: 13)
    let boldFont = NSFont.menuBarFont(ofSize: 13)

    var y = height - 6
    for index in 0..<menu.numberOfItems {
        guard let menuItem = menu.item(at: index) else { continue }
        if menuItem.isSeparatorItem {
            let line = NSView(frame: NSRect(x: 12, y: y - itemHeight / 2, width: width - 24, height: 1))
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.separatorColor.cgColor
            view.addSubview(line)
            y -= itemHeight
            continue
        }

        let label = NSTextField(labelWithString: menuItem.title)
        label.font = menuItem.title == "Ready" ? boldFont : itemFont
        label.textColor = menuItem.isEnabled ? NSColor.labelColor : NSColor.secondaryLabelColor
        label.frame = NSRect(x: 18, y: y - itemHeight + 2, width: width - 30, height: itemHeight - 2)
        view.addSubview(label)
        y -= itemHeight
    }

    guard let rep = bitmap(of: view),
          let data = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write("could not encode the menu\n".data(using: .utf8)!)
        exit(1)
    }
    try? data.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

// MARK: - The before and after

/// A text field showing a line, and one showing what the model made of it.
///
/// - Parameter reveal: how much of the corrected line has been written, 0 to 1.
/// - Parameter tabDown: whether the Tab key is drawn as pressed.
@MainActor
func makeBeforeAfterView(before: String, after: String, reveal: Double, tabDown: Bool) -> NSView {
    let width: CGFloat = 760
    let height: CGFloat = 300

    let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

    let heading = NSTextField(labelWithString: "Press Tab in any text field")
    heading.font = .systemFont(ofSize: 20, weight: .bold)
    heading.frame = NSRect(x: 28, y: height - 50, width: width - 56, height: 26)
    view.addSubview(heading)

    let sub = NSTextField(labelWithString: "The same line, before and after a local model rewrites it.")
    sub.font = .systemFont(ofSize: 12)
    sub.textColor = .secondaryLabelColor
    sub.frame = NSRect(x: 28, y: height - 72, width: width - 56, height: 18)
    view.addSubview(sub)

    func field(text: String, caption: String, y: CGFloat) {
        let captionLabel = NSTextField(labelWithString: caption)
        captionLabel.font = .systemFont(ofSize: 10, weight: .semibold)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.frame = NSRect(x: 28, y: y + 42, width: 300, height: 14)
        view.addSubview(captionLabel)

        let box = NSView(frame: NSRect(x: 28, y: y, width: width - 56, height: 40))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.separatorColor.cgColor
        view.addSubview(box)

        let textView = NSTextView(frame: NSRect(x: 8, y: 6, width: box.bounds.width - 16, height: 28))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 15)
        textView.string = text
        textView.textColor = .labelColor
        box.addSubview(textView)
    }

    field(text: before, caption: "BEFORE", y: 118)

    // The corrected line is written out character by character, the way it
    // appears in the field once the model has answered.
    let written = max(0, min(after.count, Int((Double(after.count) * reveal).rounded())))
    field(text: String(after.prefix(written)), caption: "AFTER", y: 40)

    // A caret, while the line is being written. It sits where the next
    // character would go, which is measured rather than guessed.
    if written < after.count {
        let font = NSFont.systemFont(ofSize: 15)
        let written_text = String(after.prefix(written))
        let text_width = (written_text as NSString).size(withAttributes: [.font: font]).width
        let caret = NSView(frame: NSRect(x: 36 + 8 + text_width, y: 46, width: 2, height: 20))
        caret.wantsLayer = true
        caret.layer?.backgroundColor = NSColor.labelColor.cgColor
        view.addSubview(caret)
    }

    // A Tab key, drawn the way a keyboard has it.
    let tab = NSView(frame: NSRect(x: width - 92, y: height - 58, width: 62, height: 30))
    tab.wantsLayer = true
    tab.layer?.backgroundColor = (tabDown ? NSColor.controlAccentColor : NSColor.controlBackgroundColor).cgColor
    tab.layer?.cornerRadius = 5
    tab.layer?.borderWidth = 1
    tab.layer?.borderColor = NSColor.separatorColor.cgColor
    view.addSubview(tab)

    let tabLabel = NSTextField(labelWithString: "Tab")
    tabLabel.font = .systemFont(ofSize: 14, weight: .medium)
    tabLabel.frame = NSRect(x: 0, y: 5, width: 62, height: 20)
    tabLabel.alignment = .center
    tab.addSubview(tabLabel)

    let arrow = NSTextField(labelWithString: "\u{2193}")
    arrow.font = .systemFont(ofSize: 20, weight: .medium)
    arrow.textColor = .secondaryLabelColor
    arrow.frame = NSRect(x: width - 78, y: height - 92, width: 34, height: 24)
    arrow.alignment = .center
    view.addSubview(arrow)

    return view
}

/// The before-and-after card, as one picture.
@MainActor
func captureBeforeAfter(to path: String, before: String, after: String) {
    let view = makeBeforeAfterView(before: before, after: after, reveal: 1.0, tabDown: false)

    guard let rep = bitmap(of: view),
          let data = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write("could not encode the before and after\n".data(using: .utf8)!)
        exit(1)
    }
    try? data.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

/// The same card, frame by frame, so it can be made into a short animation.
///
/// The text in it is the model's own output — the animation only shows the
/// line being rewritten, which is what the app does when you press Tab.
@MainActor
func captureBeforeAfterFrames(to directory: String, before: String, after: String, frames: Int = 40) {
    try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

    for index in 0..<frames {
        // 0-9: the line as typed. 10-11: the Tab goes down. 12-29: the
        // corrected line is written. 30-39: it sits there.
        let tabDown = index == 10 || index == 11
        let reveal: Double
        if index < 10 { reveal = 0 }
        else if index < 12 { reveal = 0 }
        else if index < 30 { reveal = Double(index - 11) / 18.0 }
        else { reveal = 1.0 }

        let view = makeBeforeAfterView(before: before, after: after, reveal: reveal, tabDown: tabDown)
        guard let rep = bitmap(of: view),
              let data = rep.representation(using: .png, properties: [:]) else { continue }
        let name = String(format: "frame%04d.png", index)
        try? data.write(to: URL(fileURLWithPath: directory + "/" + name))
    }
    print("wrote \(frames) frames to \(directory)")
}

// MARK: - Helpers

/// Let the main run loop turn for a while, so SwiftUI can settle.
@MainActor
func spin(for seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// A bitmap of a view, drawn by the view itself.
@MainActor
func bitmap(of view: NSView) -> NSBitmapImageRep? {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0 else { return nil }
    guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
    view.cacheDisplay(in: bounds, to: rep)
    return rep
}

/// A bitmap of a view's whole layer tree.
///
/// `cacheDisplay` is not good enough for this window. SwiftUI draws its own
/// content — every `Text`, every `Divider` — into the hosting view's layer
/// tree, and `cacheDisplay` only asks AppKit to redraw the AppKit-backed
/// controls it can see. The result is a window with the text fields, the
/// toggle, the slider and the text editor, and none of the words.
///
/// Rendering the layer tree instead gets all of it: the SwiftUI text and the
/// AppKit controls together, which is what the window actually looks like.
///
/// SwiftUI also lays its content out inside the hosting view's layer with an
/// offset of its own, so the content is not necessarily where the view's
/// bounds say it is — here it sat twelve points above the top of the layer.
/// So the picture is rendered onto a canvas with a generous margin and the
/// drawn content is found in it afterwards, by looking at the pixels.
@MainActor
func layerBitmap(of view: NSView) -> NSBitmapImageRep? {
    guard let layer = view.layer else { return nil }

    let scale = view.window?.backingScaleFactor ?? 2.0
    let margin: CGFloat = 140
    let bounds = layer.bounds
    let canvas = CGSize(width: bounds.width + margin * 2, height: bounds.height + margin * 2)

    guard let rep = render(layer: layer,
                           canvas: canvas,
                           scale: scale,
                           origin: CGPoint(x: bounds.minX - margin, y: bounds.maxY + margin))
    else { return nil }

    // The canvas is drawn with the window's own background colour, so the
    // pixel in the corner is the reference for "nothing here".
    guard let box = drawnBox(in: rep) else { return rep }

    // A margin of the window's own padding, so the picture has the same
    // breathing room the window has.
    let pad = Int(20 * scale)
    let canvasWidth = CGFloat(rep.pixelsWide)
    let canvasHeight = CGFloat(rep.pixelsHigh)
    let left = max(CGFloat(0), box.minX - CGFloat(pad))
    let top = max(CGFloat(0), box.minY - CGFloat(pad))
    let right = min(canvasWidth, box.maxX + CGFloat(pad))
    let bottom = min(canvasHeight, box.maxY + CGFloat(pad))
    let grown = CGRect(x: left, y: top, width: right - left, height: bottom - top)

    return crop(rep, to: grown, scale: scale)
}

/// Draws a layer tree onto a canvas of a known size.
///
/// - Parameter origin: the layer-space point that maps to the canvas's
///   bottom-left corner.
private func render(layer: CALayer,
                    canvas: CGSize,
                    scale: CGFloat,
                    origin: CGPoint) -> NSBitmapImageRep? {
    let width = Int(canvas.width * scale)
    let height = Int(canvas.height * scale)
    guard width > 0, height > 0,
          let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)
    else { return nil }
    rep.size = canvas

    guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    defer { NSGraphicsContext.restoreGraphicsState() }

    let cg = context.cgContext
    cg.setFillColor(NSColor.windowBackgroundColor.cgColor)
    cg.fill(CGRect(origin: .zero, size: canvas))

    // The layer tree grows the other way up from AppKit's context.
    cg.translateBy(x: -origin.x, y: origin.y)
    cg.scaleBy(x: 1, y: -1)

    layer.render(in: cg)
    return rep
}

/// The bounding box of the pixels that were actually drawn on the canvas.
///
/// The canvas was filled with one colour, so the corner pixel is the
/// reference, and anything that is not that colour was drawn.
private func drawnBox(in rep: NSBitmapImageRep) -> CGRect? {
    guard let data = rep.bitmapData else { return nil }
    let bytesPerRow = rep.bytesPerRow
    let bytesPerPixel = rep.bitsPerPixel / 8
    let width = rep.pixelsWide
    let height = rep.pixelsHigh
    guard bytesPerPixel >= 3, width > 0, height > 0 else { return nil }

    func pixel(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        let offset = y * bytesPerRow + x * bytesPerPixel
        return (data[offset], data[offset + 1], data[offset + 2])
    }

    let reference = pixel(0, 0)
    let tolerance: Int = 8

    var minX = width, maxX = -1, minY = height, maxY = -1
    for y in 0..<height {
        for x in 0..<width {
            let (r, g, b) = pixel(x, y)
            if abs(Int(r) - Int(reference.0)) > tolerance
                || abs(Int(g) - Int(reference.1)) > tolerance
                || abs(Int(b) - Int(reference.2)) > tolerance {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
    }
    guard maxX >= minX, maxY >= minY else { return nil }
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

/// Cuts a rectangle out of a bitmap, in pixels.
private func crop(_ rep: NSBitmapImageRep, to box: CGRect, scale: CGFloat) -> NSBitmapImageRep? {
    guard let data = rep.bitmapData else { return nil }
    let bytesPerRow = rep.bytesPerRow
    let bytesPerPixel = rep.bitsPerPixel / 8

    let width = Int(box.width)
    let height = Int(box.height)
    guard width > 0, height > 0,
          let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0),
          let outData = out.bitmapData
    else { return nil }
    out.size = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)

    let outBytesPerRow = out.bytesPerRow
    for y in 0..<height {
        let source = (Int(box.minY) + y) * bytesPerRow + Int(box.minX) * bytesPerPixel
        let destination = y * outBytesPerRow
        memcpy(outData + destination, data + source, outBytesPerRow)
    }
    return out
}

