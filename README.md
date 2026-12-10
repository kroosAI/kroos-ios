# KroosKit

The Kroos AI Chatbot for iOS 15+ and macOS 12+.

1. In the Kroos console, add `app:ios:<your bundle id>` to the allowed origins.
2. In Xcode, choose File → Add Package Dependencies, enter `https://github.com/kroosAI/kroos-ios`, and import `KroosKit`.

```swift
import KroosKit

let chat = KroosChat(publishableKey: "kroos_pk_…") {
    // A fresh end-user token from YOUR backend for the signed-in user; nil when signed out.
    try? await MyAPI.shared.kroosToken()
}

struct HelpScreen: View {
    @ObservedObject var chat: KroosChat
    var body: some View { NavigationStack { KroosChatView(chat: chat) } }
}
```

When your token provider returns a token for a different person, or none after sign-out, the next message starts a fresh conversation, so nobody sees someone else's chat. Call `chat.reset()` to clear the screen at once. The SDK sends `X-Kroos-App: ios:<bundle id>`, refreshes the token before it expires and retries once if Kroos rejects it. Set `chat.screen = "Billing"` as the person moves around your app so the chatbot knows where they are. Never put a secret key or the end-user signing secret in the app.

## Live data, confirmations and messages

Messages carry `cards` (tables of the person's own data from your context provider), `confirmations` (changes the assistant prepared through your [business tools](https://kroos.ai/developers/business-tools)), `face` (`"employee"` for staff answered by the employee assistant) and, for the business's messages, `isNotice`, `link` and `linkLabel`. `KroosChatView` shows them all, with Confirm and Cancel buttons and a "Stop these messages" link, and checks for new messages when it opens and every minute while it's open. With your own UI:

```swift
await chat.decide(confirmation, confirm: true)   // nothing changes until the person confirms
let arrived = await chat.checkInbox()            // the business's messages to this person, each delivered once
await chat.setNotices(false)                     // the person turned them off
```
