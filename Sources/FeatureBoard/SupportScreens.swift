import SwiftUI

// The support sheet's screens, in SwiftUI: the start screen (with a feedback board), the chat, and what they share.

/// The colors every screen uses: the app's appearance, else the chat's color from the dashboard and the system's.
struct SupportPalette {
    var background: Color, surface: Color, text: Color, secondaryText: Color, separator: Color, accent: Color, onAccent: Color
    var roundedFont: Bool
    /// For views that take an appearance (the card button): the app's, or one in the chat's color.
    var appearance: FeatureBoardAppearance

    init(_ appearance: FeatureBoardAppearance?, chatAccent: Color?) {
        background = appearance?.background ?? Color(uiColor: .systemBackground)
        surface = appearance?.surface ?? Color(uiColor: .secondarySystemBackground)
        text = appearance?.text ?? Color(uiColor: .label)
        secondaryText = appearance?.secondaryText ?? Color(uiColor: .secondaryLabel)
        separator = appearance?.separator ?? Color(uiColor: .separator)
        accent = appearance?.accent ?? chatAccent ?? .accentColor
        onAccent = appearance?.onAccent ?? .white
        roundedFont = appearance?.roundedFont ?? false
        self.appearance = appearance ?? FeatureBoardAppearance(accent: chatAccent ?? .accentColor)
    }
}

/// The sheet: a navigation stack whose first screen is the start screen (with a board) or the chat.
@MainActor
struct SupportSheet: View {
    enum Route: Hashable { case chat, feedback, request(String), newRequest(String) }

    let chat: SupportChat
    let close: () -> Void
    @StateObject private var session: SupportChatSession
    @StateObject private var board: FeedbackBoardSession
    @State private var path: [Route] = []

    init(chat: SupportChat, source: String?, close: @escaping () -> Void) {
        self.chat = chat
        self.close = close
        _session = StateObject(wrappedValue: SupportChatSession(chat: chat, source: source))
        _board = StateObject(wrappedValue: FeedbackBoardSession(feedback: chat.feedback))
    }

    private var palette: SupportPalette { SupportPalette(chat.appearance, chatAccent: session.accentColor) }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if chat.feedback != nil {
                    SupportStartScreen(session: session, palette: palette, hasFeedback: true) { path.append($0) }
                        .supportChrome(title: session.name, palette: palette, close: close)
                        .navigationDestination(for: Route.self, destination: screen)
                } else {
                    SupportChatScreen(session: session, palette: palette)
                        .supportChrome(title: session.name, palette: palette, close: close)
                }
            }
        }
        .tint(palette.text)
        .supportFontDesign(rounded: palette.roundedFont)
        // App Store guideline 1.2: asked for before someone's first post or comment is shared.
        .sheet(isPresented: $board.asksForTerms, onDismiss: board.declineTerms) {
            FeedbackGuidelines(reviewed: board.reviewsPosts, palette: palette, accept: { try await board.acceptTerms() },
                               close: board.declineTerms)
        }
    }

    @ViewBuilder private func screen(_ route: Route) -> some View {
        switch route {
        case .chat:
            SupportChatScreen(session: session, palette: palette)
                .supportChrome(title: session.name, palette: palette, close: nil)
        case .feedback:
            FeedbackBoardScreen(board: board, palette: palette) { path.append($0) }
                .supportChrome(title: String(localized: "Feedback", bundle: .module), palette: palette, close: nil)
        case .request(let id):
            FeedbackRequestScreen(board: board, palette: palette, id: id)
                .supportChrome(title: String(localized: "Request", bundle: .module), palette: palette, close: nil)
        case .newRequest(let title):
            FeedbackNewRequestScreen(board: board, palette: palette, initialTitle: title,
                                     open: { path.append(.request($0)) },
                                     created: { id in
                                         if !path.isEmpty { path.removeLast() }
                                         path.append(.request(id))
                                     })
                .supportChrome(title: String(localized: "New request", bundle: .module), palette: palette, close: nil)
        }
    }
}

extension View {
    /// The title as a pill floating over the screen, a ✕ on the first screen (the system back button on the others),
    /// and no bar behind them, so the content scrolls under.
    func supportChrome(title: String, palette: SupportPalette, close: (() -> Void)?) -> some View {
        self
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) { SupportTitlePill(title: title, palette: palette) }
                if let close {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(action: close) { Image(systemName: "xmark").font(.body.weight(.semibold)) }
                            .supportRoundButton(palette)
                            .accessibilityLabel(Text("Close"))
                    }
                }
            }
            .background(palette.background.ignoresSafeArea())
    }

    @ViewBuilder func supportFontDesign(rounded: Bool) -> some View {
        if #available(iOS 16.1, *) { self.fontDesign(rounded ? .rounded : .default) } else { self }
    }

    /// iOS 26 draws toolbar buttons on glass itself; before that, a round surface like the web chat's.
    @ViewBuilder func supportRoundButton(_ palette: SupportPalette) -> some View {
        if #available(iOS 26, *) {
            self.foregroundStyle(palette.text)
        } else {
            self.foregroundStyle(palette.text)
                .frame(width: 40, height: 40)
                .background(Circle().fill(palette.surface))
                .overlay(Circle().strokeBorder(palette.separator, lineWidth: 1))
        }
    }

    /// Liquid Glass on iOS 26, a blurred material before.
    @ViewBuilder func supportGlass<S: Shape>(_ shape: S, palette: SupportPalette) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape).overlay(shape.stroke(palette.separator, lineWidth: 1))
        }
        #else
        self.background(.ultraThinMaterial, in: shape).overlay(shape.stroke(palette.separator, lineWidth: 1))
        #endif
    }
}

struct SupportTitlePill: View {
    let title: String
    let palette: SupportPalette

    var body: some View {
        Text(title.isEmpty ? " " : title)
            .font(.headline)
            .lineLimit(1)
            .foregroundStyle(palette.text)
            .padding(.horizontal, 18)
            .frame(minHeight: 40)
            .supportGlass(Capsule(), palette: palette)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The team's photos overlapping, then the greeting: with two lines or more, the first is a bold heading.
struct SupportIntro: View {
    let photos: [URL]
    let greeting: String
    let palette: SupportPalette
    var large = true

    var body: some View {
        let lines = greeting.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        let rest = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        VStack(spacing: large ? 12 : 8) {
            if photos.isEmpty {
                SupportChatIcon(size: large ? 32 : 26).foregroundStyle(palette.text)
            } else {
                HStack(spacing: large ? -12 : -10) {
                    ForEach(photos.prefix(4), id: \.self) { url in
                        AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { palette.surface }
                            .frame(width: large ? 56 : 40, height: large ? 56 : 40)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(palette.background, lineWidth: 3))
                    }
                }
                .padding(.bottom, large ? 4 : 0)
                .accessibilityHidden(true)
            }
            if rest.isEmpty {
                Text(greeting)
                    .font(large ? .body : .subheadline)
                    .foregroundStyle(palette.secondaryText)
            } else {
                Text(lines[0])
                    .font(large ? .title2.weight(.bold) : .headline)
                    .foregroundStyle(palette.text)
                    .accessibilityAddTraits(.isHeader)
                Text(rest)
                    .font(large ? .body : .subheadline)
                    .foregroundStyle(palette.secondaryText)
                    .padding(.top, -4)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
        .padding(.horizontal, 24)
    }
}

/// Loading, or the chat that couldn't open, for any screen that needs the chat.
struct SupportLoadState: View {
    @ObservedObject var session: SupportChatSession
    let palette: SupportPalette

    var body: some View {
        if session.phase == .failed {
            VStack(spacing: 16) {
                Image(systemName: "wifi.exclamationmark").font(.largeTitle).foregroundStyle(palette.text)
                Text("Couldn't open the chat").font(.headline).foregroundStyle(palette.text)
                Text("Check your connection, then try again.").multilineTextAlignment(.center).foregroundStyle(palette.secondaryText)
                Button("Try again") { Task { await session.reload() } }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Start screen

/// The team's photos and greeting in the middle, Chat and Feedback at the bottom.
@MainActor
struct SupportStartScreen: View {
    @ObservedObject var session: SupportChatSession
    let palette: SupportPalette
    let hasFeedback: Bool
    let open: (SupportSheet.Route) -> Void
    @ObservedObject private var unread = SupportChat.unread

    var body: some View {
        Group {
            if session.phase == .ready {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)
                    SupportIntro(photos: session.photoURLs, greeting: session.greeting, palette: palette)
                    Spacer(minLength: 24)
                    VStack(spacing: 12) {
                        Button { open(.chat) } label: {
                            Label { Text("Chat") } icon: { Image(systemName: "bubble.left") }
                                .overlay(alignment: .topTrailing) { SupportChatBadge().offset(x: 14, y: -10) }
                        }
                        .buttonStyle(SupportBigButtonStyle(fill: palette.accent, foreground: palette.onAccent))
                        .accessibilityIdentifier("support.chat")
                        if hasFeedback {
                            Button { open(.feedback) } label: {
                                Label { Text("Feedback") } icon: { Image(systemName: "lightbulb") }
                            }
                            .buttonStyle(SupportBigButtonStyle(fill: palette.surface, foreground: palette.text))
                            .accessibilityIdentifier("support.feedback")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                }
            } else {
                SupportLoadState(session: session, palette: palette)
            }
        }
        .task { if session.phase != .ready { await session.reload() } }
    }
}

struct SupportBigButtonStyle: ButtonStyle {
    let fill: Color
    let foreground: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title3.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(fill))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Chat

/// The conversation: the greeting on top (in the middle until the first message), the messages, and the composer.
@MainActor
struct SupportChatScreen: View {
    @ObservedObject var session: SupportChatSession
    let palette: SupportPalette
    @State private var draft = ""
    @State private var email = ""
    @State private var savingEmail = false
    @State private var emailProblem = false
    @FocusState private var composing: Bool

    var body: some View {
        Group {
            if session.phase == .ready || !session.messages.isEmpty {
                conversation
            } else {
                SupportLoadState(session: session, palette: palette)
            }
        }
        .task { await session.run() }
    }

    private var conversation: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if session.messages.isEmpty {
                            Spacer(minLength: 0)
                            SupportIntro(photos: session.photoURLs, greeting: session.greeting, palette: palette)
                            Spacer(minLength: 0)
                        } else {
                            SupportIntro(photos: session.photoURLs, greeting: session.greeting, palette: palette, large: false)
                                .padding(.top, 8)
                                .padding(.bottom, 6)
                            messages
                            prompts
                            if session.isClosed {
                                Text("This conversation was closed. Write again any time.")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.secondaryText)
                                    .multilineTextAlignment(.center)
                                    .padding(.top, 18)
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .frame(minHeight: geometry.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
                // After the first layout, so the questions under the messages are measured too.
                .onAppear { DispatchQueue.main.async { proxy.scrollTo("bottom", anchor: .bottom) } }
                .onChange(of: bottomKey) { _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                .onChange(of: composing) { focused in if focused { withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } } }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
    }

    /// Changes whenever something is added at the end: a message, or a question under them.
    private var bottomKey: String {
        "\(session.messages.count) \(session.asksForEmail) \(session.offersNotifications) \(session.savedEmail ?? "") \(session.notificationsTurnedOn)"
    }

    // MARK: Messages

    private var messages: some View {
        let list = session.messages
        return ForEach(Array(list.enumerated()), id: \.element.id) { index, message in
            let previous = index > 0 ? list[index - 1] : nil, next = index + 1 < list.count ? list[index + 1] : nil
            let newDay = previous.map { !Calendar.current.isDate($0.createdAt, inSameDayAs: message.createdAt) } ?? true
            let lastOfGroup = next.map { $0.sender != message.sender || $0.authorName != message.authorName || !Calendar.current.isDate($0.createdAt, inSameDayAs: message.createdAt) } ?? true
            VStack(alignment: message.isMine ? .trailing : .leading, spacing: 0) {
                if newDay {
                    Text(Self.day(message.createdAt))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 18)
                        .padding(.bottom, 8)
                }
                if !message.isMine, newDay || previous?.sender != message.sender || previous?.authorName != message.authorName {
                    (Text(message.authorName ?? session.name) + Text(message.sender == .bot ? " · Assistant" : "").foregroundColor(palette.secondaryText.opacity(0.8)))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .padding(.leading, 4)
                        .padding(.top, 12)
                        .padding(.bottom, 2)
                }
                bubble(message, lastOfGroup: lastOfGroup)
                    .padding(.top, 3)
                meta(message, lastOfGroup: lastOfGroup)
            }
            .frame(maxWidth: .infinity, alignment: message.isMine ? .trailing : .leading)
        }
    }

    @ViewBuilder private func bubble(_ message: SupportChatSession.Message, lastOfGroup: Bool) -> some View {
        let shape = BubbleShape(mine: message.isMine, tail: lastOfGroup)
        HStack(spacing: 0) {
            if message.isMine { Spacer(minLength: 56) }
            Group {
                if !message.isMine, message.card != nil {
                    VStack(alignment: .leading, spacing: 12) {
                        if !message.isCardOnly { Text(message.body) }
                        else if case .offer(_, let title)? = message.card { Text(title) }
                        SupportChatCardButton(message, session: session, appearance: palette.appearance)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                } else {
                    Text(message.body)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                }
            }
            .font(.body)
            .foregroundStyle(message.isMine ? palette.onAccent : palette.text)
            .background(shape.fill(message.isMine ? palette.accent : palette.surface))
            .overlay { if !message.isMine { shape.stroke(palette.separator, lineWidth: 1) } }
            .opacity(message.delivery == .sending ? 0.65 : message.delivery == .failed ? 0.5 : 1)
            .textSelection(.enabled)
            if !message.isMine { Spacer(minLength: 56) }
        }
    }

    @ViewBuilder private func meta(_ message: SupportChatSession.Message, lastOfGroup: Bool) -> some View {
        if message.delivery == .failed {
            Button { Task { await session.retry(message) } } label: {
                Text("Not sent · Tap to retry").font(.caption.weight(.semibold)).foregroundStyle(.red)
            }
            .padding(.horizontal, 4)
            .padding(.top, 3)
            .padding(.bottom, 8)
        } else if lastOfGroup {
            HStack(spacing: 4) {
                Text(message.delivery == .sending ? String(localized: "Sending…") : message.createdAt.formatted(date: .omitted, time: .shortened))
                if message.isMine, message.delivery == .sent {
                    Ticks().stroke(message.isRead ? Color.blue : palette.secondaryText, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 10)
                        .accessibilityLabel(Text(message.isRead ? "Read" : "Delivered"))
                }
            }
            .font(.caption2)
            .foregroundStyle(palette.secondaryText)
            .padding(.horizontal, 4)
            .padding(.top, 3)
            .padding(.bottom, 8)
        }
    }

    // MARK: Questions after the first message

    @ViewBuilder private var prompts: some View {
        if session.notificationsTurnedOn {
            promptCard { Text("Notifications are on. We'll let you know when we reply.") }
        } else if session.offersNotifications {
            promptCard {
                (Text("Get a notification when we reply? ").bold().foregroundColor(palette.text) + Text("So you don't have to keep the chat open."))
                Button { Task { await session.turnOnNotifications() } } label: {
                    Text("Turn on notifications").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 42)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .foregroundStyle(palette.onAccent)
                Button("Not now") { session.declineNotifications() }.font(.footnote).foregroundStyle(palette.secondaryText)
            }
        }
        if let saved = session.savedEmail {
            promptCard { Text("Thanks! We'll also reply to \(saved).") }
        } else if session.asksForEmail {
            promptCard {
                (Text("Get our reply by email too? ").bold().foregroundColor(palette.text) + Text("In case you leave before we answer."))
                HStack(spacing: 8) {
                    TextField(String(localized: "you@example.com"), text: $email)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(saveEmail)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .tertiarySystemFill)))
                    Button(action: saveEmail) {
                        if savingEmail { ProgressView() } else { Text("Save").fontWeight(.semibold) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
                    .disabled(savingEmail || email.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if emailProblem { Text("Enter a valid email address.").font(.footnote).foregroundStyle(.red) }
                Button("No thanks") { session.declineEmail() }.font(.footnote).foregroundStyle(palette.secondaryText)
            }
        }
    }

    private func saveEmail() {
        guard !savingEmail else { return }
        savingEmail = true
        emailProblem = false
        Task {
            if !(await session.saveEmail(email)) { emailProblem = session.problem == .rejected }
            savingEmail = false
        }
    }

    private func promptCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .font(.subheadline)
            .foregroundStyle(palette.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(palette.separator, lineWidth: 1))
            .padding(.top, 14)
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 8) {
            if let problem = session.problem, !session.asksForEmail || !emailProblem {
                Text(Self.words(for: problem)).font(.footnote).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .bottom, spacing: 10) {
                TextField(String(localized: "Write a message…"), text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($composing)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 13)
                    .background(Capsule().fill(palette.surface))
                    .overlay(Capsule().stroke(composing ? palette.accent : palette.separator, lineWidth: 1))
                    .accessibilityLabel(Text("Message"))
                let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.body.weight(.bold))
                        .frame(width: 48, height: 48)
                        .foregroundStyle(empty ? palette.text : palette.onAccent)
                        .background(Circle().fill(empty ? palette.surface : palette.accent))
                        .overlay(Circle().stroke(empty ? palette.separator : .clear, lineWidth: 1))
                }
                .disabled(empty)
                .accessibilityLabel(Text("Send message"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
        // Messages fade out behind the field instead of showing through it.
        .background(alignment: .top) {
            LinearGradient(stops: [.init(color: palette.background.opacity(0), location: 0), .init(color: palette.background, location: 0.3)],
                           startPoint: .top, endPoint: .bottom)
                .padding(.top, -16)
                .ignoresSafeArea()
        }
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        Task { await session.send(text) }
    }

    static func words(for problem: SupportChatSession.Problem) -> String {
        switch problem {
        case .tooFast: String(localized: "A little too fast. Please wait a moment.")
        case .connection: String(localized: "Check your connection and try again.")
        case .rejected: String(localized: "This message couldn't be sent.")
        }
    }

    static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return String(localized: "Today") }
        if calendar.isDateInYesterday(date) { return String(localized: "Yesterday") }
        return date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }
}

/// A message bubble: round, with a smaller corner on the bottom of the side it came from when it ends a group.
struct BubbleShape: Shape {
    let mine: Bool
    let tail: Bool

    func path(in rect: CGRect) -> Path {
        let big = min(19, rect.height / 2), small: CGFloat = tail ? 6 : big
        let bottomLeft = mine ? big : small, bottomRight = mine ? small : big
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + big, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - big, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: big)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRight))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: bottomRight)
        path.addLine(to: CGPoint(x: rect.minX + bottomLeft, y: rect.maxY))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: bottomLeft)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + big))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: big)
        path.closeSubpath()
        return path
    }
}

/// Two ticks, as the web chat draws them: in the team's inbox, then (blue) read.
struct Ticks: Shape {
    func path(in rect: CGRect) -> Path {
        let x = rect.width / 17, y = rect.height / 11
        func point(_ px: CGFloat, _ py: CGFloat) -> CGPoint { CGPoint(x: rect.minX + px * x, y: rect.minY + py * y) }
        var path = Path()
        path.move(to: point(1, 6)); path.addLine(to: point(4.2, 9.4)); path.addLine(to: point(11, 1.6))
        path.move(to: point(7.6, 8.6)); path.addLine(to: point(8.4, 9.4)); path.addLine(to: point(15.2, 1.6))
        return path
    }
}
