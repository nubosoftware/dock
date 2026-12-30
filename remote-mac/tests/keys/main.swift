// Which keys go to the other Mac and which stay here. The events are made up: nothing is caught or pressed on this Mac.
import AppKit
setvbuf(stdout, nil, _IOLBF, 0)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
let command = CGEventFlags.maskCommand, chord: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
let tab = 48, escape = 53, commandKey = 55
func event(_ code: Int, _ down: Bool = true, _ flags: CGEventFlags = [], again: Bool = false) -> CGEvent {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
    e.flags = flags
    if again { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
    return e
}

var sent: [String] = [], live = true, states: [Bool] = []
let g = KeyGrab(ready: { live }, send: { kind, code, mods in sent.append("\(kind) \(code) \(mods)") }, changed: { states.append($0) })
/// What was sent for this event, and whether macOS still gets it.
func take(_ e: CGEvent) -> ([String], Bool) { sent = []; let kept = g.take(e.type, e); return (sent, !kept) }
func line(_ kind: Int, _ code: Int, _ flags: CGEventFlags) -> String { "\(kind) \(code) \(UInt32(flags.rawValue) & 0x00ff_0000)" }

let mod = event(commandKey, true, command)
ok(mod.type == .flagsChanged, "Command alone is a change of flags")
var r = take(mod); ok(r.0 == [line(Int(IN_KEY_DOWN), commandKey, command)] && r.1, "Command goes to the other Mac, and this one still knows about it")
ok(KeyGrab.sent(mod), "and is marked, so that the window does not send it again")
r = take(event(tab, true, command)); ok(r.0 == [line(Int(IN_KEY_DOWN), tab, command)] && !r.1, "Command-Tab goes only to the other Mac")
r = take(event(tab, true, command, again: true)); ok(r.0 == [line(Int(IN_KEY_DOWN), tab, command)] && !r.1, "also when held")
r = take(event(tab, false, command)); ok(r.0 == [line(Int(IN_KEY_UP), tab, command)] && !r.1, "and its key-up")
r = take(event(commandKey, false)); ok(r.0 == [line(Int(IN_KEY_UP), commandKey, [])] && r.1, "Command is let go")
let left = CGEventFlags(rawValue: command.rawValue | 0x08), both = CGEventFlags(rawValue: command.rawValue | 0x18)
r = take(event(54, true, both)); ok(r.0 == [line(Int(IN_KEY_DOWN), 54, command)], "the right Command key while the left one is down")
r = take(event(54, false, left)); ok(r.0 == [line(Int(IN_KEY_UP), 54, command)], "is let go although the left one is still down")
ok(KeyGrab.modifierDown(0, command.rawValue) == nil, "other keys are no modifiers")
r = take(event(0)); ok(r.0 == [line(Int(IN_KEY_DOWN), 0, [])] && !r.1, "plain keys keep their order with the others")
r = take(event(160)); ok(r.0.isEmpty && r.1, "keys that the other side does not take stay here")

r = take(event(escape, true, chord)); ok(r.0.isEmpty && !r.1 && states == [false] && !g.on, "Control-Option-Command-Escape gives the keys back")
r = take(event(escape, true, chord, again: true)); ok(r.0.isEmpty && !r.1 && states == [false], "once, also when held")
r = take(event(tab, true, command)); ok(r.0.isEmpty && r.1, "Command-Tab then works here")
let plain = event(commandKey, true, command); r = take(plain); ok(r.0.isEmpty && r.1 && !KeyGrab.sent(plain), "and Command is left to the window")
r = take(event(escape, true, chord)); ok(states == [false, true] && g.on, "the same keys take them again")
r = take(event(escape, true, [.maskAlternate, .maskCommand])); ok(r.0.count == 1 && !r.1, "Option-Command-Escape goes to the other Mac")
r = take(event(escape, true, chord.union(.maskShift))); ok(r.0.count == 1 && !r.1 && g.on, "with Shift too")

live = false
r = take(event(tab, true, command)); ok(r.0.isEmpty && r.1, "nothing is taken while there is no connection")
r = take(event(escape, true, chord)); ok(r.0.isEmpty && r.1 && g.on, "not even the way out")
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
