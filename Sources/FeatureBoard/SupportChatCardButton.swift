import SwiftUI

/// The button for a team message's card (`SupportChatSession.Message.card`), drawn like the chat's own: a capsule in
/// your accent color with an icon, its label in the middle, and a chevron (an offer) or an arrow (the App Store opens).
///
/// Put it inside the message's bubble, under the text. When `message.isCardOnly` the team sent the card without
/// text: show the button alone, and for an offer its `title` above it.
///
/// ```swift
/// VStack(alignment: .leading, spacing: 12) {
///     if !message.isCardOnly { Text(message.body) }
///     else if case .offer(_, let title)? = message.card { Text(title) }
///     SupportChatCardButton(message, session: chat)
/// }
/// ```
///
/// Tapping it opens the App Store's review page, or calls `onOffer` (by default `SupportChat.shared.onOffer`) with
/// the offer's ID, where your app shows that offer. It also tells the team it was opened (`session.opened(_:)`).
/// Pass `label` for your own words (and your translations), `isBusy` while the offer is being bought, and `onOpen` to
/// count taps.
@MainActor
public struct SupportChatCardButton: View {
    @Environment(\.openURL) private var openURL
    private let message: SupportChatSession.Message
    private let session: SupportChatSession?
    private let appearance: FeatureBoardAppearance?
    private let label: String?
    private let isBusy: Bool
    private let onOpen: (@MainActor () -> Void)?
    private let onOffer: (@MainActor (String) -> Void)?

    /// - Parameters:
    ///   - session: Records the tap for the team; nil records nothing.
    ///   - appearance: nil uses `SupportChat.shared`'s, then the system accent color.
    ///   - label: The button's words; nil says "View offer" or "Rate on the App Store".
    ///   - isBusy: Shows a spinner in place of the icon, and the button can't be tapped.
    ///   - onOpen: Runs on every tap, before the button acts (for your analytics).
    ///   - onOffer: Shows the offer with this ID; nil uses `SupportChat.shared.onOffer`.
    public init(
        _ message: SupportChatSession.Message,
        session: SupportChatSession?,
        appearance: FeatureBoardAppearance? = nil,
        label: String? = nil,
        isBusy: Bool = false,
        onOpen: (@MainActor () -> Void)? = nil,
        onOffer: (@MainActor (_ offerId: String) -> Void)? = nil
    ) {
        self.message = message
        self.session = session
        self.appearance = appearance
        self.label = label
        self.isBusy = isBusy
        self.onOpen = onOpen
        self.onOffer = onOffer
    }

    public var body: some View {
        if let card = message.card {
            let style = Self.style(for: card)
            let text = label ?? style.label
            let colors = appearance ?? SupportChat.shared?.appearance
            Button { open(card) } label: {
                HStack(spacing: 8) {
                    Group {
                        if isBusy { ProgressView().tint(colors?.onAccent ?? .white) } else { Image(systemName: style.icon) }
                    }
                    .frame(width: 22)
                    Spacer(minLength: 0)
                    Text(text).lineLimit(1).minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                    Image(systemName: style.trailing)
                        .font(.subheadline.weight(.semibold))
                        .opacity(0.8)
                        .frame(width: 22)
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(colors?.onAccent ?? .white)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(Capsule().fill(colors?.accent ?? .accentColor))
                .contentShape(Capsule())
            }
            .buttonStyle(Pressable())
            .disabled(isBusy)
            .accessibilityLabel(text)
            .accessibilityHint(card.isOffer ? "Shows the offer" : "Opens the App Store")
        }
    }

    static func style(for card: SupportChatSession.Message.Card) -> (icon: String, label: String, trailing: String) {
        switch card {
        case .offer: ("gift.fill", "View offer", "chevron.right")
        case .review: ("star.fill", "Rate on the App Store", "arrow.up.right")
        }
    }

    private func open(_ card: SupportChatSession.Message.Card) {
        onOpen?()
        switch card {
        case .offer(let id, _): (onOffer ?? SupportChat.shared?.onOffer)?(id)
        case .review(let url): openURL(url)
        }
        if let session { Task { await session.opened(message) } }
    }

    private struct Pressable: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

private extension SupportChatSession.Message.Card {
    var isOffer: Bool { if case .offer = self { true } else { false } }
}
