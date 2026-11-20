import Foundation

/// Text that is shown to a person or placed in a header must not hide anything: control characters (Unicode Cc),
/// format characters such as the bidirectional overrides (Cf) and the line and paragraph separators (Zl, Zp) are
/// invisible or reorder what is displayed, so they are refused or removed here, in one place.
public enum TextSafety {
    /// True for the scalars in categories Cc, Cf, Zl and Zp.
    public static func isInvisibleOrControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    public static func containsInvisibleOrControl(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isInvisibleOrControl)
    }

    /// `text` without its Cc, Cf, Zl and Zp scalars.
    public static func removingInvisibleOrControl(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isInvisibleOrControl($0) }))
    }

    /// One line of display text: every whitespace run (including line breaks and tabs) becomes one space, the other
    /// Cc, Cf, Zl and Zp scalars are dropped, the ends are trimmed, and the result is cut to `limit` characters with
    /// an ellipsis.
    public static func displayLine(_ text: String, limit: Int) -> String {
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator
            {
                pendingSpace = true
            } else if isInvisibleOrControl(scalar) {
                continue
            } else {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.append(scalar)
            }
        }
        let line = String(out)
        guard line.count > limit else { return line }
        return String(line.prefix(max(0, limit - 1))) + "…"
    }

    /// Why `address` cannot be a recipient, or nil. A recipient's name and email may not hold invisible or control
    /// characters, commas or angle brackets (they would split or reshape an address list), and the email needs an `@`
    /// and no whitespace.
    public static func recipientProblem(_ address: Address) -> String? {
        let forbidden: Set<Character> = [",", "<", ">"]
        if address.email.contains(where: { forbidden.contains($0) }) {
            return "commas and angle brackets are not allowed"
        }
        if containsInvisibleOrControl(address.email) { return "invisible or control characters are not allowed" }
        if !address.email.contains("@") || address.email.contains(where: \.isWhitespace) {
            return "not an email address"
        }
        if let name = address.name {
            if containsInvisibleOrControl(name) { return "invisible or control characters are not allowed in a name" }
            // Commas are ordinary in display names ("Smith, John") and names reach Mail as a separate value; angle
            // brackets could fake an address in the confirmation dialog.
            if name.contains(where: { $0 == "<" || $0 == ">" }) {
                return "angle brackets are not allowed in a name"
            }
        }
        return nil
    }
}
