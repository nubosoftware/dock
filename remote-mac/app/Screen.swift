// A virtual screen in the size of the viewer's window, also for a Mac without a monitor.
import AppKit

protocol ExtraScreen: AnyObject {
    /// macOS took it away.
    var onEnd: () -> Void { get set }
    /// Makes it the main screen, or changes its size. Sizes are in points. Undoes everything and gives false if that fails.
    func show(width: Int, height: Int, retina: Bool, _ done: @escaping (Bool) -> Void)
    func hide(_ done: @escaping () -> Void)
}

/// Every other screen mirrors it, so that no window is left on a screen that the viewer does not see. macOS removes the screen and
/// the mirroring when the app ends, however it ends. Everything here runs on the main thread.
final class VirtualScreen: ExtraScreen {
    static var available: Bool { rd_virtual_can() }
    /// The one that is there now. It has no color table to make black, and nobody can look at it.
    private(set) static var current: CGDirectDisplayID?
    var onEnd: () -> Void = {}
    private var display: Any?

    func show(width: Int, height: Int, retina: Bool, _ done: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { [self] in
            if display == nil {
                display = rd_virtual_make("Nubo Dock", 7680, 4800) { [weak self] in DispatchQueue.main.async { if let self, self.display != nil { self.drop(); self.onEnd() } } }
            }
            guard let d = display, rd_virtual_size(d, UInt32(width), UInt32(height), retina) else { drop(); return done(false) }
            let id = rd_virtual_id(d), k = retina ? 2 : 1
            Self.current = id
            // macOS adds the screen and its modes a moment later, and starts with one that has a pixel for each point.
            let mode = { Self.mode(id, width: width, height: height, pixels: width * k) }
            wait(until: { CGDisplayIsOnline(id) != 0 && mode() != nil }) { [self] _ in
                guard let m = mode(), arrange(id, m) else { drop(); return done(false) }
                wait(until: {
                    let b = CGDisplayBounds(id)
                    return CGMainDisplayID() == id && Int(b.width) == width && Int(b.height) == height && CGDisplayCopyDisplayMode(id)?.pixelWidth == width * k
                }) { [self] ok in if !ok { drop() }; done(ok) }
            }
        }
    }

    func hide(_ done: @escaping () -> Void) {
        DispatchQueue.main.async { [self] in
            guard let id = display.map({ rd_virtual_id($0) }) else { return done() }
            drop()
            wait(until: { CGDisplayIsOnline(id) == 0 && CGMainDisplayID() != id }) { _ in done() }
        }
    }

    private func drop() { autoreleasepool { display = nil }; Self.current = nil }

    private func wait(until f: @escaping () -> Bool, tries: Int = 60, _ done: @escaping (Bool) -> Void) {
        if f() { return done(true) }
        if tries == 0 { return done(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in wait(until: f, tries: tries - 1, done) }
    }

    private static func mode(_ id: CGDirectDisplayID, width: Int, height: Int, pixels: Int) -> CGDisplayMode? {
        // The list leaves out the modes with two pixels per point otherwise.
        let all = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? []
        return all.first { $0.width == width && $0.height == height && $0.pixelWidth == pixels }
    }

    /// Uses this mode, and lets the other screens mirror this one.
    private func arrange(_ id: CGDirectDisplayID, _ m: CGDisplayMode) -> Bool {
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(c, id, m, nil)
        for o in Cover.screens() where o != id && CGDisplayMirrorsDisplay(o) != id { CGConfigureDisplayMirrorOfDisplay(c, o, id) }
        return CGCompleteDisplayConfiguration(c, .forAppOnly) == .success
    }
}

/// A button in the title bar of the remote window. `on` shows what the other Mac says, not what was clicked.
final class TitleButton: NSTitlebarAccessoryViewController {
    struct Look { var title: String, symbol: String, color: NSColor? = nil }
    private let button = NSButton(title: "", target: nil, action: nil)
    private let off: Look, lit: Look, click: () -> Void
    var on = false { didSet { if on != oldValue { show(on) } } }

    init(_ off: Look, on lit: Look? = nil, tip: String, _ click: @escaping () -> Void) {
        self.off = off; self.lit = lit ?? off; self.click = click
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right
        button.setButtonType(.momentaryPushIn)
        button.bezelStyle = .accessoryBarAction
        button.imagePosition = .imageLeading
        button.refusesFirstResponder = true
        button.toolTip = tip
        button.target = self; button.action = #selector(clicked)
        // Wide enough for both titles.
        let widths = [true, false].map { state -> Double in show(state); button.sizeToFit(); return button.frame.width }
        button.setFrameSize(NSSize(width: widths.max()!, height: button.frame.height))
        let v = NSView(frame: NSRect(x: 0, y: 0, width: button.frame.width + 8, height: 28))
        button.setFrameOrigin(NSPoint(x: 4, y: (28 - button.frame.height) / 2))
        button.autoresizingMask = [.minYMargin, .maxYMargin]
        v.addSubview(button)
        view = v
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    private func show(_ on: Bool) {
        let l = on ? lit : off
        button.attributedTitle = NSAttributedString(string: l.title, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: l.color == nil ? .regular : .semibold), .foregroundColor: l.color ?? .labelColor])
        button.image = NSImage(systemSymbolName: l.symbol, accessibilityDescription: nil)
        button.contentTintColor = l.color
    }
    @objc private func clicked() { click() }

    static func cover(_ click: @escaping () -> Void) -> TitleButton {
        TitleButton(Look(title: "Black Screen", symbol: "eye.slash"), on: Look(title: "Screen Is Black", symbol: "eye.slash.fill", color: .systemRed),
                    tip: "Makes the other Mac's screens black and blocks its keyboard and mouse. That Mac is locked when you leave.", click)
    }
    static func unlock(_ click: @escaping () -> Void) -> TitleButton {
        TitleButton(Look(title: "Unlock", symbol: "lock.open"), tip: "Types your password on the other Mac's lock screen.", click)
    }
    static func fit(_ click: @escaping () -> Void) -> TitleButton {
        TitleButton(Look(title: "Fit to Window", symbol: "rectangle.dashed"), on: Look(title: "Fits the Window", symbol: "rectangle.inset.filled", color: .controlAccentColor),
                    tip: "Gives the other Mac a virtual screen in the size of this window, until you leave. Its own screens show the same.", click)
    }
}
