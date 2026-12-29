import Foundation

/// A one-time code from a text message.
struct Code: Equatable {
    let code, from: String
    let at: Date
    var fresh: Bool { Date().timeIntervalSince(at) < 600 }

    private static let words = try! NSRegularExpression(pattern: "\\b(otp|code|passcode|password|pin|verification|verify|one[- ]time|2fa|login)\\b", options: .caseInsensitive)
    // 4 to 8 digits standing alone, also as 123-456 or G-123456. Not amounts, dates, phone numbers or masked cards.
    private static let digits = try! NSRegularExpression(pattern: "(?<![\\d.,:/+*#xX₹$€£])(?<!Rs )(?<!Rs\\.)(?<!INR )(?<!ending )(?<!ending in )(\\d{3}[- ]\\d{3}|\\d{4,8})(?![\\d:/%*]|[.,-]\\d)", options: .caseInsensitive)

    /// The number nearest to a word like "OTP" or "code", or nil if the text isn't about one.
    static func find(in text: String) -> String? {
        let all = NSRange(text.startIndex..., in: text)
        let near = words.matches(in: text, range: all).map(\.range)
        guard !near.isEmpty else { return nil }
        func gap(_ r: NSRange) -> Int { near.map { $0.location > r.location ? $0.location - NSMaxRange(r) : r.location - NSMaxRange($0) }.min()! }
        let best = digits.matches(in: text, range: all).map { $0.range(at: 1) }.min { gap($0) < gap($1) }
        return best.flatMap { Range($0, in: text) }.map { text[$0].filter(\.isNumber) }
    }
}
