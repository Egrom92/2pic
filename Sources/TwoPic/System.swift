import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Global hotkeys (Carbon): no event tap, no keystroke monitoring, zero idle CPU.

final class HotKeys {
    static let shared = HotKeys()
    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var nextID: UInt32 = 1
    private var installed = false

    @discardableResult
    func register(keyCode: Int, modifiers: Int, _ handler: @escaping () -> Void) -> UInt32? {
        install()
        let id = nextID; nextID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers),
                                         EventHotKeyID(signature: 0x32504943 /* 2PIC */, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            Log.error("hotkey", "registering key \(keyCode) failed (\(status)): probably taken by another app")
            return nil
        }
        refs[id] = ref
        handlers[id] = handler
        return id
    }

    func unregister(_ id: UInt32?) {
        guard let id, let ref = refs.removeValue(forKey: id) else { return }
        UnregisterEventHotKey(ref)
        handlers[id] = nil
    }

    private func install() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { HotKeys.shared.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

// MARK: - Screens

enum Screens {
    static func displayID(_ s: NSScreen) -> CGDirectDisplayID {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    static func underMouse() -> NSScreen {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Converts a rect in screen-local top-left points to Cocoa global coordinates.
    static func cocoaRect(_ r: CGRect, on s: NSScreen) -> CGRect {
        CGRect(x: s.frame.minX + r.minX, y: s.frame.maxY - r.maxY, width: r.width, height: r.height)
    }

    /// Converts a screen-local top-left point to Quartz global (top-left of the main display).
    static func quartzPoint(_ p: CGPoint, on s: NSScreen) -> CGPoint {
        let b = CGDisplayBounds(displayID(s))
        return CGPoint(x: b.minX + p.x, y: b.minY + p.y)
    }
}

// MARK: - Capture (ScreenCaptureKit)

enum CaptureError: Error { case noDisplay }

enum Capture {
    static func content() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    static func display(for screen: NSScreen, in content: SCShareableContent) throws -> SCDisplay {
        let id = Screens.displayID(screen)
        guard let d = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else {
            throw CaptureError.noDisplay
        }
        return d
    }

    static func config(rect: CGRect, scale: CGFloat, cursor: Bool = false) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.sourceRect = rect
        c.width = Int((rect.width * scale).rounded())
        c.height = Int((rect.height * scale).rounded())
        c.showsCursor = cursor
        c.captureResolution = .best
        return c
    }

    /// Full-resolution image of the whole screen (Retina pixels).
    static func screen(_ s: NSScreen, cursor: Bool = false) async throws -> CGImage {
        let content = try await content()
        let filter = SCContentFilter(display: try display(for: s, in: content), excludingWindows: [])
        let cfg = config(rect: CGRect(origin: .zero, size: s.frame.size), scale: s.backingScaleFactor, cursor: cursor)
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    /// One window on its own, as if nothing covered it (macOS keeps every window's whole picture):
    /// `size` in pixels. Nil if the window is gone.
    static func window(_ id: CGWindowID, size: CGSize) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let w = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let c = SCStreamConfiguration()
        c.width = Int(size.width.rounded())
        c.height = Int(size.height.rounded())
        c.showsCursor = false
        c.captureResolution = .best
        c.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w),
                                                          configuration: c)
    }
}

/// Repeatedly grabs one region of the screen, leaving out 2pic's own windows.
final class RegionGrabber {
    private let filter: SCContentFilter
    private let cfg: SCStreamConfiguration

    init(screen: NSScreen, rect: CGRect) async throws {
        let content = try await Capture.content()
        let me = ProcessInfo.processInfo.processIdentifier
        let mine = content.windows.filter { $0.owningApplication?.processID == me }
        filter = SCContentFilter(display: try Capture.display(for: screen, in: content), excludingWindows: mine)
        cfg = Capture.config(rect: rect, scale: screen.backingScaleFactor)
    }

    func grab() async throws -> CGImage {
        try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }
}

// MARK: - Window rectangles for "click a window" selection

enum WindowList {
    /// A normal app window on a screen: its frame in image pixels (top-left origin) and what is needed to look
    /// for a browser page in it.
    struct Entry {
        let px: CGRect
        let full: CGRect        // the whole window in image pixels, not cut at the screen edge
        let id: CGWindowID
        let pid: pid_t
        let global: CGRect      // Quartz global points, top-left origin (as the Accessibility API uses)

        var target: WindowTarget { WindowTarget(frame: px, windowID: id, full: full) }
    }

    /// Frames of normal app windows on `screen`, front to back, in image pixels (top-left origin).
    static func rects(on screen: NSScreen, pxPerPt: CGFloat) -> [CGRect] { entries(on: screen, pxPerPt: pxPerPt).map(\.px) }

    static func entries(on screen: NSScreen, pxPerPt: CGFloat) -> [Entry] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let disp = CGDisplayBounds(Screens.displayID(screen))
        let me = ProcessInfo.processInfo.processIdentifier
        var out: [Entry] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd) else { continue }
            if let a = w[kCGWindowAlpha as String] as? Double, a < 0.05 { continue }
            if r.width < 40 || r.height < 40 { continue }
            guard let px = toImage(r, disp: disp, pxPerPt: pxPerPt), px.width >= 20 * pxPerPt, px.height >= 20 * pxPerPt
            else { continue }
            let full = CGRect(x: (r.minX - disp.minX) * pxPerPt, y: (r.minY - disp.minY) * pxPerPt,
                              width: r.width * pxPerPt, height: r.height * pxPerPt).integral
            out.append(Entry(px: px, full: full, id: id, pid: pid, global: r))
        }
        return out
    }

    /// Windows as click targets, with the page area of browser windows (Accessibility calls: run off the main thread).
    static func targets(_ entries: [Entry], on screen: NSScreen, pxPerPt: CGFloat) -> [WindowTarget] {
        let disp = CGDisplayBounds(Screens.displayID(screen))
        var browser: [pid_t: Bool] = [:]
        return entries.map { e in
            var t = e.target
            let isBrowser = browser[e.pid] ?? BrowserPage.isBrowser(pid: e.pid)
            browser[e.pid] = isBrowser
            if isBrowser, let g = BrowserPage.pageRect(pid: e.pid, window: e.global),
               let px = toImage(g, disp: disp, pxPerPt: pxPerPt)?.intersection(e.px), !px.isNull {
                t.page = px
            }
            return t
        }
    }

    static func toImage(_ r: CGRect, disp: CGRect, pxPerPt: CGFloat) -> CGRect? {
        let l = r.offsetBy(dx: -disp.minX, dy: -disp.minY).intersection(CGRect(origin: .zero, size: disp.size))
        if l.isNull || l.width < 1 || l.height < 1 { return nil }
        return CGRect(x: l.minX * pxPerPt, y: l.minY * pxPerPt, width: l.width * pxPerPt, height: l.height * pxPerPt).integral
    }
}

extension WindowList {
    /// The app owning the topmost normal window at a global (Quartz) point: its bundle id, for the log.
    static func app(at p: CGPoint) -> String? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0, let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd),
                  r.contains(p) else { continue }
            return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? (w[kCGWindowOwnerName as String] as? String)
        }
        return nil
    }
}

// MARK: - Output: clipboard and file

enum Output {
    static func encode(_ img: CGImage, type: UTType, dpi: CGFloat, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// With Settings.compact: the picture brought down to 1 pixel per point (Retina 2× → 1×), the cheapest size
    /// at which text still reads as on a regular display. Otherwise (or on a 1× screen, or `full`) unchanged.
    /// `full`: scrolling captures, which are long text where every pixel counts, always keep full resolution.
    static func compacted(_ img: CGImage, pxPerPt: CGFloat, full: Bool = false) -> (image: CGImage, pxPerPt: CGFloat) {
        guard Settings.compact, !full, pxPerPt > 1.01 else { return (img, pxPerPt) }
        let w = max(1, Int((CGFloat(img.width) / pxPerPt).rounded())), h = max(1, Int((CGFloat(img.height) / pxPerPt).rounded()))
        let cs = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (img, pxPerPt) }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return (img, pxPerPt) }
        return (out, 1)
    }

    private static var tiffProvider: TIFFProvider?

    /// PNG goes on the clipboard right away; TIFF (for old apps) is produced only if someone asks.
    static func copy(_ img: CGImage, pxPerPt: CGFloat, full: Bool = false) {
        let (img, pxPerPt) = compacted(img, pxPerPt: pxPerPt, full: full)
        guard let png = encode(img, type: .png, dpi: 72 * pxPerPt) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        let provider = TIFFProvider(image: img, dpi: 72 * pxPerPt)
        item.setDataProvider(provider, forTypes: [.tiff])
        tiffProvider = provider
        pb.writeObjects([item])
    }

    /// A fresh "2pic <date>.<ext>" path in the save folder (Settings; the Desktop by default).
    static func newFileURL(ext: String) -> URL {
        let dir = Settings.saveFolder
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'в' HH.mm.ss"
        let base = "2pic \(f.string(from: Date()))"
        var url = dir.appendingPathComponent("\(base).\(ext)")
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) (\(i)).\(ext)"); i += 1
        }
        return url
    }

    enum SaveError: LocalizedError {
        case encode
        var errorDescription: String? { "Не удалось закодировать снимок." }
    }

    /// Writes the picture (PNG or JPEG, see Settings) to the save folder and returns where it went.
    @discardableResult
    static func save(_ img: CGImage, pxPerPt: CGFloat, full: Bool = false) throws -> URL {
        try save([img], pxPerPt: pxPerPt, full: full)[0]
    }

    /// Several pieces of one picture: "2pic <date> (1 из 3).png" and so on, in order.
    static func save(_ pieces: [CGImage], pxPerPt: CGFloat, full: Bool = false) throws -> [URL] {
        let fmt = Settings.imageFormat
        let quality = Settings.compact && !full ? 0.7 : 0.9
        let first = newFileURL(ext: fmt.ext)
        let base = first.deletingPathExtension().lastPathComponent
        var urls: [URL] = []
        for (i, piece) in pieces.enumerated() {
            let (img, ppp) = compacted(piece, pxPerPt: pxPerPt, full: full)
            guard let data = encode(img, type: fmt.type, dpi: 72 * ppp, quality: fmt == .jpeg ? quality : nil) else {
                throw SaveError.encode
            }
            let url = pieces.count == 1 ? first
                : first.deletingLastPathComponent().appendingPathComponent("\(base) (\(i + 1) из \(pieces.count)).\(fmt.ext)")
            try data.write(to: url)
            urls.append(url)
        }
        return urls
    }

    /// Several pictures on the clipboard at once, as PNG files (the way Finder copies files): ⌘V in a messenger
    /// or a chat attaches all of them, in order. The files live in 2pic's cache; older sets are removed.
    static func copy(pieces: [CGImage], pxPerPt: CGFloat, full: Bool = false) throws {
        let fm = FileManager.default
        let root = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("local.2pic/Clipboard")
        if let old = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for d in old where ((try? d.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < Date().addingTimeInterval(-86_400) {
                try? fm.removeItem(at: d)
            }
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'в' HH.mm.ss"
        let stamp = f.string(from: Date())
        let dir = root.appendingPathComponent("\(stamp) \(UUID().uuidString.prefix(6))")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [NSURL] = []
        for (i, piece) in pieces.enumerated() {
            let (img, ppp) = compacted(piece, pxPerPt: pxPerPt, full: full)
            guard let png = encode(img, type: .png, dpi: 72 * ppp) else { throw SaveError.encode }
            let url = dir.appendingPathComponent("2pic \(stamp) (\(i + 1) из \(pieces.count)).png")
            try png.write(to: url)
            urls.append(url as NSURL)
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls)
    }

    /// Puts plain text on the clipboard.
    static func copyText(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }

    /// Puts a file on the clipboard (⌘V in a messenger attaches it).
    static func copyFile(_ url: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
    }

    final class TIFFProvider: NSObject, NSPasteboardItemDataProvider {
        let image: CGImage, dpi: CGFloat
        init(image: CGImage, dpi: CGFloat) { self.image = image; self.dpi = dpi }
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            if let d = Output.encode(image, type: .tiff, dpi: dpi) { item.setData(d, forType: type) }
        }
        func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
            if Output.tiffProvider === self { Output.tiffProvider = nil }
        }
    }
}

// MARK: - Synthetic scrolling and input (needs Accessibility)

enum Input {
    /// Positive = scroll the content down (towards the end of the page), negative = back up.
    static func scroll(points: CGFloat, at p: CGPoint) {
        let sign: Int32 = points < 0 ? 1 : -1
        var remaining = Int32(abs(points).rounded())
        while remaining > 0 {
            let d = min(remaining, 40)
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: sign * d, wheel2: 0, wheel3: 0) {
                ev.location = p
                ev.post(tap: .cghidEventTap)
            }
            remaining -= d
        }
    }
}
