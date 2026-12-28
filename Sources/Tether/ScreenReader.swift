import AppKit
import ScreenCaptureKit
import Vision

/// Captures the frontmost window and reads its text with Apple Vision, on this Mac. A picture is only made for Claude,
/// when you've connected it and what you asked needs one.
enum ScreenReader {
    /// Why the last read failed, or nil if it worked. Shown in the menu, so Tether never goes blind silently.
    @MainActor static var problem: String?

    static func sample(_ text: String) -> CGImage? {
        guard let c = CGContext(data: nil, width: 400, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 400, height: 100))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 36)]))
        c.textPosition = CGPoint(x: 20, y: 35); CTLineDraw(line, c)
        return c.makeImage()
    }

    /// `chatOnly` is for AI apps: their list of other sessions is left out, and the newest text wins.
    /// `pageOnly` leaves out a browser's own top bar: the names of your other tabs aren't what you're looking at.
    static func readWindow(of pid: pid_t, maxChars: Int = 1500, pageOnly: Bool = false, chatOnly: Bool = false) async -> String? {
        // Password apps are never read, whoever asks.
        if ControlRules.isVault(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) { await MainActor.run { problem = nil }; return nil }
        var (text, failure) = await read(pid: pid, pageOnly: pageOnly, chatOnly: chatOnly)
        if failure == noWindow {
            // Apps have no window for a moment while they open or switch.
            try? await Task.sleep(for: .milliseconds(700))
            (text, failure) = await read(pid: pid, pageOnly: pageOnly, chatOnly: chatOnly)
            // Still none: there's nothing to read, which isn't the same as not being able to see.
            if failure == noWindow { await MainActor.run { problem = nil }; return nil }
        }
        if let failure { Log.error("Screen read failed: \(failure)") }
        let why = failure
        await MainActor.run { problem = why }
        return text.map { chatOnly ? String($0.suffix(maxChars)) : String($0.prefix(maxChars)) }   // the newest of a chat is at the bottom
    }

    private static let noWindow = "no window"

    /// How much of the top is tabs, address and buttons, in points.
    static let browserBar: CGFloat = 88

    /// How wide the list of sessions is in an AI app, in points.
    static let sessionList: CGFloat = 290

    private static func read(pid: pid_t, pageOnly: Bool, chatOnly: Bool) async -> (text: String?, failure: String?) {
        guard CGPreflightScreenCaptureAccess() else { return (nil, "no Screen Recording permission") }
        do {
            guard let (image, frame) = try await capture(pid: pid) else { return (nil, noWindow) }
            let skip = pageOnly && Browser.isBrowser(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) ? browserBar / max(frame.height, 1) : 0
            let left = chatOnly && frame.width > 700 ? sessionList / frame.width : 0
            let result = await Task.detached(priority: .userInitiated) { Result { try recognize(image, skippingTop: skip, skippingLeft: left) } }.value
            let text = try result.get().trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? (nil, "no text found in a \(image.width)×\(image.height) window") : (text, nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    /// A picture of the front window, small enough to send, and where it is on the screen.
    static func picture(of pid: pid_t, longest: CGFloat = 1400) async -> (jpeg: Data, frame: CGRect, scale: CGFloat)? {
        guard CGPreflightScreenCaptureAccess(), let (image, frame) = try? await capture(pid: pid), frame.width > 0 else { return nil }
        let scale = min(longest / max(frame.width, frame.height), CGFloat(image.width) / frame.width)
        let w = Int(frame.width * scale), h = Int(frame.height * scale)
        guard w > 0, h > 0, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let small = c.makeImage(), let jpeg = NSBitmapImageRep(cgImage: small).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else { return nil }
        return (jpeg, frame, scale)
    }

    private static func capture(pid: pid_t) async throws -> (CGImage, CGRect)? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0
                && $0.frame.width > 200 && $0.frame.height > 150
        }
        // ScreenCaptureKit's order isn't front to back: with several windows it could read one behind.
        let order = frontToBack(pid: pid)
        let front = order.lazy.compactMap { id in candidates.first { $0.windowID == id } }.first
        guard let window = front ?? candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        return (try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config), window.frame)
    }

    private static func frontToBack(pid: pid_t) -> [CGWindowID] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
            .compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
    }

    /// Always Apple's quick reader. The accurate one needs minutes of preparation that macOS throws away when the disk
    /// is nearly full; it then freezes and fails on every read, which left Tether blind for hours.
    static func recognize(_ image: CGImage, skippingTop skip: CGFloat = 0, skippingLeft left: CGFloat = 0) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let observations = (request.results ?? []).filter { $0.boundingBox.midY < 1 - skip && $0.boundingBox.midX > left }
        // Vision's origin is bottom-left: read top to bottom, then left to right.
        return observations
            .sorted { a, b in
                abs(a.boundingBox.midY - b.boundingBox.midY) > 0.01
                    ? a.boundingBox.midY > b.boundingBox.midY
                    : a.boundingBox.minX < b.boundingBox.minX
            }
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }
}
