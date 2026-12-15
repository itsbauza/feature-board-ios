import SwiftUI
import UIKit
import UserNotifications

/// Your support chat: its link, its look and, optionally, who is writing. Set `SupportChat.shared` once
/// at launch, then put a `SupportChatButton` on your paywall, profile or settings.
public struct SupportChat {
    /// The chat link from the dashboard, `https://<your-origin>/chat/<chatId>`, without a query.
    public var url: URL
    /// Your app's colors for the chat sheet and the buttons; nil keeps the chat's own theme.
    public var appearance: FeatureBoardAppearance?
    public var allowLocalhostHTTP: Bool
    /// Returns a visitor token (`rf_cv_…`) from YOUR backend for a signed-in user, so you know who
    /// is writing. nil: people write anonymously and the chat offers to keep their email.
    public var tokenProvider: (@MainActor () async throws -> String)?
    /// For the count on a signed-in user's support button: returns how many team messages they haven't seen, from YOUR
    /// backend (`POST /api/v1/chats/<chatId>/unread` with the user's ID). It is its own call because asking
    /// `tokenProvider` would add everyone who opens your app to the inbox. nil: only this device's anonymous
    /// conversation is counted.
    public var unreadProvider: (@MainActor () async throws -> Int)?
    /// Set when your app sends chat replies as push notifications. The chat then never asks for an
    /// email: after the first message it offers "Turn on notifications" (only while iOS hasn't asked
    /// yet), requests permission itself and calls this once people allow them. Register for remote
    /// notifications here and send the device token to your backend.
    public var onNotificationsAllowed: (@MainActor () async -> Void)?
    /// Shows one of your offers. The team sends offers from the dashboard by the IDs set up there; when someone taps
    /// "View offer" (in the chat sheet, or a `SupportChatCardButton`) this gets that ID: present your paywall for it.
    /// The chat stays open underneath. nil: the chat sheet says "Open the app to see this offer."
    public var onOffer: (@MainActor (_ offerId: String) -> Void)?
    /// Your feedback board. With one, the support sheet opens on a start screen with your team's photos and two
    /// buttons, Chat and Feedback; without, it opens the chat directly.
    public var feedback: SupportFeedback?

    public init(
        url: URL,
        appearance: FeatureBoardAppearance? = nil,
        allowLocalhostHTTP: Bool = false,
        tokenProvider: (@MainActor () async throws -> String)? = nil,
        unreadProvider: (@MainActor () async throws -> Int)? = nil,
        onNotificationsAllowed: (@MainActor () async -> Void)? = nil,
        onOffer: (@MainActor (_ offerId: String) -> Void)? = nil,
        feedback: SupportFeedback? = nil
    ) {
        self.url = url
        self.appearance = appearance
        self.allowLocalhostHTTP = allowLocalhostHTTP
        self.tokenProvider = tokenProvider
        self.unreadProvider = unreadProvider
        self.onNotificationsAllowed = onNotificationsAllowed
        self.onOffer = onOffer
        self.feedback = feedback
    }

    /// Used by every button and view that isn't given a chat of its own.
    @MainActor public static var shared: SupportChat?

    /// Presents the chat over whatever is on screen: for paywalls you don't draw yourself (Superwall,
    /// RevenueCat), call it from their custom-action callback.
    /// - Parameter source: Where people wrote from (`paywall`, `profile`), shown in the dashboard and webhooks.
    /// Does nothing while a chat is already on screen (a reply's notification tapped mid-conversation).
    @MainActor public static func present(source: String? = nil, chat: SupportChat? = nil, from presenter: UIViewController? = nil) {
        guard visibleChats == 0, let top = presenter ?? topViewController() else { return }
        let closer = Closer()
        let host = UIHostingController(rootView: SupportChatView(chat, source: source, onClose: { closer.controller?.dismiss(animated: true) }))
        closer.controller = host
        top.present(host, animated: true)
    }

    /// Presents your own chat screen (built on `SupportChatSession`) over whatever is on screen, as a sheet: for a
    /// tapped reply notification. Its `dismiss` closes it. Does nothing while a chat is already on screen.
    @MainActor public static func present<Content: View>(from presenter: UIViewController? = nil, @ViewBuilder content: () -> Content) {
        guard visibleChats == 0, let top = presenter ?? topViewController() else { return }
        top.present(UIHostingController(rootView: content()), animated: true)
    }

    @MainActor private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    @MainActor private final class Closer { weak var controller: UIViewController? }

    /// How many `SupportChatView`s and running `SupportChatSession`s are on screen, however they were presented.
    @MainActor static var visibleChats = 0

    /// What iOS says now; reading it never shows a prompt.
    static func notificationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// What the chat page accepts as `?source=`; anything else is left out.
    static func validSource(_ source: String?) -> String? {
        guard let source, (1...64).contains(source.count),
              source.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || "_.:/-".unicodeScalars.contains($0) })
        else { return nil }
        return source
    }
}

/// The feedback board the support sheet offers next to the chat: its link, and how people sign in to vote and post.
public struct SupportFeedback {
    /// The board link from the dashboard, `https://<your-origin>/b/<boardId>` or your own domain's.
    public var url: URL
    let tokenProvider: @MainActor () async throws -> String

    /// - Parameter tokenProvider: Returns a short-lived board token from YOUR backend, as for `FeatureBoardView`.
    public init(url: URL, tokenProvider: @escaping @MainActor () async throws -> String) {
        self.url = url
        self.tokenProvider = tokenProvider
    }

    /// For apps without a backend: people sign in with their App Store subscription, as for `FeatureBoardView`.
    public init(url: URL, appStoreProductIDs productIDs: Set<String>? = nil) {
        let sessions = AppStoreSessions(board: url, productIDs: productIDs)
        self.init(url: url) { try await sessions.token() }
    }
}

extension UNAuthorizationStatus {
    /// How the team sees it, in the chat API's words. Quiet (provisional) notifications count as on.
    var reported: String? {
        switch self {
        case .authorized, .provisional, .ephemeral: "on"
        case .denied: "off"
        case .notDetermined: "not_asked"
        @unknown default: nil
        }
    }
}

/// The support sheet, in SwiftUI: with a `feedback` board, a start screen with your team's photos and two buttons,
/// Chat and Feedback; without one, the chat. The title floats as a pill, with a ✕ that closes the sheet.
@MainActor
public struct SupportChatView: View {
    @Environment(\.dismiss) private var dismiss
    private let chat: SupportChat?
    private let source: String?
    private let onClose: (() -> Void)?

    /// - Parameters:
    ///   - chat: nil uses `SupportChat.shared`.
    ///   - source: Where people wrote from (`paywall`, `profile`), shown in the dashboard and webhooks.
    ///   - onClose: What the ✕ does; by default it dismisses the sheet.
    public init(_ chat: SupportChat? = nil, source: String? = nil, onClose: (() -> Void)? = nil) {
        self.chat = chat
        self.source = source
        self.onClose = onClose
    }

    public var body: some View {
        if let chat = chat ?? SupportChat.shared {
            SupportSheet(chat: chat, source: source, close: close)
                .onAppear { SupportChat.visibleChats += 1 }
                .onDisappear { SupportChat.visibleChats -= 1 }
        } else {
            Text("Set SupportChat.shared before showing the support chat.").padding()
        }
    }

    private func close() { if let onClose { onClose() } else { dismiss() } }
}

/// Opens the support chat in a sheet.
///
/// - `.icon`: the bare mark, for a paywall's top bar next to its ✕.
/// - `.label`: a "Support" capsule, for the corner of a profile or settings screen.
@MainActor
public struct SupportChatButton: View {
    public enum Style { case icon, label }

    private let title: LocalizedStringKey
    private let style: Style
    private let source: String?
    private let chat: SupportChat?
    @State private var isPresented = false
    @ObservedObject private var unread = SupportChat.unread

    public init(_ title: LocalizedStringKey = "Support", style: Style = .label, source: String? = nil, chat: SupportChat? = nil) {
        self.title = title
        self.style = style
        self.source = source
        self.chat = chat
    }

    public var body: some View {
        let appearance = (chat ?? SupportChat.shared)?.appearance
        Button { isPresented = true } label: {
            switch style {
            case .icon:
                SupportChatIcon(size: 26)
                    .overlay(alignment: .topTrailing) { badge.offset(x: 9, y: -7) }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            case .label:
                HStack(spacing: 8) {
                    SupportChatIcon(size: 22)
                    Text(title).font(.body.weight(.medium))
                }
                .padding(.leading, 14)
                .padding(.trailing, 18)
                .frame(minHeight: 44)
                .background(Capsule().fill(appearance?.surface ?? Color(uiColor: .secondarySystemGroupedBackground)))
                .overlay(Capsule().strokeBorder(appearance?.separator ?? Color(uiColor: .separator), lineWidth: 1))
                .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
                .overlay(alignment: .topTrailing) { badge.offset(x: 2, y: -5) }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(appearance?.text ?? .primary)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: chat != nil || unread.count == 0 ? "" : unread.count == 1 ? "1 new message" : "\(unread.count) new messages"))
        .accessibilityIdentifier("supportChat.button")
        .supportChat(isPresented: $isPresented, source: source, chat: chat)
    }

    /// The count is `SupportChat.shared`'s, so a button for another chat shows none.
    @ViewBuilder private var badge: some View { if chat == nil { SupportChatBadge() } }
}

public extension View {
    /// Presents the support chat in a sheet, for your own button.
    func supportChat(isPresented: Binding<Bool>, source: String? = nil, chat: SupportChat? = nil) -> some View {
        sheet(isPresented: isPresented) { SupportChatView(chat, source: source) }
    }
}

/// A person in a speech bubble, the mark the chat itself shows. Takes the foreground color.
public struct SupportChatIcon: View {
    private let size: CGFloat
    public init(size: CGFloat = 24) { self.size = size }
    public var body: some View {
        SupportGlyph()
            .stroke(style: StrokeStyle(lineWidth: size * 1.7 / 24, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Drawn on a 24-point grid, like the web chat's icon.
private struct SupportGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        path.move(to: point(12, 3.5))
        path.addArc(tangent1End: point(21, 3.5), tangent2End: point(21, 17.5), radius: 2.5)
        path.addArc(tangent1End: point(21, 17.5), tangent2End: point(3, 17.5), radius: 2.5)
        path.addLine(to: point(13.2, 17.5))
        path.addLine(to: point(9, 21))
        path.addLine(to: point(9, 17.5))
        path.addArc(tangent1End: point(3, 17.5), tangent2End: point(3, 3.5), radius: 2.5)
        path.addArc(tangent1End: point(3, 3.5), tangent2End: point(21, 3.5), radius: 2.5)
        path.closeSubpath()
        path.addEllipse(in: CGRect(x: 9.7, y: 6.3, width: 4.6, height: 4.6))
        path.move(to: point(8.2, 14.6))
        path.addCurve(to: point(12, 12), control1: point(8.8, 12.9), control2: point(10.2, 12))
        path.addCurve(to: point(15.8, 14.6), control1: point(13.8, 12), control2: point(15.2, 12.9))
        let scale = min(rect.width, rect.height) / 24
        return path.applying(CGAffineTransform(translationX: rect.midX - 12 * scale, y: rect.midY - 12 * scale).scaledBy(x: scale, y: scale))
    }
}
