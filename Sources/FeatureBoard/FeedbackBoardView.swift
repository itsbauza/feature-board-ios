import SwiftUI

/// The feedback board drawn in SwiftUI, on a screen of your own: push it inside your `NavigationStack`, with your
/// title. Requests and the new-request form push onto the same stack, so the back button and swipe are the system's.
/// `FeatureBoardView` is the same board as a web page.
@MainActor
public struct FeedbackBoardView<Background: View>: View {
    private let palette: SupportPalette
    private let contactSupport: (() -> Void)?
    private let background: Background
    @StateObject private var board: FeedbackBoardSession
    @State private var pushed: SupportSheet.Route?

    /// - Parameters:
    ///   - feedback: The board and how people sign in to vote and post.
    ///   - appearance: Your colors and font; nil follows the system. Give a solid `background` color, since the
    ///     bottom bar fades into it, and draw anything richer (a gradient) with `background:`.
    ///   - contactSupport: "Write to us", on the board and when it can't load. nil hides it.
    ///   - background: Drawn behind the board and the screens it pushes.
    public init(
        _ feedback: SupportFeedback,
        appearance: FeatureBoardAppearance? = nil,
        contactSupport: (() -> Void)? = nil,
        @ViewBuilder background: () -> Background
    ) {
        palette = SupportPalette(appearance, chatAccent: nil)
        self.contactSupport = contactSupport
        self.background = background()
        _board = StateObject(wrappedValue: FeedbackBoardSession(feedback: feedback))
    }

    public var body: some View {
        FeedbackBoardScreen(board: board, palette: palette, canContact: contactSupport != nil) { route in
            if route == .chat { contactSupport?() } else { pushed = route }
        }
        .feedbackScreen(board: board, palette: palette, background: background, pushed: $pushed)
    }
}

extension FeedbackBoardView where Background == Color {
    /// The board on the appearance's background color.
    public init(_ feedback: SupportFeedback, appearance: FeatureBoardAppearance? = nil, contactSupport: (() -> Void)? = nil) {
        self.init(feedback, appearance: appearance, contactSupport: contactSupport) {
            appearance?.background ?? Color(uiColor: .systemBackground)
        }
    }
}

/// A request or the new-request form pushed from the board, and whatever it opens in turn.
@MainActor
private struct FeedbackPushedScreen<Background: View>: View {
    @ObservedObject var board: FeedbackBoardSession
    let palette: SupportPalette
    let background: Background
    /// A sent request takes the form's place, so back returns to the board.
    @State var route: SupportSheet.Route
    @State private var pushed: SupportSheet.Route?

    var body: some View {
        Group {
            switch route {
            case .request(let id):
                FeedbackRequestScreen(board: board, palette: palette, id: id)
                    .navigationTitle(Text("Request", bundle: .module))
            case .newRequest(let title):
                FeedbackNewRequestScreen(board: board, palette: palette, initialTitle: title,
                                         open: { pushed = .request($0) },
                                         created: { route = .request($0) })
                    .navigationTitle(Text("New request", bundle: .module))
            case .chat, .feedback:
                EmptyView() // Never pushed: the board itself handles them.
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .feedbackScreen(board: board, palette: palette, background: background, pushed: $pushed)
    }
}

private extension View {
    /// What every screen of the board has: the app's background and font, the next screen, and the guidelines.
    @MainActor func feedbackScreen<Background: View>(
        board: FeedbackBoardSession, palette: SupportPalette, background: Background, pushed: Binding<SupportSheet.Route?>
    ) -> some View {
        self
            .background { background.ignoresSafeArea() }
            .tint(palette.text)
            .supportFontDesign(rounded: palette.roundedFont)
            .navigationDestination(isPresented: Binding(get: { pushed.wrappedValue != nil },
                                                        set: { if !$0 { pushed.wrappedValue = nil } })) {
                if let route = pushed.wrappedValue {
                    FeedbackPushedScreen(board: board, palette: palette, background: background, route: route)
                }
            }
            // Only the screen on top asks: a sheet from a covered one might never appear.
            .modifier(FeedbackTerms(board: board, palette: palette, onTop: pushed.wrappedValue == nil))
    }
}

/// App Store guideline 1.2: the community guidelines, agreed to before someone's first post or comment is shared.
private struct FeedbackTerms: ViewModifier {
    @ObservedObject var board: FeedbackBoardSession
    let palette: SupportPalette
    let onTop: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { onTop && board.asksForTerms }, set: { if !$0 { board.asksForTerms = false } }),
                      onDismiss: board.declineTerms) {
            FeedbackGuidelines(reviewed: board.reviewsPosts, palette: palette, accept: { try await board.acceptTerms() },
                               close: board.declineTerms)
        }
    }
}
