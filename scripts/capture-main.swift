// The entry point for the capture harness.
//
// It lives in its own file because Swift only allows top-level code in
// a file called main.swift.
//
// The work is done inside an application launch cycle, because SwiftUI
// does not draw itself until it has been through a real run loop in a
// real window. The window is made invisible, so nothing appears on the
// screen while the pictures are taken.

import Cocoa

let arguments = CommandLine.arguments
guard arguments.count > 1 else {
    FileHandle.standardError.write("usage: quillfix-capture <output-directory>\n".data(using: .utf8)!)
    exit(2)
}
let outputDirectory = arguments[1]
try? FileManager.default.createDirectory(
    atPath: outputDirectory,
    withIntermediateDirectories: true
)

// The demo line. Invented, and with real mistakes in it.
let before = "i recieve teh package and it was verry good, thankyu"

final class Capture: NSObject, NSApplicationDelegate {
    let outputDirectory: String
    let before: String

    init(outputDirectory: String, before: String) {
        self.outputDirectory = outputDirectory
        self.before = before
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The app's own palette: the settings window is a normal window.
        NSApp.appearance = NSAppearance(named: .aqua)

        Task { @MainActor in
            // The correction is made by the app's own client, against the
            // local model, so the text shown is the one the app would write.
            let after: String
            do {
                let client = OllamaClient(baseURL: "http://localhost:11434")
                after = try await client.fix(
                    text: self.before,
                    model: "qwen3:14b",
                    systemPrompt: Settings().systemPrompt,
                    temperature: 0.1
                )
                print("the local model returned: \(after)")
            } catch {
                FileHandle.standardError.write(
                    "the local model could not be reached: \(error)\n".data(using: .utf8)!
                )
                exit(1)
            }

            await captureSettings(to: "\(self.outputDirectory)/01-settings.png")
            await captureSettingsWithAppleIntelligence(to: "\(self.outputDirectory)/04-settings-apple.png")
            captureMenu(to: "\(self.outputDirectory)/02-menu.png")
            captureBeforeAfter(
                to: "\(self.outputDirectory)/03-before-after.png",
                before: self.before,
                after: after
            )
            captureBeforeAfterFrames(
                to: self.outputDirectory + "/frames",
                before: self.before,
                after: after
            )
            print("done")
            NSApp.terminate(nil)
        }
    }
}

let capture = Capture(outputDirectory: outputDirectory, before: before)
NSApplication.shared.delegate = capture
NSApplication.shared.setActivationPolicy(.regular)
NSApplication.shared.run()
