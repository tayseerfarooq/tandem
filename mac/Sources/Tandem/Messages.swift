import SwiftUI

/// Text messages on the phone: a list of conversations, then one conversation.
struct MessagesTab: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var phone: Phone
    @State private var find = ""
    @State private var writing = false
    var body: some View {
        if phone.online && !phone.canText { Hint(title: "Messages are off", text: "On the phone, open Tandem and turn on Messages.") }
        else if phone.chat != nil { ChatView(phone: phone) }
        else {
            VStack(spacing: 0) {
                HStack {
                    TextField("Search messages", text: $find).textFieldStyle(.roundedBorder)
                    Button { writing = true } label: { Image(systemName: "square.and.pencil") }.help("New message").disabled(!phone.online)
                        .popover(isPresented: $writing, arrowEdge: .bottom) { NewMessage(phone: phone) { writing = false } }
                }.controlSize(.large).padding(16)
                let list = phone.texts.filter { find.isEmpty || $0.title.localizedStandardContains(find) || $0.number.contains(find) || $0.text.localizedStandardContains(find) }
                if phone.texts.isEmpty { Hint(title: "No messages", text: "Text messages on the phone are listed here.") }
                else if list.isEmpty { Hint(title: "Nothing found", text: "Search looks at names, numbers and the latest message.") }
                else { List(list) { t in
                    let n = phone.unread(t)
                    Button { phone.openChat(t) } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Circle().fill(n > 0 ? Color.brand : .clear).frame(width: 8, height: 8).padding(.top, 5)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(alignment: .firstTextBaseline) { Text(t.title).fontWeight(n > 0 ? .bold : .medium).lineLimit(1); Spacer(); Text(t.date, format: .relative(presentation: .named)).font(.callout).foregroundStyle(.secondary) }
                                Text((t.out ? "You: " : "") + t.text).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }.padding(.vertical, 4).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHint(n > 0 ? "\(n) unread" : "")
                } }
            }
        }
    }
}

private struct NewMessage: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var phone: Phone
    let close: () -> Void
    @State private var to = ""
    private var isNumber: Bool { to.filter(\.isNumber).count >= 3 && !to.contains(where: \.isLetter) }
    private var target: String { phone.country.number(for: to) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { CountryPicker(phone: phone); TextField("Name or number", text: $to).textFieldStyle(.roundedBorder).onSubmit { if isNumber { go(target, "") } } }.padding(12)
            if isNumber { Button("Message \(target)") { go(target, "") }.padding([.horizontal, .bottom], 12) }
            List(phone.people.filter { to.isEmpty || $0.matches(to) }.prefix(100)) { p in
                Button { go(p.number, p.name) } label: { VStack(alignment: .leading) { Text(p.name); Text(p.number).font(.callout).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
            }
        }.frame(width: 320, height: 360)
    }
    private func go(_ n: String, _ name: String) { app.message(phone, n, name); close() }
}

private struct ChatView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject var phone: Phone
    @State private var text = ""
    private var number: String { phone.chat?.number ?? "" }
    /// Banks and shops send from names, which can't get an answer.
    private var canReply: Bool { !number.contains(where: \.isLetter) && number.filter(\.isNumber).count >= 3 }
    private var ready: Bool { phone.online && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { phone.closeChat() } label: { Label("Messages", systemImage: "chevron.left") }.keyboardShortcut("[", modifiers: .command)
                Spacer()
                VStack(spacing: 0) { Text(phone.chat?.title ?? "").fontWeight(.semibold).lineLimit(1); if phone.chat?.title != number { Text(number).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) } }
                Spacer()
                Button { app.dial(phone, number) } label: { Image(systemName: "phone.fill") }.help("Call").disabled(!canReply || !phone.online || !phone.canCall)
            }.buttonStyle(.borderless).padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            ScrollView {
                LazyVStack(spacing: 6) {
                    let all = phone.messages + phone.outgoing
                    ForEach(Array(all.enumerated()), id: \.element.id) { i, m in
                        if i == 0 || m.date.timeIntervalSince(all[i - 1].date) > 3600 {
                            Text(m.date, format: .dateTime.weekday().day().month().hour().minute()).font(.caption).foregroundStyle(.secondary).padding(.top, 10)
                        }
                        Bubble(m: m)
                    }
                }.padding(16)
            }.defaultScrollAnchor(.bottom)
            Divider()
            if canReply {
                HStack(alignment: .bottom) {
                    TextField("Text message", text: $text, axis: .vertical).lineLimit(1...5).textFieldStyle(.roundedBorder).onSubmit(go)
                    Button("Send", action: go).buttonStyle(.borderedProminent).disabled(!ready)
                }.controlSize(.large).padding(12)
            } else { Text("This sender can't receive replies.").foregroundStyle(.secondary).padding(14) }
        }.onChange(of: phone.chat?.number) { text = "" }
    }
    private func go() { guard ready else { return }; phone.sendText(text.trimmingCharacters(in: .whitespacesAndNewlines)); text = "" }
}

private struct Bubble: View {
    let m: TextMessage
    var body: some View {
        HStack {
            if m.out { Spacer(minLength: 60) }
            VStack(alignment: m.out ? .trailing : .leading, spacing: 3) {
                Text(m.text).textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 8)
                    .background(m.out ? Color.brand.opacity(0.22) : Color.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
                if m.state == "sending" { Text("Sending…").font(.caption).foregroundStyle(.secondary) }
                if m.state == "failed" { Text(m.why.isEmpty ? "Not sent" : "Not sent. " + m.why).font(.caption).foregroundStyle(.red) }
            }
            if !m.out { Spacer(minLength: 60) }
        }
    }
}
