import Foundation

/// A label and value (a fact from the business's systems, or a detail of an action to confirm).
public struct KroosFact: Equatable, Sendable, Decodable {
    public let label: String
    public let value: String
    public init(label: String, value: String) { self.label = label; self.value = value }
}

/// A table of the signed-in person's own data, from the business's context provider (e.g. "Booking B123").
public struct KroosDataCard: Equatable, Sendable, Decodable {
    public let title: String
    public let rows: [KroosFact]
    public let url: String?
}

/// A change the assistant prepared (cancel, reschedule…). Nothing happens until the person taps Confirm:
/// call `KroosChat.decide(_:confirm:)`.
public struct KroosConfirmation: Equatable, Sendable, Decodable, Identifiable {
    public let id: String
    public let title: String
    public let details: [KroosFact]
    public let expiresAt: String?
}

/// One message in the conversation.
public struct KroosMessage: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable { case user, assistant }
    public let id: String
    public let role: Role
    public let text: String
    public let citations: [KroosCitation]
    /// Tables of the person's own data shown under the answer.
    public let cards: [KroosDataCard]
    /// Changes waiting for the person's Confirm or Cancel.
    public internal(set) var confirmations: [KroosConfirmation]
    /// "employee" when your token made this the employee assistant (staff), otherwise nil.
    public let face: String?
    /// A message the business sent this person (see `checkInbox()`), with an optional link.
    public let isNotice: Bool
    public let link: URL?
    public let linkLabel: String?

    public init(id: String, role: Role, text: String, citations: [KroosCitation] = [], cards: [KroosDataCard] = [],
                confirmations: [KroosConfirmation] = [], face: String? = nil, isNotice: Bool = false, link: URL? = nil, linkLabel: String? = nil) {
        self.id = id; self.role = role; self.text = text; self.citations = citations; self.cards = cards
        self.confirmations = confirmations; self.face = face; self.isNotice = isNotice; self.link = link; self.linkLabel = linkLabel
    }
}

public struct KroosCitation: Equatable, Sendable, Decodable {
    public let title: String
    public let url: String?
}

public struct KroosError: Error, LocalizedError, Equatable {
    public let status: Int
    public let code: String?
    public let message: String
    public var errorDescription: String? { message }
}

/// Talks to the Kroos website chatbot API from a native app.
///
/// - `publishableKey`: your `kroos_pk_…` key (public by design).
/// - `appId`: `"ios:<bundle id>"`, registered as `app:ios:<bundle id>` in your Kroos allowed origins.
/// - `tokenProvider`: returns a fresh end-user token from **your** backend for the signed-in user, or `nil`
///   when nobody is signed in. Never sign tokens in the app. Staff get the employee assistant when your backend
///   adds `"face": "employee"` and `employee_ref` to their token.
@MainActor
public final class KroosChat: ObservableObject {
    public static let version = "0.3.0"
    @Published public private(set) var messages: [KroosMessage] = []
    @Published public private(set) var isSending = false
    @Published public private(set) var lastError: String?

    public let publishableKey: String
    public let appId: String
    public let api: URL
    private let tokenProvider: (@Sendable () async -> String?)?
    private let session: URLSession
    private var conversationId: String?
    private var conversationKey: String?
    /// Who the current conversation belongs to (the token's `sub`; nil when nobody was signed in).
    private var conversationSub: String?
    /// The screen the person is on, in your words (e.g. "Order details"). Set it as they move around your app
    /// so Kroos can answer about what they're looking at. Sent with each message; never personal data.
    public var screen: String?
    private var token: String?

    public init(publishableKey: String,
                appId: String = "ios:" + (Bundle.main.bundleIdentifier ?? "unknown"),
                api: URL = URL(string: "https://api.kroos.ai")!,
                session: URLSession = .shared,
                tokenProvider: (@Sendable () async -> String?)? = nil) {
        precondition(publishableKey.hasPrefix("kroos_pk_"), "Use your Kroos publishable key (kroos_pk_…), never a secret key.")
        self.publishableKey = publishableKey
        self.appId = appId.lowercased()
        self.api = api
        self.session = session
        self.tokenProvider = tokenProvider
    }

    /// Start over. Optional: when your `tokenProvider` returns a token for a different person (or none after
    /// sign-out), the next `send` starts a fresh conversation on its own, so nobody sees someone else's chat.
    public func reset() {
        messages = []
        conversationId = nil
        conversationKey = nil
        conversationSub = nil
        token = nil
        lastError = nil
    }

    /// Send a message and append the reply.
    @discardableResult
    public func send(_ text: String) async -> KroosMessage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSending else { return nil }
        await forgetIfAnotherPerson()
        messages.append(KroosMessage(id: UUID().uuidString, role: .user, text: trimmed))
        isSending = true
        lastError = nil
        defer { isSending = false }
        do {
            let reply = try await ask(trimmed, retryOnToken: true)
            messages.append(reply)
            return reply
        } catch let e as KroosError {
            lastError = e.message
        } catch {
            lastError = "Couldn't reach the assistant. Check your connection and try again."
        }
        return nil
    }

    /// The person tapped Confirm (or Cancel) on a prepared change. Appends what happened and returns it.
    @discardableResult
    public func decide(_ confirmation: KroosConfirmation, confirm: Bool) async -> KroosMessage? {
        lastError = nil
        do {
            let (status, data) = try await post("api/public/v1/actions/\(confirmation.id)", ["confirm": confirm])
            for i in messages.indices { messages[i].confirmations.removeAll { $0.id == confirmation.id } }
            guard (200..<300).contains(status) else { throw error(status, data) }
            let r = try JSONDecoder().decode(ActionReply.self, from: data)
            let text: String
            switch r.status {
            case "done": text = "Done: \(confirmation.title)." + (r.result.map { "\n\($0)" } ?? "")
            case "cancelled": text = "Cancelled. Nothing changed."
            case "running": text = "Working on it…"
            default: text = "That didn't work" + (r.result.map { ": \($0)" } ?? ".")
            }
            let m = KroosMessage(id: UUID().uuidString, role: .assistant, text: text)
            messages.append(m)
            return m
        } catch let e as KroosError {
            lastError = e.message
        } catch {
            lastError = "Couldn't reach the assistant. Check your connection and try again."
        }
        return nil
    }

    /// Messages the business sent this signed-in person ("Your booking was approved"), each delivered once.
    /// Call it when the chat opens and every minute or so while it's open. Returns how many arrived.
    @discardableResult
    public func checkInbox() async -> Int {
        guard tokenProvider != nil else { return 0 }
        await forgetIfAnotherPerson()
        guard let (status, data) = try? await post("api/public/v1/inbox", [:]), (200..<300).contains(status),
              let r = try? JSONDecoder().decode(InboxReply.self, from: data) else { return 0 }
        for n in r.messages {
            messages.append(KroosMessage(id: n.id, role: .assistant, text: n.text, isNotice: true,
                                         link: n.url.flatMap(URL.init(string:)), linkLabel: n.label))
        }
        return r.messages.count
    }

    /// The person turns the business's messages off (or back on).
    public func setNotices(_ on: Bool) async {
        lastError = nil
        do {
            let (status, data) = try await post("api/public/v1/notices", ["on": on])
            guard (200..<300).contains(status) else { throw error(status, data) }
        } catch let e as KroosError { lastError = e.message } catch { lastError = "Couldn't reach the assistant." }
    }

    // MARK: - Internals

    private struct ChatReply: Decodable {
        let answer: String
        let conversationId: String
        let conversationKey: String?
        let turnId: String
        let citations: [KroosCitation]?
        let dataCards: [KroosDataCard]?
        let confirmations: [KroosConfirmation]?
        let face: String?
    }
    private struct ActionReply: Decodable { let status: String; let summary: String?; let result: String? }
    private struct InboxReply: Decodable { struct N: Decodable { let id: String; let text: String; let url: String?; let label: String? }; let messages: [N] }
    private struct ErrorBody: Decodable { struct E: Decodable { let code: String?; let message: String? }; let error: E? }

    /// Signing in keeps the conversation (it becomes the signed-in person's); signing out or another person
    /// signing in starts a fresh one.
    private func forgetIfAnotherPerson() async {
        guard conversationId != nil, conversationSub != nil else { return }
        let who = KroosToken.subject(of: await currentToken(force: false))
        if who != conversationSub { messages = []; conversationId = nil; conversationKey = nil; conversationSub = nil }
    }

    private func error(_ status: Int, _ data: Data) -> KroosError {
        let err = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
        return KroosError(status: status, code: err?.code, message: err?.message ?? "Something went wrong (\(status)).")
    }

    private func post(_ path: String, _ extra: [String: Any], userToken: String?? = nil) async throws -> (Int, Data) {
        let tok: String? = if let userToken { userToken } else { await currentToken(force: false) }
        var req = URLRequest(url: api.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(appId, forHTTPHeaderField: "X-Kroos-App")
        req.setValue("KroosKit/\(Self.version)", forHTTPHeaderField: "User-Agent")
        var body = extra
        body["pk"] = publishableKey
        if let tok { body["userToken"] = tok }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func ask(_ text: String, retryOnToken: Bool) async throws -> KroosMessage {
        let userToken = await currentToken(force: false)
        var body: [String: Any] = ["message": text]
        if let conversationId { body["conversationId"] = conversationId }
        if let conversationKey { body["conversationKey"] = conversationKey }
        var context: [String: Any] = ["tz": TimeZone.current.identifier]
        if let screen, !screen.isEmpty { context["screen"] = String(screen.prefix(80)) }
        body["context"] = context
        let (status, data) = try await post("api/public/v1/chat", body, userToken: .some(userToken))
        guard (200..<300).contains(status) else {
            let e = error(status, data)
            if status == 401, e.code == "auth.enduser_token_invalid", retryOnToken, tokenProvider != nil {
                token = nil
                return try await ask(text, retryOnToken: false)
            }
            throw e
        }
        let r = try JSONDecoder().decode(ChatReply.self, from: data)
        conversationId = r.conversationId
        conversationKey = r.conversationKey ?? conversationKey
        conversationSub = KroosToken.subject(of: userToken)
        return KroosMessage(id: r.turnId, role: .assistant, text: r.answer, citations: r.citations ?? [],
                            cards: r.dataCards ?? [], confirmations: r.confirmations ?? [], face: r.face)
    }

    private func currentToken(force: Bool) async -> String? {
        guard let tokenProvider else { return nil }
        if !force, let token, KroosToken.expiry(of: token).map({ $0.timeIntervalSinceNow > 60 }) == true { return token }
        token = await tokenProvider()
        return token
    }
}

/// Helpers for end-user tokens returned by your backend.
public enum KroosToken {
    /// The `sub` of a JWT, without verifying it: used only to notice that the signed-in person changed.
    public static func subject(of jwt: String?) -> String? {
        guard let jwt, let obj = claims(jwt) else { return nil }
        return obj["sub"] as? String
    }
    static func claims(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
    /// The `exp` of a JWT, without verifying it (only your backend and Kroos verify tokens).
    public static func expiry(of jwt: String) -> Date? {
        guard let exp = claims(jwt)?["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
