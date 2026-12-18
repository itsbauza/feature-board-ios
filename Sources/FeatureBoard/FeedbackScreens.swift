import SwiftUI

// The Feedback screens of the support sheet, in SwiftUI: the board, one request with its comments, a new request,
// and the community guidelines. App Store guideline 1.2: every post can be reported, its author blocked, everyone
// unblocked from the board's menu, and the guidelines are agreed to before anything someone writes is shared.

typealias BoardRequest = FeedbackBoardSession.Request

// MARK: - Board

@MainActor
struct FeedbackBoardScreen: View {
    @ObservedObject var board: FeedbackBoardSession
    let palette: SupportPalette
    /// False on a board shown by an app that gave no way to reach the team.
    var canContact = true
    let open: (SupportSheet.Route) -> Void
    @State private var search = ""
    @State private var draft = ""
    @State private var showsGuidelines = false
    @State private var problem: String?

    var body: some View {
        Group {
            switch board.phase {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                FeedbackFailure(title: String(localized: "Couldn't open feedback", bundle: .module), message: message, palette: palette,
                                contact: canContact ? { open(.chat) } : nil) {
                    Task { await board.load() }
                }
            case .ready:
                list
            }
        }
        .task { if board.phase != .ready { await board.load() } }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { menu }
        }
        .sheet(isPresented: $showsGuidelines) {
            FeedbackGuidelines(reviewed: board.reviewsPosts, palette: palette, accept: nil) { showsGuidelines = false }
        }
    }

    private var active: [BoardRequest] { board.listed.filter { !$0.isDone } }
    private var done: [BoardRequest] { board.listed.filter(\.isDone) }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                searchField.padding(.bottom, 4)
                if let error = board.listError {
                    FeedbackErrorNote(message: error, palette: palette) { Task { await board.reloadList() } }
                }
                if board.loadingList && board.listIDs.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40)
                } else if board.listIDs.isEmpty && board.listError == nil {
                    empty
                }
                ForEach(active) { row($0) }
                if !done.isEmpty {
                    Text("Done", bundle: .module)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                        .padding(.top, 14)
                        .padding(.leading, 4)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(done) { row($0) }
                }
                if board.cursor != nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .onAppear { Task { await board.loadMore() } }
                }
                footer
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .refreshable { await board.reloadList() }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) { suggestBar }
        .task(id: search) {
            guard (try? await Task.sleep(nanoseconds: 300_000_000)) != nil else { return }
            await board.search(search)
        }
    }

    private func row(_ request: BoardRequest) -> some View {
        FeedbackRow(request: request, palette: palette, voting: board.voting.contains(request.id),
                    vote: { vote(request) }, open: { open(.request(request.id)) })
    }

    private func vote(_ request: BoardRequest) {
        problem = nil
        Task {
            do { try await board.vote(request) } catch { problem = (error as? FeedbackBoardSession.BoardError ?? .connection).message }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.secondaryText)
            TextField(String(localized: "Search requests", bundle: .module), text: $search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .foregroundStyle(palette.text)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(palette.secondaryText) }
                    .accessibilityLabel(Text("Clear search", bundle: .module))
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(Capsule().fill(palette.surface))
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: board.query.isEmpty ? "lightbulb" : "magnifyingglass")
                .font(.title)
                .foregroundStyle(palette.accent)
                .padding(.bottom, 4)
            Text(board.query.isEmpty ? String(localized: "Great ideas start here", bundle: .module) : String(localized: "No requests found", bundle: .module))
                .font(.headline)
                .foregroundStyle(palette.text)
            Text(board.query.isEmpty ? String(localized: "What would make this app better for you? Be the first to share an idea.", bundle: .module)
                                     : String(localized: "Try a different search, or suggest it below.", bundle: .module))
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 24)
    }

    /// The guidelines, unblocking and a way to reach the team, at the end of the list as well as in the menu.
    private var footer: some View {
        HStack(spacing: 18) {
            Button(String(localized: "Community guidelines", bundle: .module)) { showsGuidelines = true }
            if board.blockedCount > 0 { Button(unblockLabel) { unblock() } }
            if canContact { Button(String(localized: "Write to us", bundle: .module)) { open(.chat) } }
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(palette.secondaryText)
        .frame(maxWidth: .infinity)
        .padding(.top, 20)
    }

    private var menu: some View {
        Menu {
            Picker(selection: Binding(get: { board.sort }, set: { sort in
                board.sort = sort
                Task { await board.reloadList() }
            })) {
                Label(String(localized: "Most voted", bundle: .module), systemImage: "arrow.up").tag(FeedbackBoardSession.Sort.top)
                Label(String(localized: "Newest", bundle: .module), systemImage: "clock").tag(FeedbackBoardSession.Sort.new)
            } label: { Text("Sort", bundle: .module) }
            Divider()
            Button { showsGuidelines = true } label: { Label(String(localized: "Community guidelines", bundle: .module), systemImage: "hand.raised") }
            if board.blockedCount > 0 {
                Button { unblock() } label: { Label(unblockLabel, systemImage: "person.crop.circle.badge.checkmark") }
            }
            if canContact {
                Button { open(.chat) } label: { Label(String(localized: "Write to us", bundle: .module), systemImage: "envelope") }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease").font(.body.weight(.semibold))
        }
        .supportRoundButton(palette)
        .accessibilityLabel(Text("Sort and options", bundle: .module))
    }

    private var unblockLabel: String {
        board.blockedCount == 1 ? String(localized: "Unblock 1 person", bundle: .module) : String(localized: "Unblock \(board.blockedCount) people", bundle: .module)
    }

    private func unblock() {
        Task {
            do { try await board.unblockEveryone() } catch { problem = (error as? FeedbackBoardSession.BoardError ?? .connection).message }
        }
    }

    /// "Suggest an improvement": the title is written here, the details on the next screen.
    private var suggestBar: some View {
        VStack(spacing: 8) {
            if let notice = board.accessNotice {
                FeedbackAccessNotice(message: notice, palette: palette) { Task { await board.retryAccess() } }
            }
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
            }
            FeedbackFieldBar(text: $draft, placeholder: String(localized: "Suggest an improvement", bundle: .module),
                             icon: draft.isEmpty ? "plus" : "arrow.right", allowsEmpty: true, palette: palette) {
                let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                draft = ""
                open(.newRequest(title))
            }
            .accessibilityIdentifier("feedback.suggest")
        }
        .supportBottomBar(palette)
    }
}

/// One request: title, a line or two of details, its status and comments, and the vote button.
struct FeedbackRow: View {
    let request: BoardRequest
    let palette: SupportPalette
    let voting: Bool
    let vote: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(request.title)
                        .font(.headline)
                        .foregroundStyle(palette.text)
                    if !request.details.isEmpty {
                        Text(request.details)
                            .font(.subheadline)
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(2)
                    }
                    HStack(spacing: 10) {
                        FeedbackStatus(request: request)
                        Label("\(request.commentCount)", systemImage: "bubble.left")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .accessibilityLabel(Text(request.commentCount == 1 ? String(localized: "1 comment", bundle: .module) : String(localized: "\(request.commentCount) comments", bundle: .module)))
                    }
                    .padding(.top, 2)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            FeedbackVoteButton(request: request, palette: palette, busy: voting, action: vote)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.surface))
    }
}

struct FeedbackVoteButton: View {
    let request: BoardRequest
    let palette: SupportPalette
    let busy: Bool
    var large = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if large {
                    HStack(spacing: 6) { chevron; count }
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                } else {
                    VStack(spacing: 2) { chevron; count }
                        .frame(width: 52, height: 58)
                }
            }
            .foregroundStyle(request.voted ? palette.onAccent : palette.text)
            .background(RoundedRectangle(cornerRadius: large ? 22 : 16, style: .continuous).fill(request.voted ? palette.accent : palette.background))
            .overlay(RoundedRectangle(cornerRadius: large ? 22 : 16, style: .continuous)
                .strokeBorder(request.voted ? .clear : palette.separator, lineWidth: 1))
            .opacity(busy ? 0.6 : 1)
        }
        .buttonStyle(.plain)
        .disabled(busy || request.isPending)
        .animation(.easeOut(duration: 0.15), value: request.voted)
        .accessibilityLabel(Text(request.voted ? String(localized: "Remove your vote", bundle: .module) : String(localized: "Vote", bundle: .module)))
        .accessibilityValue(Text(request.voteCount == 1 ? String(localized: "1 vote", bundle: .module) : String(localized: "\(request.voteCount) votes", bundle: .module)))
        .accessibilityAddTraits(request.voted ? .isSelected : [])
    }

    private var chevron: some View { Image(systemName: "chevron.up").font(.subheadline.weight(.bold)) }
    private var count: some View {
        Text(request.voteCount, format: .number.notation(.compactName)).font(.subheadline.weight(.semibold)).monospacedDigit()
    }
}

/// "Planned", "In progress", "Done", "Closed", or "In review" for a post only its author sees yet.
struct FeedbackStatus: View {
    let request: BoardRequest

    var body: some View {
        if let (label, color) = style {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(label)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.14)))
        }
    }

    private var style: (String, Color)? {
        if request.isPending { return (String(localized: "In review", bundle: .module), .gray) }
        switch request.status {
        case .planned: return (String(localized: "Planned", bundle: .module), .purple)
        case .in_progress: return (String(localized: "In progress", bundle: .module), .orange)
        case .completed: return (String(localized: "Done", bundle: .module), .green)
        case .closed: return (String(localized: "Closed", bundle: .module), .gray)
        case .open, nil: return nil
        }
    }
}

// MARK: - One request

@MainActor
struct FeedbackRequestScreen: View {
    private enum ActionKind { case report, block, delete }
    private struct Action {
        let kind: ActionKind
        let type: FeedbackBoardSession.TargetType
        let id: String
        let author: String
        var published = true
    }

    @ObservedObject var board: FeedbackBoardSession
    let palette: SupportPalette
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var loadError: String?
    @State private var comments: [FeedbackBoardSession.Comment] = []
    @State private var commentsCursor: String?
    @State private var commentsLoading = true
    @State private var commentsError: String?
    @State private var loadingMore = false
    @State private var draft = ""
    @State private var posting = false
    @State private var notice: String?
    @State private var problem: String?
    @State private var action: Action?

    private var request: BoardRequest? { board.requests[id] }

    var body: some View {
        Group {
            if let request {
                content(request)
            } else if let loadError {
                FeedbackFailure(title: String(localized: "Couldn't open this request", bundle: .module), message: loadError, palette: palette) {
                    Task { await load() }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await load() }
        .confirmationDialog(action.map { $0.type == .request ? String(localized: "Report this request", bundle: .module) : String(localized: "Report this comment", bundle: .module) } ?? "",
                            isPresented: showing(.report), titleVisibility: .visible, presenting: action) { action in
            ForEach(FeedbackBoardSession.Reason.allCases, id: \.self) { reason in
                Button(Self.label(for: reason)) { perform(action, reason: reason) }
            }
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
        } message: { _ in
            Text("What's wrong with it? The team reviews every report within 24 hours, and you won't see it again.", bundle: .module)
        }
        .alert(action.map { String(localized: "Block \($0.author)?", bundle: .module) } ?? "", isPresented: showing(.block), presenting: action) { action in
            Button(String(localized: "Block", bundle: .module), role: .destructive) { perform(action) }
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
        } message: { _ in
            Text("You won't see their requests or comments anymore. They won't be told.", bundle: .module)
        }
        .alert(action.map { $0.type == .request ? String(localized: "Delete this request?", bundle: .module) : String(localized: "Delete this comment?", bundle: .module) } ?? "",
               isPresented: showing(.delete), presenting: action) { action in
            Button(String(localized: "Delete", bundle: .module), role: .destructive) { perform(action) }
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
        } message: { action in
            Text(action.type == .request ? String(localized: "It will be removed from the board with its votes and comments. This can't be undone.", bundle: .module)
                                         : String(localized: "It will be removed from the board. This can't be undone.", bundle: .module))
        }
    }

    private func showing(_ kind: ActionKind) -> Binding<Bool> {
        Binding(get: { action?.kind == kind }, set: { if !$0 { action = nil } })
    }

    private func content(_ request: BoardRequest) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if request.isPending {
                    FeedbackBanner(text: String(localized: "Only you can see this request until the team has reviewed it.", bundle: .module), palette: palette)
                }
                if let notice { FeedbackBanner(text: notice, palette: palette) }
                card(request)
                Text(request.commentCount == 1 ? String(localized: "1 comment", bundle: .module) : String(localized: "\(request.commentCount) comments", bundle: .module))
                    .font(.headline)
                    .foregroundStyle(palette.text)
                    .padding(.top, 6)
                    .accessibilityAddTraits(.isHeader)
                commentList(request)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .refreshable { await load() }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) { if !request.isPending { composer(request) } }
    }

    private func card(_ request: BoardRequest) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                FeedbackAvatar(name: request.authorName, palette: palette)
                VStack(alignment: .leading, spacing: 1) {
                    Text(request.authorName ?? String(localized: "Member", bundle: .module)).font(.subheadline.weight(.semibold)).foregroundStyle(palette.text)
                    Text(FeedbackDate.label(request.createdAt)).font(.caption).foregroundStyle(palette.secondaryText)
                }
                Spacer()
                more(type: .request, id: request.id, author: request.authorName, mine: request.isMine, team: false)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(request.title).font(.title3.weight(.bold)).foregroundStyle(palette.text)
                FeedbackStatus(request: request)
            }
            Text(request.details).font(.body).foregroundStyle(palette.text).textSelection(.enabled)
            HStack(spacing: 12) {
                FeedbackVoteButton(request: request, palette: palette, busy: board.voting.contains(request.id), large: true) { vote(request) }
                Text(votePhrase(request)).font(.subheadline).foregroundStyle(palette.secondaryText)
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(palette.surface))
    }

    @ViewBuilder private func commentList(_ request: BoardRequest) -> some View {
        if commentsLoading && comments.isEmpty {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 24)
        } else if comments.isEmpty && commentsError == nil {
            VStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right").font(.title2).foregroundStyle(palette.secondaryText)
                Text("Start the conversation", bundle: .module).font(.subheadline.weight(.semibold)).foregroundStyle(palette.text)
                Text("A little context can help bring this idea to life.", bundle: .module).font(.footnote).foregroundStyle(palette.secondaryText)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else if !comments.isEmpty {
            VStack(spacing: 0) {
                ForEach(comments) { comment in
                    commentRow(comment)
                    if comment.id != comments.last?.id { Divider().overlay(palette.separator) }
                }
            }
            .padding(.horizontal, 16)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(palette.surface))
        }
        if let commentsError {
            FeedbackErrorNote(message: commentsError, palette: palette) { Task { await loadComments(more: commentsCursor != nil) } }
        }
        if commentsCursor != nil && commentsError == nil {
            Button { Task { await loadComments(more: true) } } label: {
                if loadingMore { ProgressView() } else { Text("Show more comments", bundle: .module) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(palette.text)
            .frame(maxWidth: .infinity)
            .disabled(loadingMore)
        }
    }

    private func commentRow(_ comment: FeedbackBoardSession.Comment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            FeedbackAvatar(name: comment.authorName, palette: palette, size: 30)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(comment.authorName ?? String(localized: "Member", bundle: .module)).font(.subheadline.weight(.semibold)).foregroundStyle(palette.text)
                    if comment.isTeam == true {
                        Text("Team", bundle: .module)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(palette.onAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.accent))
                    }
                    if comment.pending == true {
                        Text("In review", bundle: .module).font(.caption2.weight(.semibold)).foregroundStyle(.gray)
                    }
                    Text(FeedbackDate.label(comment.createdAt)).font(.caption).foregroundStyle(palette.secondaryText)
                }
                Text(comment.body).font(.subheadline).foregroundStyle(palette.text).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            more(type: .comment, id: comment.id, author: comment.authorName, mine: comment.mine == true, team: comment.isTeam == true,
                 published: comment.pending != true)
        }
        .padding(.vertical, 12)
    }

    /// Delete your own post, or report someone else's and block its author (not the team's).
    private func more(type: FeedbackBoardSession.TargetType, id: String, author: String?, mine: Bool, team: Bool, published: Bool = true) -> some View {
        let name = author ?? String(localized: "this member", bundle: .module)
        return Menu {
            if mine {
                Button(role: .destructive) { action = Action(kind: .delete, type: type, id: id, author: name, published: published) } label: {
                    Label(type == .request ? String(localized: "Delete request", bundle: .module) : String(localized: "Delete comment", bundle: .module), systemImage: "trash")
                }
            } else {
                Button { action = Action(kind: .report, type: type, id: id, author: name, published: published) } label: {
                    Label(type == .request ? String(localized: "Report request", bundle: .module) : String(localized: "Report comment", bundle: .module), systemImage: "flag")
                }
                if !team {
                    Button { action = Action(kind: .block, type: type, id: id, author: name, published: published) } label: {
                        Label(String(localized: "Block \(name)", bundle: .module), systemImage: "hand.raised")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(palette.secondaryText)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(type == .request ? String(localized: "More actions for this request", bundle: .module) : String(localized: "More actions for this comment", bundle: .module)))
    }

    private func composer(_ request: BoardRequest) -> some View {
        VStack(spacing: 8) {
            if let notice = board.accessNotice {
                FeedbackAccessNotice(message: notice, palette: palette) { Task { await board.retryAccess() } }
            }
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
            }
            FeedbackFieldBar(text: $draft, placeholder: String(localized: "Add a comment…", bundle: .module), icon: "arrow.up", busy: posting,
                             multiline: true, palette: palette) { post(on: request) }
        }
        .supportBottomBar(palette)
    }

    private func votePhrase(_ request: BoardRequest) -> String {
        let count = request.voteCount
        if request.voted {
            if count <= 1 { return String(localized: "You voted for this idea", bundle: .module) }
            return count == 2 ? String(localized: "You and 1 other voted", bundle: .module) : String(localized: "You and \(count - 1) others voted", bundle: .module)
        }
        if count == 0 { return String(localized: "Be the first to vote", bundle: .module) }
        return count == 1 ? String(localized: "1 person voted", bundle: .module) : String(localized: "\(count) people voted", bundle: .module)
    }

    // MARK: Loading and actions

    private func load() async {
        do {
            _ = try await board.request(id)
            loadError = nil
        } catch {
            if board.requests[id] == nil { loadError = (error as? FeedbackBoardSession.BoardError ?? .connection).message }
            return
        }
        await loadComments(more: false)
    }

    private func loadComments(more: Bool) async {
        if more { loadingMore = true } else { commentsLoading = true }
        commentsError = nil
        defer { loadingMore = false; commentsLoading = false }
        do {
            let page = try await board.comments(for: id, cursor: more ? commentsCursor : nil)
            if more {
                let known = Set(comments.map(\.id))
                comments += page.items.filter { !known.contains($0.id) }
            } else {
                comments = page.items
            }
            commentsCursor = page.nextCursor
        } catch {
            commentsError = (error as? FeedbackBoardSession.BoardError ?? .connection).message
        }
    }

    private func vote(_ request: BoardRequest) {
        problem = nil
        Task {
            do { try await board.vote(request) } catch { problem = (error as? FeedbackBoardSession.BoardError ?? .connection).message }
        }
    }

    private func post(on request: BoardRequest) {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !posting else { return }
        posting = true
        problem = nil
        notice = nil
        Task {
            defer { posting = false }
            do {
                guard let comment = try await board.comment(on: request, body: text) else { return }
                draft = ""
                if commentsCursor == nil { comments.append(comment) }
                if comment.pending == true {
                    notice = String(localized: "Thanks! Your comment will appear for everyone once the team has reviewed it.", bundle: .module)
                }
            } catch {
                problem = (error as? FeedbackBoardSession.BoardError ?? .connection).message
            }
        }
    }

    private func perform(_ action: Action, reason: FeedbackBoardSession.Reason = .other) {
        problem = nil
        Task {
            do {
                let done: Bool
                switch action.kind {
                case .report: done = try await board.report(action.type, id: action.id, reason: reason)
                case .block: done = try await board.block(action.type, id: action.id)
                case .delete: done = try await board.delete(action.type, id: action.id, from: request, published: action.published)
                }
                guard done else { return }
                if action.type == .request { dismiss(); return }
                switch action.kind {
                case .report:
                    comments.removeAll { $0.id == action.id }
                    notice = String(localized: "Thanks for reporting it. The team will review it within 24 hours.", bundle: .module)
                case .block:
                    notice = String(localized: "You won't see posts from \(action.author) anymore. You can unblock them from the board's menu.", bundle: .module)
                    _ = try? await board.request(id)
                    await loadComments(more: false)
                case .delete:
                    comments.removeAll { $0.id == action.id }
                }
            } catch {
                problem = (error as? FeedbackBoardSession.BoardError ?? .connection).message
            }
        }
    }

    static func label(for reason: FeedbackBoardSession.Reason) -> String {
        switch reason {
        case .offensive: String(localized: "Offensive or inappropriate", bundle: .module)
        case .harassment: String(localized: "Harassment or bullying", bundle: .module)
        case .spam: String(localized: "Spam or advertising", bundle: .module)
        case .other: String(localized: "Something else", bundle: .module)
        }
    }
}

// MARK: - New request

@MainActor
struct FeedbackNewRequestScreen: View {
    private enum Field { case title, details }

    @ObservedObject var board: FeedbackBoardSession
    let palette: SupportPalette
    let initialTitle: String
    let open: (String) -> Void
    let created: (String) -> Void
    @State private var title = ""
    @State private var details = ""
    @State private var similar: [BoardRequest] = []
    @State private var sending = false
    @State private var problem: String?
    @State private var started = false
    @FocusState private var focus: Field?

    private var valid: Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 && details.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("A small idea can make a big difference.", bundle: .module)
                    .font(.subheadline)
                    .foregroundStyle(palette.secondaryText)
                VStack(alignment: .leading, spacing: 10) {
                    label(String(localized: "Title", bundle: .module), count: title.count, limit: 120)
                    TextField(String(localized: "What would you like to see?", bundle: .module), text: $title)
                        .focused($focus, equals: .title)
                        .submitLabel(.next)
                        .onSubmit { focus = .details }
                        .font(.body.weight(.semibold))
                    Divider().overlay(palette.separator)
                    label(String(localized: "Details", bundle: .module), count: details.count, limit: 2000)
                    TextField(String(localized: "Describe your idea and how it would help you.", bundle: .module), text: $details, axis: .vertical)
                        .focused($focus, equals: .details)
                        .lineLimit(4...12)
                }
                .foregroundStyle(palette.text)
                .padding(18)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(palette.surface))

                if !similar.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Someone might have had the same idea", bundle: .module).font(.subheadline.weight(.semibold)).foregroundStyle(palette.text)
                        ForEach(similar) { request in
                            Button { open(request.id) } label: {
                                HStack {
                                    Text(request.title).foregroundStyle(palette.text).multilineTextAlignment(.leading)
                                    Spacer()
                                    Label("\(request.voteCount)", systemImage: "chevron.up").font(.subheadline.weight(.semibold)).foregroundStyle(palette.secondaryText)
                                }
                                .padding(14)
                                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(palette.separator))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Text(board.reviewsPosts
                     ? String(localized: "If someone already shared your idea, vote for theirs instead. The team reviews new requests before they appear for everyone.", bundle: .module)
                     : String(localized: "If someone already shared your idea, vote for theirs instead.", bundle: .module))
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)

                if let notice = board.accessNotice {
                    FeedbackAccessNotice(message: notice, palette: palette) { Task { await board.retryAccess() } }
                }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }

                Button(action: submit) {
                    HStack(spacing: 8) {
                        if sending { ProgressView().tint(palette.onAccent) }
                        Text(sending ? String(localized: "Sharing your idea…", bundle: .module) : String(localized: "Submit request", bundle: .module))
                    }
                }
                .buttonStyle(SupportBigButtonStyle(fill: palette.accent, foreground: palette.onAccent))
                .disabled(!valid || sending)
                .opacity(valid ? 1 : 0.5)
                .accessibilityIdentifier("feedback.submit")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: title) { if $0.count > 120 { title = String($0.prefix(120)) } }
        .onChange(of: details) { if $0.count > 2000 { details = String($0.prefix(2000)) } }
        .task(id: title) {
            guard (try? await Task.sleep(nanoseconds: 400_000_000)) != nil else { return }
            similar = await board.similar(to: title)
        }
        .onAppear {
            guard !started else { return }
            started = true
            title = initialTitle
            focus = initialTitle.isEmpty ? .title : .details
        }
    }

    private func label(_ text: String, count: Int, limit: Int) -> some View {
        HStack {
            Text(text).font(.caption.weight(.semibold)).foregroundStyle(palette.secondaryText)
            Spacer()
            Text("\(count)/\(limit)").font(.caption).monospacedDigit().foregroundStyle(palette.secondaryText)
        }
    }

    private func submit() {
        guard valid, !sending else { return }
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            do {
                if let request = try await board.create(title: title, details: details) { created(request.id) }
            } catch {
                problem = (error as? FeedbackBoardSession.BoardError ?? .connection).message
            }
        }
    }
}

// MARK: - Community guidelines

/// The guidelines: to read, or to agree to before the first post is shared.
struct FeedbackGuidelines: View {
    let reviewed: Bool
    let palette: SupportPalette
    let accept: (() async throws -> Void)?
    let close: () -> Void
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Community guidelines", bundle: .module).font(.title2.weight(.bold)).foregroundStyle(palette.text).padding(.top, 8)
                VStack(alignment: .leading, spacing: 12) {
                    rule("heart", String(localized: "Be kind. No harassment, hate, threats or bullying.", bundle: .module))
                    rule("nosign", String(localized: "Nothing sexual, violent or otherwise objectionable, and no spam or ads.", bundle: .module))
                    rule("lock", String(localized: "Keep personal details out, yours and anyone else's.", bundle: .module))
                    rule("lightbulb", String(localized: "Stick to ideas and feedback about the app.", bundle: .module))
                }
                Text(reviewed
                     ? String(localized: "There is no tolerance for objectionable content or abusive users. The team reviews every post before it appears. Anything that breaks these guidelines is removed, and people who post it are removed from the board. You can report a post or block its author at any time; the team acts on reports within 24 hours.", bundle: .module)
                     : String(localized: "There is no tolerance for objectionable content or abusive users. Anything that breaks these guidelines is removed, and people who post it are removed from the board. You can report a post or block its author at any time; the team acts on reports within 24 hours.", bundle: .module))
                    .font(.subheadline)
                    .foregroundStyle(palette.secondaryText)
                if failed {
                    Text("Couldn't save that. Check your connection and try again.", bundle: .module).font(.footnote).foregroundStyle(.red)
                }
                if let accept {
                    Button {
                        busy = true
                        failed = false
                        Task {
                            do { try await accept() } catch { failed = true }
                            busy = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().tint(palette.onAccent) }
                            Text("I agree", bundle: .module)
                        }
                    }
                    .buttonStyle(SupportBigButtonStyle(fill: palette.accent, foreground: palette.onAccent))
                    .disabled(busy)
                    .accessibilityIdentifier("feedback.agree")
                    Button(String(localized: "Cancel", bundle: .module), action: close)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                        .frame(maxWidth: .infinity)
                } else {
                    Button(String(localized: "Done", bundle: .module), action: close)
                        .buttonStyle(SupportBigButtonStyle(fill: palette.accent, foreground: palette.onAccent))
                }
            }
            .padding(24)
        }
        .background(palette.background.ignoresSafeArea())
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func rule(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon).foregroundStyle(palette.accent).frame(width: 22)
            Text(text).foregroundStyle(palette.text)
        }
    }
}

// MARK: - Shared pieces

/// A text field with a round button, at the bottom of the board and of a request.
struct FeedbackFieldBar: View {
    @Binding var text: String
    let placeholder: String
    let icon: String
    var busy = false
    var allowsEmpty = false
    var multiline = false
    let palette: SupportPalette
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let enabled = (allowsEmpty || !empty) && !busy
        HStack(alignment: .bottom, spacing: 10) {
            Group {
                if multiline {
                    TextField(placeholder, text: $text, axis: .vertical).lineLimit(1...6)
                } else {
                    TextField(placeholder, text: $text).submitLabel(.next).onSubmit { if enabled { submit() } }
                }
            }
            .focused($focused)
            .foregroundStyle(palette.text)
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(Capsule().fill(palette.surface))
            .overlay(Capsule().stroke(focused ? palette.accent : palette.separator, lineWidth: 1))
            Button(action: submit) {
                Group {
                    if busy { ProgressView() } else { Image(systemName: icon).font(.body.weight(.bold)) }
                }
                .frame(width: 48, height: 48)
                .foregroundStyle(empty ? palette.text : palette.onAccent)
                .background(Circle().fill(empty ? palette.surface : palette.accent))
                .overlay(Circle().stroke(empty ? palette.separator : .clear, lineWidth: 1))
            }
            .disabled(!enabled)
            .accessibilityLabel(Text(placeholder))
        }
    }
}

struct FeedbackAccessNotice: View {
    let message: String
    let palette: SupportPalette
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock").foregroundStyle(palette.secondaryText)
            VStack(alignment: .leading, spacing: 6) {
                Text(message).font(.footnote).foregroundStyle(palette.text).fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "Try again", bundle: .module), action: retry).font(.footnote.weight(.semibold)).foregroundStyle(palette.accent)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.surface))
        .accessibilityElement(children: .contain)
    }
}

struct FeedbackBanner: View {
    let text: String
    let palette: SupportPalette

    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .foregroundStyle(palette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.accent.opacity(0.14)))
    }
}

struct FeedbackErrorNote: View {
    let message: String
    let palette: SupportPalette
    let retry: () -> Void

    var body: some View {
        HStack {
            Text(message).font(.footnote).foregroundStyle(palette.text)
            Spacer()
            Button(String(localized: "Try again", bundle: .module), action: retry).font(.footnote.weight(.semibold)).foregroundStyle(palette.accent)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.red.opacity(0.12)))
    }
}

struct FeedbackFailure: View {
    let title: String
    let message: String
    let palette: SupportPalette
    var contact: (() -> Void)? = nil
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark").font(.largeTitle).foregroundStyle(palette.text)
            Text(title).font(.headline).foregroundStyle(palette.text)
            Text(message).multilineTextAlignment(.center).foregroundStyle(palette.secondaryText)
            Button(String(localized: "Try again", bundle: .module), action: retry).buttonStyle(.borderedProminent).tint(palette.accent)
            if let contact {
                Button(String(localized: "Write to us", bundle: .module), action: contact)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.text)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct FeedbackAvatar: View {
    let name: String?
    let palette: SupportPalette
    var size: CGFloat = 36

    var body: some View {
        Text(String((name ?? "Member").trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(palette.accent)
            .frame(width: size, height: size)
            .background(Circle().fill(palette.accent.opacity(0.15)))
            .accessibilityHidden(true)
    }
}

enum FeedbackDate {
    private static let parser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plainParser = ISO8601DateFormatter()

    static func label(_ value: String) -> String {
        guard let date = parser.date(from: value) ?? plainParser.date(from: value) else { return "" }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

extension View {
    /// The bottom bar's padding, with the content fading out behind it.
    func supportBottomBar(_ palette: SupportPalette) -> some View {
        self
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .background(alignment: .top) {
                LinearGradient(stops: [.init(color: palette.background.opacity(0), location: 0), .init(color: palette.background, location: 0.3)],
                               startPoint: .top, endPoint: .bottom)
                    .padding(.top, -16)
                    .ignoresSafeArea()
            }
    }
}
