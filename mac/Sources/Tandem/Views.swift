import Network
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

extension Color { static let brand = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(red: 0.91, green: 0.46, blue: 0.22, alpha: 1) : NSColor(red: 0.07, green: 0.30, blue: 0.28, alpha: 1) }) }

@main struct TandemApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    @StateObject private var app = AppModel.shared
    var body: some Scene {
        Window("Tandem", id: "main") { MainView().environmentObject(app).tint(.brand) }
            .windowResizability(.contentMinSize).defaultSize(width: 460, height: 680)
            .commands { CommandMenu("Phone") {
                if let p = app.selected { MirrorCommand(app: app, phone: p) }
            } }
        MenuBarExtra { MenuView().environmentObject(app) } label: { MenuIcon(app: app) }
        SwiftUI.Settings { SettingsView().environmentObject(app).tint(.brand) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) { AppModel.shared.start() }
    func application(_ a: NSApplication, open urls: [URL]) { AppModel.shared.open(urls) }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }   // stays in the menu bar for calls
}

/// Watches the phone itself, so the menu item follows its connection.
private struct MirrorCommand: View {
    let app: AppModel
    @ObservedObject var phone: Phone
    var body: some View { Button("Mirror Screen") { app.mirror(phone) }.keyboardShortcut("m", modifiers: [.command, .shift]).disabled(!phone.online) }
}

struct MenuView: View {
    @EnvironmentObject var app: AppModel
    var body: some View { if let p = app.selected { PhoneMenu(phone: p) } else { AppMenu() } }
}

private struct PhoneMenu: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var phone: Phone
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(phone.online ? "\(phone.name)\(phone.battery >= 0 ? ", \(phone.battery)%\(phone.charging ? ", charging" : "")" : "")" : "\(phone.name) is not connected")
        if let k = phone.code, k.fresh { Button("Copy Code \(k.code) from \(k.from)") { Alerts.copy(code: k.code) } }
        if let c = phone.call {
            Divider(); Text(c.state == "ringing" ? "\(c.title) is calling" : "On a call with \(c.title)")
            if c.state == "ringing" { Button("Answer") { app.answer(phone) } }
            Button(c.state == "ringing" ? "Decline" : "Hang Up") { phone.send("hangup") }
        }
        Divider()
        Button("Mirror Screen") { app.mirror(phone) }.disabled(!phone.online)
        Button("Send File…") { pickFiles(phone) }.disabled(!phone.online)
        Button("Find My Phone") { phone.send("ring") }.disabled(!phone.online)
        Divider()
        Menu(phone.unreadTexts > 0 ? "Messages (\(phone.unreadTexts) unread)" : "Messages") {
            ForEach(phone.texts.prefix(6)) { t in Button("\(phone.unread(t) > 0 ? "● " : "")\(t.title): \(String(t.text.replacingOccurrences(of: "\n", with: " ").prefix(40)))") { phone.openChat(t); go(4) } }
            Divider(); Button("All Messages") { phone.closeChat(); go(4) }
        }.disabled(!phone.canText)
        Menu("Recent Calls") { ForEach(phone.log.prefix(6)) { c in Button("Call \(c.title)") { app.dial(phone, c.number) }.disabled(c.number.isEmpty) } }.disabled(!phone.online || !phone.canCall || phone.log.isEmpty)
        Divider()
        AppMenu()
    }
    private func go(_ tab: Int) { app.tab = tab; openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
}

private struct AppMenu: View {
    @Environment(\.openWindow) private var openWindow
    @State private var atLogin = LoginItem.on
    var body: some View {
        Button("Open Tandem") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        SettingsLink { Text("Settings…") }
        Toggle("Open at Login", isOn: Binding(get: { atLogin }, set: { LoginItem.set($0); atLogin = LoginItem.on })).onAppear { atLogin = LoginItem.on }
        Button("Quit Tandem") { NSApp.terminate(nil) }
    }
}

enum LoginItem {
    static var on: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ want: Bool) {
        do { try want ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch { log.error("open at login: \(error.localizedDescription)") }
    }
}

struct MenuIcon: View {
    @ObservedObject var app: AppModel
    var body: some View { if let p = app.selected { Dot(phone: p) } else { Image(systemName: "laptopcomputer.and.iphone") } }
    private struct Dot: View {
        @ObservedObject var phone: Phone
        var body: some View {
            Image(systemName: phone.online ? "laptopcomputer.and.iphone" : "iphone.slash")
            if phone.unreadTexts > 0 { Text("\(phone.unreadTexts)") }
        }
    }
}

func pickFiles(_ p: Phone) {
    let o = NSOpenPanel(); o.allowsMultipleSelection = true; o.canChooseDirectories = false; o.prompt = "Send"
    NSApp.activate(ignoringOtherApps: true)
    if o.runModal() == .OK { p.sendFiles(o.urls) }
}

struct MainView: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var adding = false
    var body: some View {
        Group { if let p = app.selected { PhoneView(phone: p, adding: $adding) } else { AddPhone() } }
            .frame(minWidth: 460, minHeight: 520)
            .onAppear { app.openMain = { openWindow(id: "main") } }
            .sheet(isPresented: $adding) {
                VStack(spacing: 0) { AddPhone(); Divider(); HStack { Spacer(); Button("Done") { adding = false }.keyboardShortcut(.cancelAction) }.padding(12) }.frame(width: 420, height: 460)
            }
            .sheet(isPresented: Binding(get: { app.pairing != nil }, set: { if !$0 { app.cancelPairing() } })) { PairSheet().environmentObject(app) }
            .onChange(of: app.phones.count) { adding = false }
    }
}

struct AddPhone: View {
    @EnvironmentObject var app: AppModel
    @State private var address = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add your phone").font(.largeTitle.bold())
            Text("On the phone, open Tandem and tap Pair a Mac. Then choose it here. Both need the same Wi-Fi.").foregroundStyle(.secondary)
            if app.networkDenied {
                Label("Tandem isn't allowed to look for devices. Turn it on in System Settings, Privacy & Security, Local Network.", systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
            }
            let list = app.found.filter { f in !app.phones.contains { $0.id == f.id && $0.online } }
            if list.isEmpty {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Looking on this Wi-Fi…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, minHeight: 90)
            } else {
                ForEach(list) { f in
                    Button { app.pair(f.endpoint, name: f.name) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) { Text(f.name).font(.headline); if !f.model.isEmpty { Text(f.model).font(.callout).foregroundStyle(.secondary) } }
                            Spacer(); Text("Pair").fontWeight(.semibold).foregroundStyle(Color.brand)
                        }.padding(14).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12)).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            Spacer()
            DisclosureGroup("Not showing up?") {
                HStack {
                    TextField("Phone's Wi-Fi address, like 192.168.0.20", text: $address).textFieldStyle(.roundedBorder).onSubmit(go)
                    Button("Pair", action: go).disabled(address.isEmpty)
                }.padding(.top, 6)
            }
        }.padding(24)
    }
    private func go() {
        let p = address.split(separator: ":")
        guard let h = p.first else { return }
        app.pair(.hostPort(host: .init(String(h)), port: p.count > 1 ? NWEndpoint.Port(String(p[1])) ?? 47800 : 47800), name: String(h))
    }
}

struct PairSheet: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        VStack(spacing: 16) {
            if let p = app.pairing {
                Text("Pair with \(p.name)").font(.title2.bold())
                if let e = p.error { Text(e).multilineTextAlignment(.center); Button("Close") { app.cancelPairing() }.keyboardShortcut(.defaultAction) }
                else if let c = p.code {
                    Text(c.prefix(3) + " " + c.suffix(3)).font(.system(size: 44, weight: .semibold, design: .monospaced)).textSelection(.disabled)
                    Text(p.confirmed ? "Now confirm on the phone." : "Check that the phone shows the same number.").foregroundStyle(.secondary)
                    HStack {
                        Button("Cancel") { app.cancelPairing() }.keyboardShortcut(.cancelAction)
                        Button("It matches") { app.confirmPairing() }.keyboardShortcut(.defaultAction).disabled(p.confirmed)
                    }
                } else { ProgressView(); Button("Cancel") { app.cancelPairing() }.keyboardShortcut(.cancelAction) }
            }
        }.padding(28).frame(width: 340)
    }
}

struct PhoneView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var phone: Phone
    @Binding var adding: Bool
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Menu {
                        ForEach(app.phones) { p in Button(p.name) { app.select(p) } }
                        Divider(); Button("Add Phone…") { adding = true }
                        Button("Unpair \(phone.name)", role: .destructive) { app.forget(phone) }
                    } label: { Text(phone.name).font(.title.bold()) }.menuStyle(.borderlessButton).fixedSize()
                    Spacer()
                    if phone.online, phone.battery >= 0 {
                        Label("\(phone.battery)%", systemImage: phone.charging ? "battery.100percent.bolt" : phone.battery > 60 ? "battery.75percent" : phone.battery > 20 ? "battery.50percent" : "battery.25percent")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if phone.online {
                    HStack(spacing: 10) {
                        Button { app.mirror(phone) } label: { Label(phone.mirror == "off" || phone.mirror == "paused" ? "Mirror Screen" : "Show Mirror", systemImage: "rectangle.on.rectangle").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent)
                        Button { phone.send("ring") } label: { Label("Find", systemImage: "bell.and.waves.left.and.right") }.help("Ring the phone for 20 seconds")
                    }.controlSize(.large)
                    if phone.mirror == "paused" {
                        HStack { Text("Sharing is on standby, so it reopens without asking the phone.").foregroundStyle(.secondary); Spacer(); Button("Stop") { app.stopSharing(phone) }.buttonStyle(.link) }.font(.callout)
                    }
                } else {
                    Text("Not connected. It reconnects by itself when the phone is on this Wi-Fi with Tandem running.").foregroundStyle(.secondary)
                    if phone.problem?.contains("Pair again") == true, let f = app.found.first(where: { $0.id == phone.id }) {
                        Text("On the phone, open Tandem and tap Pair a Mac first.").foregroundStyle(.secondary)
                        Button("Pair Again") { phone.problem = nil; app.pair(f.endpoint, name: f.name) }.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
                if let e = phone.problem {
                    HStack(alignment: .top) { Text(e); Spacer(); Button { phone.problem = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss") }
                        .padding(10).background(.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                }
                Picker("", selection: $app.tab) { Text("Calls").tag(0); Text(phone.unreadTexts > 0 ? "Messages (\(phone.unreadTexts))" : "Messages").tag(4); Text("Contacts").tag(1); Text("Notifications").tag(2); Text("Files").tag(3) }.pickerStyle(.segmented).labelsHidden()
            }.padding(20)
            Divider()
            switch app.tab { case 0: CallsTab(phone: phone); case 1: ContactsTab(phone: phone); case 2: NotesTab(phone: phone); case 4: MessagesTab(phone: phone); default: FilesTab(phone: phone) }
        }
    }
}

struct Hint: View {
    let title, text: String
    var body: some View { VStack(spacing: 6) { Text(title).font(.headline); Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center) }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

struct CallRow: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var phone: Phone
    let title, detail, number: String
    var when: Date?
    var missed = false
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) { Text(title).foregroundStyle(missed ? .red : .primary); Text(detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            Spacer()
            if let when { Text(when, format: .relative(presentation: .named)).font(.callout).foregroundStyle(.secondary) }
            Button { app.message(phone, number, title == number ? "" : title) } label: { Image(systemName: "message.fill") }.buttonStyle(.borderless).help("Message \(title)").disabled(!phone.online || !phone.canText || number.isEmpty)
            Button { app.dial(phone, number) } label: { Image(systemName: "phone.fill") }.buttonStyle(.borderless).help("Call \(title)").disabled(!phone.online || !phone.canCall || number.isEmpty)
        }.padding(.vertical, 3)
    }
}

struct CountryPicker: View {
    @ObservedObject var phone: Phone
    @AppStorage("country") private var chosen = ""
    @State private var open = false
    @State private var find = ""
    var body: some View {
        let c = phone.country
        Button { open = true } label: { HStack(spacing: 4) { Text(c.flag); Text("+\(c.code)").monospacedDigit(); Image(systemName: "chevron.down").font(.caption2) } }
            .help("Country code: \(c.name)").accessibilityLabel("Country code, \(c.name)")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(spacing: 0) {
                    TextField("Country or code", text: $find).textFieldStyle(.roundedBorder).padding(10)
                    List(Country.all.filter { find.isEmpty || $0.name.localizedStandardContains(find) || $0.code.hasPrefix(find.filter(\.isNumber)) && find.contains(where: \.isNumber) }) { x in
                        Button { chosen = x.id; open = false; find = "" } label: {
                            HStack { Text(x.flag); Text(x.name); Spacer(); Text("+\(x.code)").foregroundStyle(.secondary).monospacedDigit(); if x == c { Image(systemName: "checkmark") } }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.frame(width: 290, height: 340)
            }
    }
}

struct CallsTab: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var phone: Phone
    private var isNumber: Bool { app.dialText.filter(\.isNumber).count >= 3 && !app.dialText.contains(where: \.isLetter) }
    private var target: String { phone.country.number(for: app.dialText) }
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    CountryPicker(phone: phone)
                    TextField("Name or number", text: $app.dialText).textFieldStyle(.roundedBorder).onSubmit { if isNumber { app.dial(phone, target) } }
                    Button("Call") { app.dial(phone, target) }.disabled(!isNumber || !phone.online || !phone.canCall)
                }.controlSize(.large)
                if isNumber { Text("Will call \(target)").font(.callout).foregroundStyle(.secondary).monospacedDigit() }
            }.padding(16)
            if phone.online && !phone.canCall { Hint(title: "Calls are off", text: "On the phone, open Tandem and turn on Calls, contacts and sound.") }
            else if !app.dialText.isEmpty { List(phone.people.filter { $0.matches(app.dialText) }) { p in CallRow(phone: phone, title: p.name, detail: p.number, number: p.number) } }
            else if phone.log.isEmpty { Hint(title: "No recent calls", text: "Calls on the phone are listed here.") }
            else { List(phone.log) { c in
                let missed = c.type == 3 || c.type == 5
                CallRow(phone: phone, title: c.title, detail: c.name.isEmpty ? (missed ? "Missed" : c.type == 2 ? "Outgoing" : "Incoming") : c.number, number: c.number, when: c.date, missed: missed)
            } }
        }
    }
}

struct ContactsTab: View {
    @ObservedObject var phone: Phone
    @State private var find = ""
    var body: some View {
        if phone.people.isEmpty { Hint(title: "No contacts yet", text: phone.canCall ? "Contacts saved on the phone appear here." : "On the phone, open Tandem and turn on Calls, contacts and sound.") }
        else {
            VStack(spacing: 0) {
                TextField("Search \(phone.people.count) contacts", text: $find).textFieldStyle(.roundedBorder).controlSize(.large).padding(16)
                List(phone.people.filter { find.isEmpty || $0.matches(find) }) { p in CallRow(phone: phone, title: p.name, detail: p.kind.isEmpty ? p.number : "\(p.number), \(p.kind.lowercased())", number: p.number) }
            }
        }
    }
}

struct NotesTab: View {
    @ObservedObject var phone: Phone
    @State private var replying: String?
    @State private var text = ""
    var body: some View {
        if phone.online && !phone.canNotify { Hint(title: "Notifications are off", text: "On the phone, open Tandem and turn on Notifications.") }
        else if phone.notes.isEmpty { Hint(title: "Nothing new", text: "Notifications from the phone appear here and in Notification Center.") }
        else { List(phone.notes) { n in
            HStack(alignment: .top, spacing: 10) {
                if let i = n.icon { Image(nsImage: i).resizable().frame(width: 30, height: 30) }
                VStack(alignment: .leading, spacing: 3) {
                    HStack { Text(n.app).font(.callout).foregroundStyle(.secondary); Spacer(); Text(n.time, format: .relative(presentation: .named)).font(.callout).foregroundStyle(.secondary) }
                    if !n.title.isEmpty { Text(n.title).fontWeight(.semibold) }
                    Text(n.text).lineLimit(6).textSelection(.enabled)
                    HStack {
                        if n.canReply { Button("Reply") { replying = replying == n.id ? nil : n.id; text = "" } }
                        Button("Clear") { phone.send("notifDismiss", ["key": n.id]) }
                    }.buttonStyle(.link)
                    if replying == n.id { TextField("Message", text: $text).textFieldStyle(.roundedBorder).onSubmit {
                        if !text.isEmpty { phone.send("notifReply", ["key": n.id, "text": text]); replying = nil }
                    } }
                }
            }.padding(.vertical, 5)
        } }
    }
}

struct FilesTab: View {
    @ObservedObject var phone: Phone
    @State private var over = false
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Text("Drop files here to send them").font(.headline)
                Text("They land in Download/Tandem on the phone.").foregroundStyle(.secondary)
                Button("Choose Files…") { pickFiles(phone) }.disabled(!phone.online)
            }.frame(maxWidth: .infinity).padding(24)
                .background(over ? Color.brand.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(style: .init(lineWidth: 1.5, dash: [6, 5])).foregroundStyle(over ? Color.brand : .secondary.opacity(0.5)))
                .padding(16).dropDestination(for: URL.self) { u, _ in phone.sendFiles(u.filter(\.isFileURL)); return true } isTargeted: { over = $0 }
            if phone.transfers.isEmpty { Hint(title: "No transfers yet", text: "To send from the phone, use Share, then Send to Mac. Files go to Downloads.") }
            else { List(phone.transfers.indices, id: \.self) { i in
                let t = phone.transfers[i]
                HStack {
                    Image(systemName: t.toPhone ? "arrow.up.forward" : "arrow.down.left").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(t.name).lineLimit(1).truncationMode(.middle)
                        if t.state == 0 { ProgressView(value: Double(t.done), total: Double(max(t.size, t.done, 1))) }
                        else { Text(t.state == 2 ? "Didn't finish" : t.size.formatted(.byteCount(style: .file))).font(.callout).foregroundStyle(t.state == 2 ? .red : .secondary) }
                    }
                    Spacer()
                    if let u = t.url, t.state == 1 { Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
                }.padding(.vertical, 3)
            } }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppModel
    @AppStorage("sound") private var sound = true
    @AppStorage("maxSide") private var side = 1920
    @AppStorage("banners") private var banners = true
    @AppStorage("clipboard") private var clip = true
    @AppStorage("ringMac") private var ring = true
    @State private var bt = ""
    @State private var atLogin = LoginItem.on
    @State private var devices: [(name: String, address: String)] = []
    var body: some View {
        Form {
            Section { Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { LoginItem.set($0); atLogin = LoginItem.on })) } footer: { Text("Tandem stays in the menu bar when its window is closed.").foregroundStyle(.secondary) }
            Section("Mirroring") {
                Toggle("Play phone sound on this Mac", isOn: $sound)
                Picker("Picture", selection: $side) { Text("Smoother").tag(1280); Text("Balanced").tag(1920); Text("Sharpest").tag(2400) }
            }
            Section {
                Toggle("Ring on this Mac", isOn: $ring)
                if let p = app.selected {
                    if !devices.isEmpty {
                        Picker("Hear and speak through", selection: Binding(get: { bt }, set: { bt = $0; app.setCallAudio(p, $0) })) {
                            Text("The phone").tag(""); ForEach(devices, id: \.address) { Text("This Mac, over Bluetooth (\($0.name))").tag($0.address) }
                        }
                        if !bt.isEmpty { CallAudioState(audio: app.audio) }
                    } else { BluetoothRow(setup: app.bluetooth, phone: p) { app.setCallAudio(p, $0); load() } }
                }
            } header: { Text("Calls") } footer: { Text("Set up Bluetooth once. After that, calls you answer or place on the Mac use its speaker and microphone. Calls you pick up on the phone stay there.").foregroundStyle(.secondary) }
            Section("Sharing") {
                Toggle("Show phone notifications", isOn: $banners)
                Toggle("Copy on Mac, paste on phone", isOn: $clip)
            }
        }.formStyle(.grouped).frame(width: 480, height: 440).onAppear(perform: load).onChange(of: app.selectedID) { load() }
    }
    private func load() { guard let p = app.selected else { return }; devices = HandsFree.entries(for: app.btName(p)); bt = app.callAudio(p) }
}

struct BluetoothRow: View {
    @ObservedObject var setup: BluetoothSetup
    @ObservedObject var phone: Phone
    let done: (String) -> Void
    var body: some View {
        switch setup.step {
        case .asking:
            HStack(alignment: .top) { ProgressView().controlSize(.small); Text("Tap Pair on the phone, and accept the request on this Mac. Both show the same number."); Spacer(); Button("Cancel") { setup.cancel() } }
        default:
            VStack(alignment: .leading, spacing: 6) {
                HStack { Text("Talk through this Mac"); Spacer(); Button("Set Up Bluetooth…") { setup.start(phone, finished: done) }.disabled(!phone.online) }
                if case .failed(let why) = setup.step { Text(why).foregroundStyle(.orange) }
            }
        }
    }
}

struct CallAudioState: View {
    @ObservedObject var audio: HandsFree
    private var text: String {
        switch audio.state {
        case "ready": "Connected"
        case "talking": "Call is on this Mac"
        case "connecting": "Connecting…"
        case "failed": "Couldn't connect. Is the phone nearby with Bluetooth on?"
        default: audio.tested == true ? "Works. Connects for calls only" : "Connects for calls only"
        }
    }
    var body: some View { LabeledContent("Bluetooth") { HStack { Text(text); Button("Test") { audio.test() }.disabled(["connecting", "ready", "talking"].contains(audio.state)) } } }
}
