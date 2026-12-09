import SwiftUI
import WebKit
import XCTest
@testable import FeatureBoard

/// A link tap as WebKit reports it, for the chat web view's navigation policy.
private final class LinkTap: WKNavigationAction {
    private let tapped: URLRequest
    private let newWindow: Bool
    init(_ url: String, newWindow: Bool = true) { tapped = URLRequest(url: URL(string: url)!); self.newWindow = newWindow; super.init() }
    override var request: URLRequest { tapped }
    override var targetFrame: WKFrameInfo? { newWindow ? nil : super.targetFrame }
    override var navigationType: WKNavigationType { .linkActivated }
}

@MainActor
final class SupportChatCardButtonTests: XCTestCase {
    private func card(_ card: SupportChatSession.Message.Card, id: String = "m1", body: String = "", cardOnly: Bool = false) -> SupportChatSession.Message {
        var message = SupportChatSession.Message(id: id, sender: .team, authorName: "Andi", body: body, createdAt: Date(), delivery: .sent, card: card, openedAt: nil, seq: 1)
        message.isCardOnly = cardOnly
        return message
    }

    func testEachCardHasItsLabelAndIcons() {
        XCTAssert(SupportChatCardButton.style(for: .offer(id: "winback_50", title: "50% off")) == ("gift.fill", "View offer", "chevron.right"))
        XCTAssert(SupportChatCardButton.style(for: .review(url: URL(string: "https://apps.apple.com/app/id1")!)) == ("star.fill", "Rate on the App Store", "arrow.up.right"))
    }

    func testOnlyTheAppStoreLeavesTheChat() {
        let allowed = BoardWebView.Coordinator.isAppStoreLink
        XCTAssertTrue(allowed(URL(string: "https://apps.apple.com/app/id1234567890?action=write-review")!))
        for url in ["http://apps.apple.com/app/id1", "https://apps.apple.com.evil.example/app/id1", "https://user@apps.apple.com/app/id1",
                    "https://apps.apple.com:8443/app/id1", "https://example.com/apps.apple.com", "itms-apps://apps.apple.com/app/id1"] {
            XCTAssertFalse(allowed(URL(string: url)!), url)
        }
    }

    func testOfferIDsAreTheOnesTheDashboardAccepts() {
        let valid = BoardWebView.Coordinator.isOfferID
        XCTAssertTrue(valid("winback_50"))
        XCTAssertTrue(valid("annual.trial:v2-b"))
        for id in ["", "has space", "slash/es", String(repeating: "a", count: 65), "émoji"] { XCTAssertFalse(valid(id), id) }
    }

    func testTheReviewLinkOpensTheAppStoreInsteadOfANewWindow() {
        let web = BoardWebView(url: URL(string: "https://feedback.example.com/chat/daylight")!, allowLocalhostHTTP: false, appearanceJSON: nil, tokenProvider: nil,
                               onContactSupport: nil, onLoading: { _ in }, onFailure: {}, onCanGoBack: { _ in }, onSignIn: { _ in })
        let coordinator = BoardWebView.Coordinator(parent: web)
        var opened: [URL] = []
        let original = BoardWebView.Coordinator.openExternally
        BoardWebView.Coordinator.openExternally = { opened.append($0) }
        defer { BoardWebView.Coordinator.openExternally = original }
        func decide(_ action: WKNavigationAction) -> WKNavigationActionPolicy {
            var policy: WKNavigationActionPolicy?
            coordinator.webView(WKWebView(), decidePolicyFor: action) { policy = $0 }
            return policy!
        }
        XCTAssertEqual(decide(LinkTap("https://apps.apple.com/app/id1234567890?action=write-review")), .cancel)
        XCTAssertEqual(opened, [URL(string: "https://apps.apple.com/app/id1234567890?action=write-review")!])
        // Any other new window stays closed, and nothing else opens.
        XCTAssertEqual(decide(LinkTap("https://example.com/")), .cancel)
        XCTAssertEqual(opened.count, 1)
    }

    /// Draws both cards in a bubble, light and dark, for a look at them: set CARD_SNAPSHOT_DIR
    /// (`TEST_RUNNER_CARD_SNAPSHOT_DIR` with xcodebuild) to keep the pictures.
    func testRendersInsideABubble() throws {
        let messages = [card(.offer(id: "winback_50", title: "40% off yearly"), body: "yearly is 40% off rn, want it?"),
                        card(.review(url: URL(string: "https://apps.apple.com/app/id1")!), id: "m2", body: "anytime 🫶 if you're feeling it, a review helps us a ton"),
                        card(.review(url: URL(string: "https://apps.apple.com/app/id1")!), id: "m3", cardOnly: true)]
        let appearance = FeatureBoardAppearance(accent: Color(red: 0.33, green: 0.6, blue: 0.97))
        for scheme in [ColorScheme.light, .dark] {
            let view = VStack(alignment: .leading, spacing: 14) {
                ForEach(messages) { message in
                    VStack(alignment: .leading, spacing: 12) {
                        if !message.isCardOnly { Text(message.body).font(.title3) }
                        SupportChatCardButton(message, session: nil, appearance: appearance)
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 24).fill(Color(uiColor: .secondarySystemBackground)))
                }
            }
            .padding(20)
            .frame(width: 390)
            .background(Color(uiColor: .systemBackground))
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThan(image.size.height, 200)
            if let directory = ProcessInfo.processInfo.environment["CARD_SNAPSHOT_DIR"] {
                try image.pngData()!.write(to: URL(fileURLWithPath: directory).appendingPathComponent("support-chat-card-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }
}
