import SwiftUI

/// A ready-made chat screen. Present it in a sheet or push it from a Help row.
public struct KroosChatView: View {
    @ObservedObject private var chat: KroosChat
    @State private var draft = ""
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
                        bubble(KroosMessage(id: "greeting", role: .assistant, text: greeting, citations: []))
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
            }
            .padding(10)
            .background(m.role == .user ? Color.accentColor.opacity(0.15) : Color.gray.opacity(0.12))
            .cornerRadius(14)
            if m.role == .assistant { Spacer(minLength: 40) }
        }
        .padding(.horizontal, 12)
    }
}
