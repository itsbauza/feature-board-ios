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

    public init(
        url: URL,
        appearance: FeatureBoardAppearance? = nil,
        allowLocalhostHTTP: Bool = false,
        tokenProvider: (@MainActor () async throws -> String)? = nil,
        unreadProvider: (@MainActor () async throws -> Int)? = nil,
        onNotificationsAllowed: (@MainActor () async -> Void)? = nil,
        onOffer: (@MainActor (_ offerId: String) -> Void)? = nil
    ) {
        self.url = url
        self.appearance = appearance
        self.allowLocalhostHTTP = allowLocalhostHTTP
        self.tokenProvider = tokenProvider
        self.unreadProvider = unreadProvider
        self.onNotificationsAllowed = onNotificationsAllowed
        self.onOffer = onOffer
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

/// The support chat as a full screen with a ✕, for a sheet or a navigation destination.
@MainActor
public struct SupportChatView: View {
    @Environment(\.dismiss) private var dismiss
    private let chat: SupportChat?
    private let source: String?
    private let onClose: (() -> Void)?
    @State private var isLoading = true
    @State private var failed = false
    @State private var retryID = UUID()
    /// Read from iOS without asking for anything; the page needs it before it loads.
    @State private var notificationStatus: UNAuthorizationStatus?

    /// - Parameters:
    ///   - chat: nil uses `SupportChat.shared`.
    ///   - onClose: What the ✕ does; by default it dismisses the sheet.
    public init(_ chat: SupportChat? = nil, source: String? = nil, onClose: (() -> Void)? = nil) {
        self.chat = chat
        self.source = source
        self.onClose = onClose
    }

    public var body: some View {
        if let chat = chat ?? SupportChat.shared {
            ZStack(alignment: .topLeading) {
                if notificationStatus == nil {
                    Color.clear.task { notificationStatus = await SupportChat.notificationStatus() }
                } else {
                    BoardWebView(
                        url: chat.url,
                        allowLocalhostHTTP: chat.allowLocalhostHTTP,
                        appearanceJSON: chat.appearance?.json(),
                        tokenProvider: chat.tokenProvider,
                        onContactSupport: nil,
                        onLoading: { loading in
                            isLoading = loading
                            if !loading && !failed && isShared { SupportChat.unread.clear() }
                        },
                        onFailure: { failed = true; isLoading = false },
                        onCanGoBack: { _ in },
                        // Without a session the chat is simply anonymous.
                        onSignIn: { _ in },
                        query: SupportChat.validSource(source).map { [URLQueryItem(name: "source", value: $0)] } ?? [],
                        persistentStorage: true,
                        onClose: close,
                        notifications: chat.onNotificationsAllowed == nil ? nil : notificationStatus == .notDetermined ? "ask" : "off",
                        notificationStatus: notificationStatus?.reported,
                        onEnableNotifications: chat.onNotificationsAllowed.map { allowed in
                            { await Self.requestNotifications(then: allowed) }
                        },
                        onOpenOffer: chat.onOffer,
                        onAnonymousToken: { SupportChat.unread.keepWebToken($0, for: chat.url.lastPathComponent) }
                    )
                    .id(retryID)
                    .opacity(failed ? 0 : 1)
                }

                if isLoading && !failed {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if failed {
                    VStack(spacing: 16) {
                        Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                        Text("Couldn't open the chat").font(.headline)
                        Text("Check your connection, then try again.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(chat.appearance?.secondaryText ?? .secondary)
                        Button("Try again") { failed = false; isLoading = true; retryID = UUID() }
                            .buttonStyle(.borderedProminent)
                            .tint(chat.appearance?.accent)
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                // The page draws its own ✕ once it has loaded; until then (or if it can't), this one.
                if isLoading || failed { closeButton(chat.appearance) }
            }
            .foregroundStyle(chat.appearance?.text ?? .primary)
            .background((chat.appearance?.background ?? Color(uiColor: .systemBackground)).ignoresSafeArea())
            .onAppear { SupportChat.visibleChats += 1 }
            .onDisappear { SupportChat.visibleChats -= 1 }
        } else {
            Text("Set SupportChat.shared before showing the support chat.").padding()
        }
    }

    /// The count belongs to `SupportChat.shared`; another chat doesn't clear it.
    private var isShared: Bool { chat == nil || chat?.url == SupportChat.shared?.url }

    private func close() { if let onClose { onClose() } else { dismiss() } }

    private static func requestNotifications(then allowed: @MainActor () async -> Void) async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted { await allowed() }
        return granted
    }

    private func closeButton(_ appearance: FeatureBoardAppearance?) -> some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 46, height: 46)
                .background(Circle().fill(appearance?.surface ?? Color(uiColor: .secondarySystemBackground)))
                .overlay(Circle().strokeBorder(appearance?.separator ?? Color(uiColor: .separator), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close")
        .padding(.leading, 16)
        .padding(.top, 14)
    }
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
