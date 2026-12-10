import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Key names and shortcuts.
public enum ComputerKeys {
    public struct Chord: Equatable, Sendable {
        public var key: String
        public var command = false, shift = false, option = false, control = false

        var flags: CGEventFlags {
            var bits: CGEventFlags = []
            if command { bits.insert(.maskCommand) }
            if shift { bits.insert(.maskShift) }
            if option { bits.insert(.maskAlternate) }
            if control { bits.insert(.maskControl) }
            return bits
        }
    }

    /// US-layout virtual key codes.
    static let codes: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "enter": 36, "return": 36, "tab": 48, "space": 49, "backspace": 51, "delete": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    /// Nil for a name that is not a known key with known modifiers: an unknown name must not be
    /// sent, because key code 0 is the letter A.
    public static func parse(_ raw: String) -> Chord? {
        var text = raw.lowercased().trimmingCharacters(in: .whitespaces)
        var literal: String?
        // "cmd+-" and "cmd++" name the separator itself as the key.
        if text == "-" || text == "+" {
            literal = text; text = ""
        } else if text.hasSuffix("+-") || text.hasSuffix("++") || text.hasSuffix("--") {
            literal = String(text.suffix(1)); text = String(text.dropLast(2))
        }
        var parts = text.split(whereSeparator: { $0 == "+" || $0 == "-" }).map(String.init)
        guard var key = literal ?? parts.popLast() else { return nil }
        var chord = Chord(key: "")
        if key == "+" { key = "="; chord.shift = true }
        guard codes[key] != nil else { return nil }
        chord.key = key
        for part in parts {
            switch part {
            case "cmd", "command", "super", "meta": chord.command = true
            case "shift": chord.shift = true
            case "opt", "option", "alt": chord.option = true
            case "ctrl", "control": chord.control = true
            default: return nil
            }
        }
        return chord
    }

    /// Why a chord is never sent, or nil. Quit and close take any extra modifiers: cmd+shift+Q logs out.
    public static func refusal(_ chord: Chord) -> String? {
        if chord.command, chord.key == "q" || chord.key == "w" { return "Quit, close, log out and lock screen shortcuts are not allowed." }
        if chord.command, chord.key == "escape" || chord.key == "esc" { return "Force Quit is not allowed." }
        return nil
    }
}

/// Text as key events: runs of at most 20 UTF-16 units that never split a visible character, with
/// Return and Tab as real keys.
public enum ComputerTyping {
    public enum Piece: Equatable, Sendable {
        case text(String)
        case key(UInt16)
    }

    public static let maxCharacters = 4_000

    public static func pieces(_ text: String) -> [Piece] {
        var out: [Piece] = []
        var run = ""
        func flush() {
            if !run.isEmpty { out.append(.text(run)); run = "" }
        }
        for character in text {
            switch character {
            case "\n", "\r", "\r\n": flush(); out.append(.key(36))
            case "\t": flush(); out.append(.key(48))
            default:
                if run.utf16.count + String(character).utf16.count > 20 { flush() }
                run.append(character)
            }
        }
        flush()
        return out
    }
}

/// The main display as the model sees it: scaled to at most 1456 pixels wide, origin top-left.
public struct ComputerScreen: Equatable, Sendable {
    public static let maxWidth: Double = 1456

    /// The display's size in points; its origin is the origin of global event coordinates.
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public static var main: ComputerScreen {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return ComputerScreen(width: bounds.width, height: bounds.height)
    }

    var scale: Double { min(1, Self.maxWidth / max(1, width)) }
    public var pixelWidth: Int { max(1, Int((width * scale).rounded())) }
    public var pixelHeight: Int { max(1, Int((height * scale).rounded())) }

    /// Screenshot pixel to event point. Nil outside the screenshot.
    public func point(x: Double, y: Double) -> CGPoint? {
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < Double(pixelWidth), y < Double(pixelHeight) else { return nil }
        return CGPoint(x: x / scale, y: y / scale)
    }

    /// A region given in screenshot pixels, as display points. Nil when too small or off screen.
    public func region(x: Double, y: Double, width: Double, height: Double) -> CGRect? {
        guard [x, y, width, height].allSatisfy(\.isFinite), width >= 10, height >= 10 else { return nil }
        let part = CGRect(x: x, y: y, width: width, height: height)
            .intersection(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard !part.isNull, part.width >= 1, part.height >= 1 else { return nil }
        return CGRect(x: part.minX / scale, y: part.minY / scale, width: part.width / scale, height: part.height / scale)
    }
}

public struct ComputerError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// Screen capture and synthetic input on this Mac.
public enum ComputerControl {

    // MARK: - Pixels

    /// A PNG of the main display, or of `region` of it enlarged, without this app's windows.
    public static func capture(region: CGRect? = nil, to directory: URL) async throws -> URL {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw ComputerError("Screen Recording is off for SwiftOpenWork. Turn it on in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw ComputerError("No main display to capture.")
        }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let screen = ComputerScreen.main
        let config = SCStreamConfiguration()
        config.showsCursor = region == nil
        if let region {
            let enlarge = min(4, ComputerScreen.maxWidth / region.width)
            config.sourceRect = region
            config.width = max(1, Int(region.width * enlarge))
            config.height = max(1, Int(region.height * enlarge))
        } else {
            config.width = screen.pixelWidth
            config.height = screen.pixelHeight
        }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw ComputerError("Could not encode the screenshot.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("screen-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).png")
        try png.write(to: url)
        return url
    }

    // MARK: - Guards

    private static var ownPid: pid_t { ProcessInfo.processInfo.processIdentifier }

    static func requireAccessibility() throws {
        guard !AXIsProcessTrusted() else { return }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        throw ComputerError("Accessibility is off for SwiftOpenWork. Turn it on in System Settings → Privacy & Security → Accessibility.")
    }

    /// Approving a call leaves this app in front. Hand focus back to the app behind it, so input
    /// goes where the screenshot showed it, never into this app.
    @MainActor
    static func yieldToOtherApp() async throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPid else { return }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            guard let pid = window[kCGWindowOwnerPID as String] as? Int32, pid != ownPid,
                  let app = NSRunningApplication(processIdentifier: pid) else { continue }
            NSApp.yieldActivation(to: app)
            app.activate()
            break
        }
        try await Task.sleep(nanoseconds: 400_000_000)
    }

    /// Whether the topmost window at a screen point is one of ours. Layers above 199 are the cursor
    /// and system overlays.
    static func isOwnWindow(at point: CGPoint) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows {
            let layer = window[kCGWindowLayer as String] as? Int ?? 0
            guard layer >= 0, layer < 200, (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point)
            else { continue }
            // The Dock owns a screen-sized transparent window.
            if window[kCGWindowOwnerName as String] as? String == "Dock", rect.width >= 800, rect.height >= 600 { continue }
            return window[kCGWindowOwnerPID as String] as? Int32 == ownPid
        }
        return false
    }

    /// An agent never operates this app: it could otherwise answer its own approval prompt.
    private static func refuseOwn(_ points: [CGPoint]) throws {
        if points.contains(where: isOwnWindow(at:)) {
            throw ComputerError("Refused: that would operate SwiftOpenWork itself.")
        }
    }

    @MainActor
    private static func refuseOwnKeyboard() throws {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPid {
            throw ComputerError("Refused: SwiftOpenWork is in front, so the keys would go to it. Click into another app first.")
        }
    }

    // MARK: - Input

    private static func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left, clicks: Int64 = 1) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.setIntegerValueField(.mouseEventClickState, value: clicks)
        event?.post(tap: .cghidEventTap)
    }

    private static func pause(_ milliseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }

    static func click(_ point: CGPoint, right: Bool, double: Bool) async throws {
        try requireAccessibility()
        try await yieldToOtherApp()
        try refuseOwn([point])
        try Task.checkCancellation()
        let button: CGMouseButton = right ? .right : .left
        mouse(.mouseMoved, point)
        for click in 1...(double ? 2 : 1) {
            mouse(right ? .rightMouseDown : .leftMouseDown, point, button, clicks: Int64(click))
            mouse(right ? .rightMouseUp : .leftMouseUp, point, button, clicks: Int64(click))
        }
    }

    static func drag(from start: CGPoint, to end: CGPoint) async throws {
        try requireAccessibility()
        try await yieldToOtherApp()
        try refuseOwn([start, end])
        try Task.checkCancellation()
        mouse(.mouseMoved, start)
        mouse(.leftMouseDown, start)
        // The button is released even when Stop interrupts the drag.
        var last = start
        defer { mouse(.leftMouseUp, last) }
        try await pause(150)
        for step in 1...20 {
            let part = CGFloat(step) / 20
            last = CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part)
            mouse(.leftMouseDragged, last)
            try await pause(15)
        }
        try await pause(150)
    }

    static func scroll(at point: CGPoint, amount: Double) async throws {
        try requireAccessibility()
        try await yieldToOtherApp()
        try refuseOwn([point])
        try Task.checkCancellation()
        mouse(.mouseMoved, point)
        let delta = Int32(max(-5_000, min(5_000, amount.isFinite ? amount : 0)))
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -delta, wheel2: 0, wheel3: 0)
        event?.location = point
        event?.post(tap: .cghidEventTap)
    }

    private static func postKey(_ code: UInt16, flags: CGEventFlags = [], text: String? = nil) {
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown)
            event?.flags = flags
            if let text {
                let units = Array(text.utf16)
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event?.post(tap: .cghidEventTap)
        }
    }

    static func type(_ text: String) async throws {
        try requireAccessibility()
        try await yieldToOtherApp()
        for piece in ComputerTyping.pieces(text) {
            try Task.checkCancellation()
            // Checked for every piece: focus can move to this app while a long text is going in.
            try await refuseOwnKeyboard()
            switch piece {
            case .text(let run): postKey(0, text: run)
            case .key(let code): postKey(code)
            }
            try await pause(12)
        }
    }

    static func press(_ chord: ComputerKeys.Chord) async throws {
        if let reason = ComputerKeys.refusal(chord) { throw ComputerError(reason) }
        try requireAccessibility()
        try await yieldToOtherApp()
        try await refuseOwnKeyboard()
        try Task.checkCancellation()
        postKey(ComputerKeys.codes[chord.key] ?? 0, flags: chord.flags)
    }
}
