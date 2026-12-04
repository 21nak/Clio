import Foundation

public enum ContentType: String, Codable, Sendable, CaseIterable, Hashable {
    case text
    case rtf
    case html
    case image
    case file
    case link
    case color
    case code

    public var displayName: String {
        switch self {
        case .text: return "文本"
        case .rtf: return "富文本"
        case .html: return "HTML"
        case .image: return "图片"
        case .file: return "文件"
        case .link: return "链接"
        case .color: return "颜色"
        case .code: return "代码"
        }
    }

    public var symbolName: String {
        switch self {
        case .text: return "doc.plaintext"
        case .rtf: return "doc.richtext"
        case .html: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .file: return "doc"
        case .link: return "link"
        case .color: return "paintpalette"
        case .code: return "terminal"
        }
    }
}
