import Foundation

/// One message in the conversation.
public struct KroosMessage: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable { case user, assistant }
    public let id: String
    public let role: Role
    public let text: String
    public let citations: [KroosCitation]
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
///   when nobody is signed in. Never sign tokens in the app.
@MainActor
public final class KroosChat: ObservableObject {
    @Published public private(set) var messages: [KroosMessage] = []
    @Published public private(set) var isSending = false
    @Published public private(set) var lastError: String?

    public let publishableKey: String
    public let appId: String
    public let api: URL
    private let tokenProvider: (@Sendable () async -> String?)?
    private let session: URLSession
    private var conversationId: String?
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
        conversationSub = nil
        token = nil
        lastError = nil
    }

    /// Send a message and append the reply.
    @discardableResult
    public func send(_ text: String) async -> KroosMessage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSending else { return nil }
        // Signing in keeps the conversation (it becomes the signed-in person's); signing out or another person
        // signing in starts a fresh one.
        if conversationId != nil, conversationSub != nil {
            let who = KroosToken.subject(of: await currentToken(force: false))
            if who != conversationSub { messages = []; conversationId = nil; conversationSub = nil }
        }
        messages.append(KroosMessage(id: UUID().uuidString, role: .user, text: trimmed, citations: []))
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

    // MARK: - Internals

    private struct ChatReply: Decodable {
        let answer: String
        let conversationId: String
        let turnId: String
        let citations: [KroosCitation]?
    }
    private struct ErrorBody: Decodable { struct E: Decodable { let code: String?; let message: String? }; let error: E? }

    private func ask(_ text: String, retryOnToken: Bool) async throws -> KroosMessage {
        let userToken = await currentToken(force: false)
        var req = URLRequest(url: api.appendingPathComponent("api/public/v1/chat"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(appId, forHTTPHeaderField: "X-Kroos-App")
        req.setValue("KroosKit/0.2.1", forHTTPHeaderField: "User-Agent")
        var body: [String: Any] = ["pk": publishableKey, "message": text]
        if let conversationId { body["conversationId"] = conversationId }
        if let userToken { body["userToken"] = userToken }
        var context: [String: Any] = ["tz": TimeZone.current.identifier]
        if let screen, !screen.isEmpty { context["screen"] = String(screen.prefix(80)) }
        body["context"] = context
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let err = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
            if status == 401, err?.code == "auth.enduser_token_invalid", retryOnToken, tokenProvider != nil {
                token = nil
                return try await ask(text, retryOnToken: false)
            }
            throw KroosError(status: status, code: err?.code, message: err?.message ?? "Something went wrong (\(status)).")
        }
        let r = try JSONDecoder().decode(ChatReply.self, from: data)
        conversationId = r.conversationId
        conversationSub = KroosToken.subject(of: userToken)
        return KroosMessage(id: r.turnId, role: .assistant, text: r.answer, citations: r.citations ?? [])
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
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = obj["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
