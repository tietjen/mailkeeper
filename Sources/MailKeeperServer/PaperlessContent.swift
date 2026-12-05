import Foundation

/// Whether an attachment's bytes are what its extension says (ADR-0019). The type is decided by
/// the extension (ADR-0016); before anything is uploaded, a `rechnung.pdf` that is no PDF — an
/// HTML page, a program, a broken download — stays out with the reason `content`. Only the first
/// bytes are looked at, the way a file manager tells types apart; nothing is parsed.
public enum PaperlessContent {
    /// Nil for an extension this table does not know: those pass (the extension list decides).
    public static func matches(extension ext: String, data: Data) -> Bool? {
        let head = [UInt8](data.prefix(4096))
        func starts(_ magic: [UInt8], at offset: Int = 0) -> Bool {
            head.count >= offset + magic.count && Array(head[offset..<offset + magic.count]) == magic
        }
        let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04]                              // PK\3\4: OOXML, ODF
        let ole: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]     // old Office
        switch ext {
        case "pdf":
            // "%PDF-" within the first KiB — some generators put a few bytes before it.
            return head.prefix(1024).firstRange(of: Array("%PDF-".utf8)) != nil
        case "docx", "xlsx", "pptx", "odt", "ods", "odp": return starts(zip)
        // Word saves RTF as .doc, banks export HTML or CSV as .xls — real files, so let them by
        case "doc": return starts(ole) || starts(Array("{\\rtf".utf8))
        case "xls": return starts(ole) || !head.contains(0)
        case "ppt": return starts(ole)
        case "rtf": return starts(Array("{\\rtf".utf8))
        case "png": return starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        case "jpg", "jpeg", "jpe", "jfif": return starts([0xFF, 0xD8, 0xFF])
        case "gif": return starts(Array("GIF87a".utf8)) || starts(Array("GIF89a".utf8))
        case "tif", "tiff":  // classic and BigTIFF
            return starts([0x49, 0x49, 0x2A, 0x00]) || starts([0x4D, 0x4D, 0x00, 0x2A]) || starts([0x49, 0x49, 0x2B, 0x00])
                || starts([0x4D, 0x4D, 0x00, 0x2B])
        case "bmp": return starts(Array("BM".utf8))
        case "webp": return starts(Array("RIFF".utf8)) && starts(Array("WEBP".utf8), at: 8)
        case "heic", "heif", "avif":
            // ISO base media: a box "ftyp" at offset 4 with an image brand.
            guard starts(Array("ftyp".utf8), at: 4), head.count >= 12 else { return false }
            let brand = String(decoding: head[8..<12], as: UTF8.self)
            return ["heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1", "avif", "avis"].contains(brand)
        case "txt", "csv", "md", "tsv":
            // Text: no NUL byte in the head. Encodings vary (Latin-1 exports are common), so no UTF-8
            // check; UTF-16 (Excel's "Unicode text") is NUL-rich, its byte order mark lets it by.
            return starts([0xFF, 0xFE]) || starts([0xFE, 0xFF]) || !head.contains(0)
        default: return nil
        }
    }
}
