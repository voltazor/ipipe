import SwiftUI
import YTCore

struct CommentsSection: View {
    @Environment(AppModel.self) private var model
    let videoID: String
    let commentCount: Int?

    @State private var comments: [Comment] = []
    @State private var nextPageToken: String?
    @State private var loading = true
    @State private var draft = ""
    @State private var posting = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(commentCount.map { "Comments · \(Format.count($0))" } ?? "Comments").font(.subheadline.weight(.semibold))
            CommentComposer(prompt: "Add a comment…", text: $draft, busy: posting) { await post() }
            if let errorText { ErrorBanner(text: errorText) }
            ForEach(comments) { CommentThread(comment: $0) }
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if nextPageToken != nil {
                Button("More comments") { Task { await load(next: true) } }.font(.footnote.weight(.semibold))
            }
        }
        .task { await load(next: false) }
    }

    private func load(next: Bool) async {
        loading = true
        defer { loading = false }
        do {
            let page = try await model.library.comments(videoID: videoID, pageToken: next ? nextPageToken : nil)
            comments = next ? comments + page.items : page.items
            nextPageToken = page.nextPageToken
            errorText = nil
        } catch is CancellationError {
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func post() async {
        posting = true
        defer { posting = false }
        do {
            let comment = try await model.library.postComment(videoID: videoID, text: draft)
            comments.insert(comment, at: 0)
            draft = ""
            errorText = nil
        } catch {
            errorText = model.message(for: error)
        }
    }
}

private struct CommentThread: View {
    @Environment(AppModel.self) private var model
    let comment: Comment

    @State private var replies: [Comment] = []
    @State private var repliesShown = false
    @State private var replying = false
    @State private var draft = ""
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CommentBody(comment: comment)
            HStack(spacing: 16) {
                if comment.replyCount + replies.count > 0, !repliesShown {
                    Button("\(max(comment.replyCount, replies.count)) replies") { Task { await showReplies() } }
                }
                Button(replying ? "Cancel" : "Reply") { replying.toggle() }
                if busy { ProgressView() }
            }
            .font(.caption.weight(.semibold)).padding(.leading, 44)
            if let errorText { ErrorBanner(text: errorText).padding(.leading, 44) }
            if replying {
                CommentComposer(prompt: "Add a reply…", text: $draft, busy: busy) { await postReply() }.padding(.leading, 44)
            }
            if repliesShown {
                ForEach(replies) { CommentBody(comment: $0, avatarSize: 24).padding(.leading, 44) }
            }
        }
    }

    private func showReplies() async {
        busy = true
        defer { busy = false }
        do {
            // First page only (up to 50 replies); enough for almost every thread.
            let fetched = try await model.library.replies(parentID: comment.id).items
            replies = fetched + replies.filter { mine in !fetched.contains { $0.id == mine.id } }
            repliesShown = true
            errorText = nil
        } catch {
            errorText = model.message(for: error)
        }
    }

    private func postReply() async {
        busy = true
        defer { busy = false }
        do {
            replies.append(try await model.library.postReply(parentID: comment.id, text: draft))
            draft = ""
            replying = false
            repliesShown = true
            errorText = nil
        } catch {
            errorText = model.message(for: error)
        }
    }
}

private struct CommentBody: View {
    let comment: Comment
    var avatarSize: CGFloat = 32

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Avatar(url: comment.authorAvatarURL, size: avatarSize)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(comment.authorName) · \(Format.ago(comment.publishedAt))").font(.caption).foregroundStyle(.secondary)
                Text(comment.text).font(.footnote).textSelection(.enabled)
                if comment.likeCount > 0 {
                    Label(Format.count(comment.likeCount), systemImage: "hand.thumbsup").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Text field plus a send button. Posting costs 50 quota units, so it only happens on an explicit tap.
private struct CommentComposer: View {
    let prompt: String
    @Binding var text: String
    let busy: Bool
    let submit: () async -> Void

    var body: some View {
        HStack(alignment: .bottom) {
            TextField(prompt, text: $text, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
            Button { Task { await submit() } } label: { Image(systemName: "paperplane.fill") }
                .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
