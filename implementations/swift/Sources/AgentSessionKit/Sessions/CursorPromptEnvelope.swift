import Foundation

/// The envelope Cursor wraps a person's prompt in, and how to get the prompt
/// back out of it.
///
/// A user message's text is not what anybody typed. Cursor prefixes a
/// timestamp element and wraps the prompt itself:
///
/// ```text
/// <timestamp>Tuesday, Aug 18, 2026, 5:39 PM (UTC+8)</timestamp>
/// <user_query>
/// add a test for the reducer
/// </user_query>
/// ```
///
/// Both halves are useful: the wrapper has to come off before a preview is
/// worth showing, and the timestamp is the only per-turn clock the store
/// carries — the protobuf nodes' own millisecond field is the same value for
/// every node in a conversation, so it dates the conversation and not the
/// turn.
///
/// Lives here rather than in `AgentSessionLive` because the session list
/// and the transcript reader need it too: Cursor's agent transcripts
/// (`~/.cursor/projects/<slug>/agent-transcripts/`) carry the same envelope.
/// `AgentSessionLive.CursorPromptText` forwards to it.
public enum CursorPromptEnvelope {
    /// The text a person actually typed.
    ///
    /// Strips the `<timestamp>` element and unwraps `<user_query>`. Anything
    /// outside those elements is kept — an attachment preamble is part of the
    /// prompt as far as this package is concerned — and text with no wrapper
    /// at all is returned unchanged, which is what an IDE-side message looks
    /// like.
    public static func body(_ raw: String) -> String {
        var text = raw
        if let range = element(named: "timestamp", in: text) {
            text.removeSubrange(range.outer)
        }
        if let range = element(named: "user_query", in: text) {
            text = String(text[range.inner])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The instant in the `<timestamp>` header, when there is one and it
    /// parses.
    public static func timestamp(in raw: String) -> Date? {
        guard let range = element(named: "timestamp", in: raw) else { return nil }
        return parse(String(raw[range.inner]))
    }

    /// `Tuesday, Aug 18, 2026, 5:39 PM (UTC+8)` → an instant.
    ///
    /// Parsed by hand rather than with a `DateFormatter`, for two reasons.
    /// `(UTC+8)` is not an ISO-8601 offset — `X` wants `+08` or `Z` and
    /// rejects a single-digit hour — and a formatter is a reference type that
    /// a `Sendable` static cannot hold, so the alternative would be building
    /// one per prompt. The month and weekday names are English whatever the
    /// system language is, because Cursor writes the header itself.
    ///
    /// Returns `nil` on anything that does not match, which the caller reads
    /// as "no timestamp" and answers with its own clock.
    public static func parse(_ raw: String) -> Date? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var offset: TimeInterval = 0

        if let open = text.range(of: "(UTC", options: .backwards),
           let close = text.range(of: ")", options: .backwards),
           open.upperBound <= close.lowerBound {
            offset = zoneOffset(String(text[open.upperBound..<close.lowerBound]))
            text = String(text[text.startIndex..<open.lowerBound])
        }

        var fields = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // The weekday is decoration: it carries no information the date does
        // not, and dropping it also covers a vintage that stops writing it.
        if let first = fields.first, !first.contains(where: \.isNumber) { fields.removeFirst() }
        guard fields.count >= 3 else { return nil }

        let monthDay = fields[0].split(separator: " ")
        guard monthDay.count == 2,
              let month = monthNumber(String(monthDay[0])),
              let day = Int(monthDay[1]),
              let year = Int(fields[1]),
              let clock = clock(fields[2])
        else { return nil }

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = clock.hour
        components.minute = clock.minute
        components.second = clock.second

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        guard let date = calendar.date(from: components) else { return nil }
        return date.addingTimeInterval(-offset)
    }

    /// `Aug`, `august`, `AUGUST` → 8. Prefix matching, so both the
    /// abbreviated and the spelled-out name resolve.
    static func monthNumber(_ name: String) -> Int? {
        let lowered = name.lowercased()
        guard lowered.count >= 3 else { return nil }
        let prefix = String(lowered.prefix(3))
        guard let index = monthPrefixes.firstIndex(of: prefix) else { return nil }
        return index + 1
    }

    private static let monthPrefixes = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"
    ]

    /// `5:39 PM`, `17:39`, `5:39:07 AM` → hour, minute, second on a 24-hour
    /// clock.
    static func clock(_ raw: String) -> (hour: Int, minute: Int, second: Int)? {
        let fields = raw.split(separator: " ")
        guard let time = fields.first else { return nil }
        let digits = time.split(separator: ":")
        guard digits.count >= 2, var hour = Int(digits[0]), let minute = Int(digits[1]) else {
            return nil
        }
        let second = digits.count > 2 ? Int(digits[2]) ?? 0 : 0

        switch fields.count > 1 ? fields[1].uppercased() : "" {
        case "PM" where hour < 12: hour += 12
        case "AM" where hour == 12: hour = 0
        default: break
        }
        guard (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else {
            return nil
        }
        return (hour, minute, second)
    }

    /// `+8`, `-05:30`, `+0800`, or `""` → seconds east of UTC.
    static func zoneOffset(_ raw: String) -> TimeInterval {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "+" || first == "-" else { return 0 }
        let sign: TimeInterval = first == "-" ? -1 : 1
        let digits = trimmed.dropFirst()
        let hours: Int
        let minutes: Int
        if let colon = digits.firstIndex(of: ":") {
            hours = Int(digits[digits.startIndex..<colon]) ?? 0
            minutes = Int(digits[digits.index(after: colon)...]) ?? 0
        } else if digits.count == 4, let value = Int(digits) {
            hours = value / 100
            minutes = value % 100
        } else {
            hours = Int(digits) ?? 0
            minutes = 0
        }
        return sign * TimeInterval(hours * 3600 + minutes * 60)
    }

    /// The ranges of `<name>…</name>` in `text`: the whole element, and its
    /// contents.
    private static func element(named name: String, in text: String)
        -> (outer: Range<String.Index>, inner: Range<String.Index>)? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        return (open.lowerBound..<close.upperBound, open.upperBound..<close.lowerBound)
    }
}
