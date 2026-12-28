// Command-line measurement over 127.0.0.1. The code comes from RD_CODE, so that it is not in the process list.
//   measure-host PORT WIDTH HEIGHT SECONDS [screen]   test picture, or the real screen
//   measure-view PORT SECONDS                          no window; sends harmless pointer moves
import AppKit
import CryptoKit
import Foundation
import Network

func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
}
func ms(_ v: [UInt32], _ q: Double) -> String {
    v.isEmpty ? "-" : String(format: "%.1f", Double(v.sorted()[min(v.count - 1, Int(Double(v.count) * q))]) / 1000)
}

/// Keys for measuring, made from the code so that both processes know both. Never used by the app.
private func measuringIdentity(_ code: String, _ role: String) -> Identity {
    let d = Data(HMAC<SHA256>.authenticationCode(for: Data(role.utf8), using: SymmetricKey(data: Data(code.utf8))))
    let k = try! P256.Signing.PrivateKey(rawRepresentation: d)
    return try! Identity(key: SecKeyCreateWithData(k.x963Representation as CFData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil)!)
}

func measure(_ a: [String]) -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    // The built-in cursors are empty until the application object exists.
    _ = NSApplication.shared
    guard let raw = ProcessInfo.processInfo.environment["RD_CODE"], let code = PairingCode.normalize(raw), a.count >= 3, let port = UInt16(a[1]) else { print("bad arguments"); return 2 }
    if a[0] == "measure-host", a.count >= 5, let w = Int(a[2]), let h = Int(a[3]), let secs = Double(a[4]) {
        let viewerKey = measuringIdentity(code, "viewer").publicKey
        var o = Host.Options(identity: measuringIdentity(code, "host"), trusted: { $0 == viewerKey ? "The measuring viewer" : nil }, port: port)
        o.lowLatency = ProcessInfo.processInfo.environment["RD_STANDARD"] == nil
        o.loopbackOnly = true; o.advertise = false; o.dryRunInput = true
        if a.last != "screen" { o.makeSource = { q, _ in TestSource(queue: q, width: w, height: h) }; o.makePointer = { TestPointer() } }
        print("host: screen permission=\(CGPreflightScreenCaptureAccess()) control permission=\(AXIsProcessTrusted())")
        if a.last == "screen" && !CGPreflightScreenCaptureAccess() { print("host: screen recording is not allowed"); return 3 }
        let host = Host(o)
        host.onStatus = { print("host: \($0)") }
        do { try host.start() } catch { print("host: \(error)"); return 1 }
        // Leave out the start.
        Thread.sleep(forTimeInterval: 2)
        let s0 = host.snapshot(), c0 = cpuSeconds()
        Thread.sleep(forTimeInterval: secs)
        let s = host.snapshot(), c = cpuSeconds() - c0, l = Array(s.latencies.dropFirst(s0.latencies.count))
        print(String(format: "host: fps=%.1f skipped=%d cpu=%.1f%% of one core, %.1f Mbit/s, encoder=%@, inputs=%d", Double(s.frames - s0.frames) / secs, s.skipped - s0.skipped, c / secs * 100, Double(s.bytes - s0.bytes) * 8 / secs / 1e6, s.encoder.components(separatedBy: ".").suffix(2).joined(separator: "."), s.inputs))
        print("host: capture to acknowledged ms p50=\(ms(l, 0.5)) p95=\(ms(l, 0.95)) p99=\(ms(l, 0.99))")
        host.stop()
        return 0
    }
    guard a[0] == "measure-view", let secs = Double(a[2]) else { print("bad arguments"); return 2 }
    let v = Viewer()
    var why: String?
    v.onConnected = { print("view: connected") }
    var pointerUs: [UInt32] = [], shapes = 0
    v.onPointer = { pointerUs.append(UInt32(clamping: nowUs() - $1)) }
    v.onShape = { _, _ in shapes += 1 }
    v.onClosed = { why = $0; print("view: closed: \($0)") }
    v.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), identity: measuringIdentity(code, "viewer"), hostKey: measuringIdentity(code, "host").publicKey)
    let c0 = cpuSeconds(), end = Date().addingTimeInterval(secs)
    var n: UInt32 = 0
    while Date() < end && why == nil {
        n += 1
        // Still every other second, because the host does not send the pointer while the viewer moves it.
        if n / 60 % 2 == 0 { v.send(rd_Input(kind: UInt32(IN_MOVE), x: n % 65536, y: n % 65536, code: 0, mods: 0, clicks: 0, dx: 0, dy: 0)) }
        Thread.sleep(forTimeInterval: 1.0 / 60)
    }
    let l = v.takeLatencies()
    print(String(format: "view: decoded=%d cpu=%.1f%% of one core", l.count, (cpuSeconds() - c0) / secs * 100))
    print("view: capture to decoded ms p50=\(ms(l, 0.5)) p95=\(ms(l, 0.95)) p99=\(ms(l, 0.99))")
    let p = v.queue.sync { pointerUs }
    print("view: pointer places=\(p.count) shapes=\(shapes), sent to received ms p50=\(ms(p, 0.5)) p95=\(ms(p, 0.95))")
    return l.isEmpty ? 1 : 0
}
