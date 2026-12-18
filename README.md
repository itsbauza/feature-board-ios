# FeatureBoard for iOS

A SwiftUI screen for a [Feedbapp](https://feedbapp.beltech.es) feature request board: people read, post, vote and comment without leaving your app. The board is web content in a locked-down `WKWebView`; sessions stay in memory and last five minutes.

Requires iOS 16+.

## Install

In Xcode, **File → Add Package Dependencies**, enter `https://github.com/itsbauza/feature-board-ios`, and add the `FeatureBoard` product. Or in `Package.swift`:

```swift
.package(url: "https://github.com/itsbauza/feature-board-ios", from: "1.0.0")
```

## Apps with an App Store subscription: no backend needed

Turn on **App Store subscriptions** in your board's settings (bundle ID and your app's Apple ID from App Store Connect). The SDK sends the subscription StoreKit 2 has verified on the device; the board checks Apple's signature, the product and the expiry, then issues the session.

```swift
import FeatureBoard

FeatureBoardView(
    url: URL(string: "https://feedbapp.beltech.es/board/my-app")!,
    appStoreProductIDs: nil, // or only some of your subscriptions
    contactSupport: ("Email support", { openURL(supportMailto) })
)
.navigationTitle("Feature requests")
```

Anyone can read the board. Without an active subscription, or when a session can't be had, the board stays readable and a notice explains that posting is for members, with **Try again** and your `contactSupport` action. If the board itself can't load (offline), a full screen offers the same two actions.

## App Store guideline 1.2

Apple asks apps that show what users write to filter it, let people report and block, act on reports within 24 hours, have people agree to zero-tolerance terms, and give a way to reach you. The board handles the first four (keep **Review before publishing** on in the board's settings). Pass `contactSupport` and the board shows **Contact us** at its foot, which runs your action.

When someone deletes their account in your app, remove what they did on the board too:

```swift
try? await AppStoreSessions(board: boardURL, productIDs: nil).deleteMyContent()
```

Or keep their feedback, with nothing that ties it to them: `anonymizeMyContent()` moves their requests, comments and votes to a new identity with no name and removes their blocks.

Both sign in with their active subscription; without one they throw `noSubscription`.

## Apps with their own backend

Your backend authenticates the user, checks their entitlement and exchanges the board's server API key for a session (`POST /api/v1/boards/<id>/sessions`). Never ship that key in the app; pass a provider that calls your backend instead:

```swift
FeatureBoardView(url: boardURL, contactSupport: support) {
    try await myBackend.featureBoardToken()
}
.id(accountID) // a new account discards the previous session
```

The provider runs when the board first needs a session and whenever it asks for a fresh one.

## Match your app's look

Pass an appearance and the board uses your colors (asset-catalog colors resolve for light and dark), corner radius and font before it draws:

```swift
FeatureBoardView(
    url: boardURL,
    appStoreProductIDs: nil,
    appearance: FeatureBoardAppearance(
        background: .clear, // show your own background behind the board
        surface: Color("Card"), field: Color("Field"),
        text: .primary, secondaryText: .secondary, separator: Color("Line"),
        accent: .blue, onAccent: .white, accentEdge: Color("BlueEdge"),
        cornerRadius: 16, roundedFont: true
    ),
    contactSupport: support,
    onCanGoBackChange: { boardCanGoBack = $0 }
)
.background { MyBackground() }
.navigationBarBackButtonHidden(boardCanGoBack)
```

`onCanGoBackChange` reports when the board shows a request or the new-request form, which have their own back button; hiding yours meanwhile keeps a single back button on screen.

## Support chat on your paywall and profile

If you created a [support chat](../../docs/chat.md), the same package shows it. Set it once at launch, then add the buttons:

```swift
SupportChat.shared = SupportChat(url: URL(string: "https://feedbapp.beltech.es/chat/my-app")!, appearance: myAppearance)

SupportChatButton(style: .icon, source: "paywall")   // next to the paywall's ✕
SupportChatButton("Support", source: "profile")      // top corner of the profile
```

Each opens the chat in a sheet, drawn in SwiftUI: your team's photos and greeting on top, the title as a floating pill and a ✕. For Superwall or RevenueCat paywalls, call `SupportChat.present(source: "paywall")` from their custom-action callback. Pass `tokenProvider` to identify signed-in users with a visitor token from your backend; without it people write anonymously and find their conversation again next time.

Anonymous people who write are asked for their email, so your reply reaches them after they leave; apps with `onNotificationsAllowed` offer notifications instead. A conversation someone started in an earlier, web-based version of the chat carries on.

### Chat and Feedback in one sheet

Pass your board as `feedback` and the sheet opens on a start screen: your team's photos and greeting, then two buttons, **Chat** and **Feedback**. Each opens with a back button to the start screen.

```swift
SupportChat.shared = SupportChat(
    url: URL(string: "https://feedbapp.beltech.es/chat/my-app")!,
    feedback: SupportFeedback(url: URL(string: "https://feedbapp.beltech.es/board/my-app")!, appStoreProductIDs: ["pro.yearly"])
)
```

`SupportFeedback(url:tokenProvider:)` takes a board token from your backend instead, like `FeatureBoardView`. Without `feedback`, the sheet opens the chat directly.

Feedback is the board drawn in SwiftUI: requests with their vote counts and status, finished ones under **Done**, search and a sort menu, and a **Suggest an improvement** field at the bottom. Each request opens with its comments. Before someone's first post or comment, the sheet shows the community guidelines to agree to, and every post has a menu to report it or block its author, with **Unblock** in the board's menu, as App Store guideline 1.2 asks. People without a session from your app can read but not post or vote, and a note says why. It is in English, Spanish, German and Brazilian Portuguese.

The same screens work on a page of your own, without the sheet: push `FeedbackBoardView` inside your `NavigationStack`.

```swift
FeedbackBoardView(SupportFeedback(url: boardURL), appearance: myAppearance,
                  contactSupport: { openURL(supportMailto) }) {
    MyBackground()
}
.navigationTitle("Feature requests")
```

`FeatureBoardView` is the same board as a web page.

When the chat opens, the SDK tells your team whether the person has your app's notifications on, off or not asked yet. It reads the setting without showing a prompt, on your own chat screen too.

### New message count

`SupportChatButton` shows a red count of your team's messages the person hasn't seen. It is checked when the button appears and when the app comes to the front, and clears when the chat opens. On your own button, put a `SupportChatBadge`:

```swift
Button { showsChat = true } label: { SupportChatIcon() }
    .overlay(alignment: .topTrailing) { SupportChatBadge() }
```

Read `SupportChat.unread.count` to say it to VoiceOver or show it elsewhere, and call `SupportChat.unread.refresh()` when a reply's push arrives while the app is open, or after someone signs in or out.

For signed-in people, also pass `unreadProvider`: a call to your backend, which asks Feedbapp (`POST /api/v1/chats/<chatId>/unread`, see [the chat docs](../../docs/chat.md#a-bubble-on-your-support-button)). It isn't done with `tokenProvider`, which would add everyone who opens your app to your inbox.

```swift
SupportChat.shared = SupportChat(url: chatURL, tokenProvider: { try await myBackend.chatToken() },
                                 unreadProvider: { try await myBackend.chatUnread() })
```

### Your own chat screen

To draw the chat in your app's design (Liquid Glass, your bubbles, your words), use `SupportChatSession`: the same conversation, without a screen.

```swift
struct MyChat: View {
    @StateObject private var chat = SupportChatSession(source: "profile")
    @State private var draft = ""

    var body: some View {
        ScrollView { ForEach(chat.messages) { Text($0.body) } }
            .safeAreaInset(edge: .bottom) {
                TextField("Write a message…", text: $draft)
                    .onSubmit { let text = draft; draft = ""; Task { await chat.send(text) } }
            }
            .task { await chat.run() }   // loads, then looks for replies every few seconds
    }
}
```

`SupportChatView` is built on it; this is for a design of your own. `phase` says when it's loading or couldn't open (`reload()` tries again); each message has its `sender`, `authorName`, `createdAt` and `delivery` (`sending`, `sent`, or `failed` for `retry(_:)`); `problem` says why one wasn't sent. `photoURLs` are the team's photos from the dashboard, for the top of your screen. `isRead` turns true on the person's messages once your team has read them, for ticks like WhatsApp's; a `sent` one is already in your inbox. In return, your team sees what the person has read: messages count as read while `run()` is running and the app is in front, so call it only from the chat's own screen. With `onNotificationsAllowed` set, `offersNotifications` turns true after the first message: call `turnOnNotifications()` or `declineNotifications()`. Without it, `asksForEmail` turns true after an anonymous person's first message: call `saveEmail(_:)` or `declineEmail()`. An anonymous visitor's token stays in the Keychain, so the conversation comes back next time. For a tapped reply notification, `SupportChat.present { MyChat() }` shows your screen over whatever is open.

### Offers and reviews

Your team can send a card with a message: **View offer** (an offer your app shows, by an ID set up in the dashboard) or **Rate on the App Store**. Pass `onOffer` to show the offer: present your paywall for that ID. The chat stays open underneath.

```swift
SupportChat.shared = SupportChat(url: chatURL, tokenProvider: tokenProvider, onOffer: { offerId in
    Superwall.shared.register(placement: offerId)
})
```

The chat sheet draws the cards and handles both buttons: the review button opens the App Store. Without `onOffer`, "View offer" says to open the app.

On your own screen, `message.card` is `.offer(id:title:)` or `.review(url:)`. Put `SupportChatCardButton` inside the bubble, under the text. It opens the App Store or calls `onOffer`, and records the tap with `opened(_:)`, so the team sees it as opened. When `message.isCardOnly`, the team sent the card without text: show the button alone, with an offer's `title` above it. Pass `label` for your own words, `isBusy` while an offer is being bought, `onOpen` to count taps, and `onOffer` to handle this button's offers in place of `SupportChat.shared.onOffer`.

```swift
VStack(alignment: .leading, spacing: 12) {
    if !message.isCardOnly { Text(message.body) }
    else if case .offer(_, let title)? = message.card { Text(title) }
    if message.card != nil { SupportChatCardButton(message, session: chat) }
}
.padding(16)
.background(.quaternary, in: .rect(cornerRadius: 24))
```

## Notes

- Present it inside your own navigation or sheet; keep the normal safe area and keyboard layout.
- Only the board's own origin can load or talk to the bridge; other links, frames and windows are blocked.
- For a simulator against a local board, pass `allowLocalhostHTTP: true` (loopback hosts only).

## License

MIT
