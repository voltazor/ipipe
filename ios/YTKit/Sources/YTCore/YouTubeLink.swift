import Foundation

/// Recognises YouTube video links in pasted or typed text.
public enum YouTubeLink {
    /// The video ID in `text`: a link in any of YouTube's forms (`youtu.be/…`, `/watch?v=…`, `/shorts/…`,
    /// `/live/…`, `/embed/…`), with or without `https://`, possibly surrounded by other words.
    ///
    /// With `allowBareID` a lone 11-character ID counts as well. That suits text someone typed on purpose,
    /// not whatever happens to be on the clipboard: any 11-letter word looks like an ID.
    public static func videoID(in text: String, allowBareID: Bool = false) -> String? {
        for word in text.split(whereSeparator: \.isWhitespace) {
            if let id = videoID(fromWord: String(word)) { return id }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return allowBareID && isVideoID(trimmed) ? trimmed : nil
    }

    private static func videoID(fromWord word: String) -> String? {
        guard let components = URLComponents(string: word.contains("://") ? word : "https://" + word),
              var host = components.host?.lowercased() else { return nil }
        for prefix in ["www.", "m.", "music."] where host.hasPrefix(prefix) {
            host.removeFirst(prefix.count)
        }
        let path = components.path.split(separator: "/").map(String.init)
        let candidate: String?
        switch host {
        case "youtu.be":
            candidate = path.first
        case "youtube.com", "youtube-nocookie.com":
            if path.first == "watch" {
                candidate = components.queryItems?.first { $0.name == "v" }?.value
            } else if let kind = path.first, ["shorts", "live", "embed", "v"].contains(kind), path.count > 1 {
                candidate = path[1]
            } else {
                candidate = nil
            }
        default:
            candidate = nil
        }
        return candidate.flatMap { isVideoID($0) ? $0 : nil }
    }

    private static func isVideoID(_ text: String) -> Bool {
        text.count == 11 && text.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
        }
    }
}
