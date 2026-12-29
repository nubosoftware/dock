// Dragging files between the two Macs. Files dropped on the remote window are fetched by the host, which then drops them with
// its own pointer, so that every program there takes them as usual. Files dragged out of the remote window go on as a drag
// on the viewer's Mac.
import AppKit
import UniformTypeIdentifiers

/// Drags and drops with this Mac's pointer. One thing at a time.
final class HostDrag {
    private let hand = DispatchQueue(label: "com.nubosoftware.dock.drag", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)

    /// Hardly visible, but it gets the pointer's events.
    private static func panel(_ v: NSView, at p: CGPoint) -> NSWindow {
        let y = (NSScreen.screens.first?.frame.height ?? 0) - p.y
        let w = NSPanel(contentRect: NSRect(x: p.x - 12, y: y - 12, width: 24, height: 24), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isOpaque = false; w.hasShadow = false; w.backgroundColor = NSColor(white: 0.5, alpha: 0.02)
        w.level = .popUpMenu
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        w.contentView = v
        w.orderFrontRegardless()
        return w
    }

    private func post(_ t: CGEventType, _ p: CGPoint) {
        let e = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: .left)
        e?.setIntegerValueField(.mouseEventClickState, value: 1)
        e?.post(tap: .cghidEventTap)
    }

    /// Drops files that are on this Mac already. Programs read them as soon as a drag comes over them, so they cannot come later.
    func drop(_ files: [URL], at p: CGPoint, done: @escaping (Bool) -> Void) {
        hand.async { [self] in
            var v: DropSource!, w: NSWindow!
            DispatchQueue.main.sync { v = DropSource(files); w = Self.panel(v, at: p) }
            usleep(150_000)
            post(.mouseMoved, p); usleep(50_000)
            post(.leftMouseDown, p); usleep(50_000)
            post(.leftMouseDragged, CGPoint(x: p.x + 4, y: p.y + 4)); usleep(100_000)
            let began = DispatchQueue.main.sync { v.began }
            // Without a drag this ends on the panel, and not as a click on what is under it.
            if began {
                DispatchQueue.main.sync { w.orderOut(nil) }
                usleep(50_000)
                // The program under the pointer needs a moment to see the drag.
                for i in 0..<8 { post(.leftMouseDragged, CGPoint(x: p.x + CGFloat(i % 2), y: p.y)); usleep(40_000) }
            }
            post(.leftMouseUp, p)
            let end = Date().addingTimeInterval(5)
            while began && Date() < end && DispatchQueue.main.sync(execute: { v.ended == nil }) { usleep(20_000) }
            let ok = DispatchQueue.main.sync { w.orderOut(nil); return v.ended.map { $0 != [] } ?? false }
            done(ok)
        }
    }

    /// Ends the drag under the pointer without a drop: lets go over a panel that takes nothing.
    func refuse(at p: CGPoint, letGo: @escaping () -> Void, done: @escaping () -> Void) {
        hand.async { [self] in
            var w: NSWindow!
            DispatchQueue.main.sync { w = Self.panel(NSView(), at: p) }
            usleep(150_000)
            post(.leftMouseDragged, CGPoint(x: p.x + 1, y: p.y)); usleep(100_000)
            letGo()
            usleep(300_000)
            DispatchQueue.main.sync { w.orderOut(nil) }
            done()
        }
    }
}

private final class DropSource: NSView, NSDraggingSource {
    private let files: [URL]
    private(set) var began = false, ended: NSDragOperation?
    init(_ f: [URL]) { files = f; super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 24)) }
    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) {}
    override func mouseDragged(with e: NSEvent) {
        if began { return }
        began = true
        beginDraggingSession(with: files.map { u in
            let i = NSDraggingItem(pasteboardWriter: u as NSURL)
            i.setDraggingFrame(bounds, contents: NSWorkspace.shared.icon(forFile: u.path))
            return i
        }, event: e, source: self)
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) { ended = operation }
}

/// Files from the other Mac, dragged on this one. They are fetched when they are dropped, or at once if they are small.
final class DragOut: NSObject, NSDraggingSource, NSFilePromiseProviderDelegate {
    let fetch: FileFetch
    /// AppKit keeps neither the source nor the promises' delegate.
    private static var kept: [DragOut] = []
    private let work: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 1; q.qualityOfService = .userInitiated; return q }()
    init(_ f: FileFetch) { fetch = f }

    func begin(from v: NSView, _ e: NSEvent) {
        Self.kept.removeAll { $0.fetch.over }
        Self.kept.append(self)
        let at = v.convert(e.locationInWindow, from: nil)
        let items = fetch.list.items.filter { !$0.path.contains("/") }.enumerated().map { n, item in
            let type = item.kind == 2 ? UTType.folder : UTType(filenameExtension: (item.path as NSString).pathExtension) ?? .data
            let p = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            p.userInfo = item.path
            let i = NSDraggingItem(pasteboardWriter: p), k = CGFloat(min(n, 5) * 4)
            i.setDraggingFrame(NSRect(x: at.x - 16 + k, y: at.y - 16 - k, width: 32, height: 32), contents: NSWorkspace.shared.icon(for: type))
            return i
        }
        v.beginDraggingSession(with: items, event: e, source: self)
        if fetch.list.total <= FileFetch.early { fetch.start() }
    }

    /// Not back into the remote window.
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { c == .outsideApplication ? .copy : [] }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) { if operation == [] { fetch.fail("") } }

    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType t: String) -> String { p.userInfo as? String ?? "" }
    func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { work }
    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo u: URL, completionHandler done: @escaping (Error?) -> Void) {
        guard let name = p.userInfo as? String, fetch.finish() else {
            if case .failed(let why) = fetch.state { return done(Failure(why.isEmpty ? "The files were not copied." : why)) }
            return done(Failure("The files were not copied."))
        }
        do { try FileManager.default.moveItem(at: fetch.place.appendingPathComponent(name), to: u); done(nil) } catch { done(error) }
    }
}
