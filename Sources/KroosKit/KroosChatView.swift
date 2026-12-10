import SwiftUI

/// A ready-made chat screen. Present it in a sheet or push it from a Help row.
/// It shows data cards, Confirm/Cancel for prepared changes, and the business's messages (checked when the
/// screen opens and every minute while it's open), each with a "Stop these messages" link.
public struct KroosChatView: View {
    @ObservedObject private var chat: KroosChat
    @State private var draft = ""
    @State private var noticesOff = false
    private let title: String
    private let greeting: String

    public init(chat: KroosChat, title: String = "Help", greeting: String = "Hi! How can I help?") {
        self.chat = chat
        self.title = title
        self.greeting = greeting
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        bubble(KroosMessage(id: "greeting", role: .assistant, text: greeting))
                        ForEach(chat.messages) { bubble($0).id($0.id) }
                        if chat.isSending { ProgressView().padding(.leading, 12) }
                        if let err = chat.lastError { Text(err).font(.footnote).foregroundColor(.red).padding(.horizontal, 12) }
                    }
                    .padding(.vertical, 12)
                }
                .onChange(of: chat.messages.count) { _ in
                    if let last = chat.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            Divider()
            HStack(spacing: 8) {
                TextField("Ask a question", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .accessibilityLabel("Message")
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || chat.isSending)
                    .accessibilityLabel("Send")
            }
            .padding(10)
        }
        .navigationTitle(title)
        .task {
            while !Task.isCancelled {
                if !noticesOff { await chat.checkInbox() }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    private func send() {
        let text = draft
        draft = ""
        Task { await chat.send(text) }
    }

    @ViewBuilder private func bubble(_ m: KroosMessage) -> some View {
        HStack {
            if m.role == .user { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 6) {
                Text((try? AttributedString(markdown: m.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(m.text))
                ForEach(m.citations.filter { $0.url != nil }, id: \.title) { c in
                    if let s = c.url, let u = URL(string: s) { Link(c.title, destination: u).font(.footnote) }
                }
                ForEach(Array(m.cards.enumerated()), id: \.offset) { _, card in cardView(card) }
                ForEach(m.confirmations) { c in confirmView(c) }
                if m.isNotice {
                    if let u = m.link { Link(m.linkLabel ?? "Open", destination: u).font(.footnote) }
                    Button("Stop these messages") { noticesOff = true; Task { await chat.setNotices(false) } }
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            .padding(10)
            .background(m.role == .user ? Color.accentColor.opacity(0.15) : Color.gray.opacity(0.12))
            .cornerRadius(14)
            if m.role == .assistant { Spacer(minLength: 40) }
        }
        .padding(.horizontal, 12)
    }

    @ViewBuilder private func cardView(_ card: KroosDataCard) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(card.title).font(.subheadline.bold())
            ForEach(Array(card.rows.enumerated()), id: \.offset) { _, r in
                HStack(alignment: .top) { Text(r.label).foregroundColor(.secondary); Spacer(); Text(r.value).multilineTextAlignment(.trailing) }.font(.footnote)
            }
            if let s = card.url, let u = URL(string: s) { Link("Open", destination: u).font(.footnote) }
        }
        .padding(8)
        .background(Color.gray.opacity(0.08))
        .cornerRadius(10)
    }

    @ViewBuilder private func confirmView(_ c: KroosConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(c.title).font(.subheadline.bold())
            ForEach(Array(c.details.enumerated()), id: \.offset) { _, d in
                HStack(alignment: .top) { Text(d.label).foregroundColor(.secondary); Spacer(); Text(d.value).multilineTextAlignment(.trailing) }.font(.footnote)
            }
            HStack {
                Button("Confirm") { Task { await chat.decide(c, confirm: true) } }.buttonStyle(.borderedProminent)
                Button("Cancel") { Task { await chat.decide(c, confirm: false) } }.buttonStyle(.bordered)
            }
            Text("Nothing changes until you confirm.").font(.caption2).foregroundColor(.secondary)
        }
        .padding(8)
        .background(Color.gray.opacity(0.08))
        .cornerRadius(10)
    }
}
