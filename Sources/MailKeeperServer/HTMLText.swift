/// Text for HTML: element content and quoted attributes. For both web listeners.
public enum HTMLText {
    /// Scalar by scalar, as a browser reads: to Swift and Foundation `"` with an accent on top is
    /// another character than `"`, and replacing strings would let it through.
    public static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }
}
