// The main window: sign in, then one row for each of the user's Macs. Rare settings are under Advanced.
import SwiftUI

struct MainView: View {
    @ObservedObject var m: Model
    private static let rowHeight = 64.0, most = 7

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.name).font(.headline).lineLimit(1)
                    Text(m.connectedViewer.map { "\($0) is connected" } ?? m.serverLine).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(m.serverLine)
                }
                Spacer()
                if m.connectedViewer != nil { Button("Disconnect") { m.disconnectViewer() } }
                if m.accountState == .stopped { Button("Reconnect") { m.reconnect() } }
                if !m.signedOut { Button("Sign Out") { m.askSignOut() } }
                Button { m.advanced = true } label: { Label("Advanced", systemImage: "gearshape") }
            }
            if !m.needs.isEmpty { permissions }
            if m.shortcutsNeed { shortcuts }
            ForEach(m.rows.filter(\.asksMe)) { question($0) }
            if m.signedOut { signIn }
            if !m.rows.isEmpty {
                if m.rows.count > Self.most { ScrollView { list }.frame(height: Self.rowHeight * Double(Self.most)) } else { list }
            } else if !m.signedOut && m.accountState == .online {
                box { Text("No other Macs yet. Open Nubo Dock on your other Mac and sign in with the same account.").foregroundStyle(.secondary) }
            }
            if let n = m.updates.note { HStack { Text(n.text).fixedSize(horizontal: false, vertical: true); Spacer(); if let b = n.button { Button(b) { m.updates.press() } } } }
            if let p = m.fileProgress { HStack { Text(p).monospacedDigit(); Spacer(); Button("Stop") { m.stopFiles() } } }
            ForEach(m.notes, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if !m.viewStatus.isEmpty { Text(m.viewStatus).font(.callout).foregroundStyle(m.viewFailed ? Color.red : Color.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(20)
        .frame(width: 600)
        .fixedSize(horizontal: false, vertical: true)
        .sheet(isPresented: $m.advanced) { AdvancedView(m: m) }
        .alert("Sign out on this Mac?", isPresented: $m.signingOut) {
            Button("Sign Out", role: .destructive) { m.signOut() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Open connections end, and no other Mac can control this one until somebody signs in here again.") }
    }

    private func box<V: View>(_ tint: Color = .primary, @ViewBuilder _ v: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 10, content: v).frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(RoundedRectangle(cornerRadius: 10).fill(tint.opacity(tint == .primary ? 0.05 : 0.12)))
    }

    @ViewBuilder private var signIn: some View {
        box {
            if m.accountState == .signingIn {
                HStack { Text("Finish signing in in your browser."); Spacer(); Button("Cancel") { m.cancelSignIn() } }
            } else {
                Text("Sign in with the same account on each of your Macs.")
                if m.asksServer { TextField("Server", text: $m.server, prompt: Text(verbatim: "Server, such as https://remote.example.com")).textFieldStyle(.roundedBorder) }
                HStack {
                    Button { m.signIn("google") } label: { Text("Sign in with Google").frame(maxWidth: .infinity) }
                    Button { m.signIn("microsoft") } label: { Text("Sign in with Microsoft").frame(maxWidth: .infinity) }
                }.controlSize(.large).disabled(m.server.isEmpty)
            }
        }
    }

    private var permissions: some View {
        box(.orange) {
            Text("macOS has to allow this before another Mac can control this one:")
            ForEach(m.needs, id: \.self) { n in
                HStack { Text(n.rawValue); Spacer(); Button("Allow…") { m.allowInSettings(n) } }
            }
            if m.needs.contains(.screen) && m.askedForScreen {
                HStack { Text("Turned it on? It works after opening the app again.").font(.callout).foregroundStyle(.secondary); Spacer(); Button("Reopen") { m.reopen() } }
            }
        }
    }

    private var shortcuts: some View {
        box {
            Text("To send Command-Tab and other shortcuts of macOS to the other Mac, allow Accessibility on this one.").fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Don't Send Them") { m.sendShortcuts = false }; Button("Allow…") { m.allowInSettings(.control) } }
        }
    }

    private func question(_ r: Access.Row) -> some View {
        box(.blue) {
            Text("**\(Text(verbatim: r.name))** asks to control this Mac")
            HStack {
                Text("At any time, until you turn it off.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Don't Allow") { m.decline(r) }
                Button("Allow") { m.allow(r, true) }
            }
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(m.rows) { r in
                if r.id != m.rows.first?.id { Divider().padding(.leading, 14) }
                row(r).frame(height: Self.rowHeight)
            }
        }.background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }

    private func row(_ r: Access.Row) -> some View {
        HStack(spacing: 12) {
            Circle().fill(r.online || r.nearby ? Color.green : Color.secondary.opacity(0.4)).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: r.name).lineLimit(1)
                Text(m.detail(r)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Toggle("Can control this Mac", isOn: Binding(get: { r.allowed }, set: { m.allow(r, $0) })).toggleStyle(.switch).controlSize(.mini).font(.callout).fixedSize()
            action(r).frame(width: 96, alignment: .trailing)
        }.padding(.horizontal, 14)
    }

    @ViewBuilder private func action(_ r: Access.Row) -> some View {
        switch r.action {
        case .connect: Button("Connect") { m.connect(r) }.buttonStyle(.borderedProminent).disabled(m.connecting || !m.reachable(r))
        case .ask: Button("Ask Access") { m.ask(r) }.help("Asks \(r.name) to let this Mac control it")
        case .asked: Button("Cancel") { m.cancelAsk(r) }
        case .setupThere, .declined, .none: EmptyView()
        }
    }
}

struct AdvancedView: View {
    @ObservedObject var m: Model

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(isOn: Binding(get: { m.unattended }, set: { m.setUnattended($0) })) {
                        Text("Open at login")
                        Text("Also keeps this Mac awake while other Macs may control it and it has power.").font(.callout).foregroundStyle(.secondary)
                    }
                    if !m.unattendedStatus.isEmpty { Text(m.unattendedStatus).foregroundStyle(.red) }
                    if m.updates.present {
                        Toggle(isOn: Binding(get: { m.updates.automatic }, set: { m.updates.automatic = $0 })) {
                            Text("Install updates automatically")
                            Text(updateText).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $m.sendShortcuts) {
                        Text("Send all shortcuts to the other Mac")
                        Text("Also Command-Tab and others of macOS, while its window is in front. \(KeyGrab.wayOut) gives them back to this Mac.").font(.callout).foregroundStyle(.secondary)
                    }
                    Toggle(isOn: $m.alwaysRelay) {
                        Text("Always use relay")
                        Text("Slower. For networks where direct connections cause trouble.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if !m.controlled.isEmpty {
                    Section {
                        ForEach(m.controlled) { r in
                            Toggle(isOn: Binding(get: { m.startsBlack.contains(r.id) }, set: { if $0 { m.startsBlack.insert(r.id) } else { m.startsBlack.remove(r.id) } })) { Text(verbatim: r.name) }
                        }
                    } header: { Text("Start with a black screen") } footer: { Text("The screens of these Macs turn black as soon as you connect, before they are unlocked. The Black Screen button in the remote window changes this too.").font(.callout).foregroundStyle(.secondary) }
                }
                if m.rows.contains(where: { m.savedPasswords.contains($0.id) }) {
                    Section {
                        ForEach(m.rows.filter { m.savedPasswords.contains($0.id) }) { r in LabeledContent { Button("Forget") { m.forgetPassword(r.id) } } label: { Text(verbatim: r.name) } }
                    } header: { Text("Saved passwords") } footer: { Text("Used to unlock these Macs when you connect. They are in this Mac's keychain.").font(.callout).foregroundStyle(.secondary) }
                }
                Section("Account") {
                    if m.signedOut {
                        // In a form a text field has no border and looks like fixed text.
                        LabeledContent("Server") { TextField("Server", text: $m.server, prompt: Text(verbatim: "https://remote.example.com")).labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.leading) }
                        Text("Used when you sign in.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        LabeledContent("Server", value: m.server)
                        Text("Sign out to use another server.").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Section {
                    LabeledContent(m.name) { key(m.myKey) }
                    ForEach(m.rows) { r in
                        LabeledContent {
                            HStack { key(shortKey(r.key)); if r.listed && m.accountState == .online { Button("Remove…") { m.removing = r } } }
                        } label: { Text(verbatim: r.name) }
                    }
                } header: { Text("Keys") } footer: { Text("To be sure that a Mac in the list is really yours, compare its key with the one shown on that Mac.").font(.callout).foregroundStyle(.secondary) }
            }.formStyle(.grouped)
            HStack { Spacer(); Button("Done") { m.advanced = false }.keyboardShortcut(.defaultAction) }.padding()
        }
        .frame(width: 480, height: 480)
        .onAppear { m.findPasswords() }
        .alert("Remove \(m.removing?.name ?? "") from your account?", isPresented: Binding(get: { m.removing != nil }, set: { if !$0 { m.removing = nil } }), presenting: m.removing) { r in
            Button("Remove", role: .destructive) { m.remove(r) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Use this for a Mac that was lost or sold. All your Macs stop trusting it. If you sign in there again, it starts as a new Mac.") }
    }
    private var updateText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return "This is version \(version). " + (Updates.needsPassword ? "On this Mac an update needs an administrator's password, so it cannot install by itself."
            : "Nubo Dock restarts for this, but never during a connection. Turn it on for a Mac that nobody sits at.")
    }
    private func key(_ s: String) -> some View { Text(s).font(.system(.callout, design: .monospaced)).textSelection(.enabled) }
}
