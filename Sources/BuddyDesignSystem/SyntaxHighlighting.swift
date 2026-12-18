//
//  SyntaxHighlighting.swift
//  BuddyDesignSystem
//

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif
import Highlightr
import LRUCache
import SwiftUI

/// Shared, read-only code previews. Callers choose their own font and background.
public enum SyntaxHighlighter {
    public static func highlight(_ source: String, language: String?, dark: Bool) async -> AttributedString {
        await HighlightrEngine.shared.highlight(source, language: language, dark: dark) ?? AttributedString(source)
    }

    /// Return nil when the caller should copy plain text only.
    public static func rtf(_ source: String, language: String?, dark: Bool) async -> Data? {
        await HighlightrEngine.shared.rtf(source, language: language, dark: dark)
    }
}

/// Serialize the JavaScript runtime and its mutable theme off the main actor.
actor HighlightrEngine {
    static let shared = HighlightrEngine()
    static let cacheLimit = 64

    private let highlightr = Highlightr()
    private lazy var languages = Set(highlightr?.supportedLanguages() ?? [])
    private var currentTheme: String?
    private let cache = LRUCache<CacheKey, AttributedString>(totalCostLimit: 500_000, countLimit: cacheLimit)

    // Swift String equality treats canonically equivalent spellings as equal.
    // A code preview must preserve the original bytes, even on cache hits.
    private struct CacheKey: Hashable, Sendable {
        let contents: Data
        let language: String
    }

    private func languageName(_ hint: String?) -> String? {
        guard let hint = hint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !hint.isEmpty else { return nil }
        let name = Self.aliases[hint] ?? hint
        return name != "plaintext" && languages.contains(name) ? name : nil
    }

    private static let aliases = [
        "python2": "python", "python3": "python", "py": "python", "py3": "python",
        "nodejs": "javascript", "node": "javascript", "node.js": "javascript", "js": "javascript",
        "ts": "typescript", "golang": "go", "rb": "ruby", "c++": "cpp", "cplusplus": "cpp",
        "c#": "csharp", "cs": "csharp", "objective-c": "objectivec", "objective_c": "objectivec",
        "objc": "objectivec", "mysql": "sql", "postgresql": "sql", "postgres": "sql",
        "tsql": "sql", "plsql": "sql", "shell": "bash", "sh": "bash", "f#": "fsharp", "html": "xml"
    ]

    private func render(_ source: String, as name: String) -> NSAttributedString? {
        guard !Task.isCancelled,
              let result = highlightr?.highlight(source, as: name, fastRender: true),
              result.string.utf8.elementsEqual(source.utf8) else { return nil }
        return result
    }

    func highlight(_ source: String, language: String?, dark: Bool) -> AttributedString? {
        guard source.count <= 40_000, let name = languageName(language) else { return nil }
        applyTheme(dark: dark)
        let key = CacheKey(contents: Data(source.utf8), language: name)
        if let hit = cache.value(forKey: key) { return hit }
        guard let rendered = render(source, as: name) else { return nil }
        let result = Self.foregroundOnly(rendered)
        cache.setValue(result, forKey: key, cost: key.contents.count)
        return result
    }

    func rtf(_ source: String, language: String?, dark: Bool) -> Data? {
        guard source.count <= 40_000, let name = languageName(language) else { return nil }
        applyTheme(dark: dark)
        guard let rendered = render(source, as: name) else { return nil }
        let mutable = NSMutableAttributedString(attributedString: rendered)
        let full = NSRange(location: 0, length: mutable.length)
        mutable.addAttribute(.font, value: PlatformFont.monospaced(ofSize: 12, weight: .regular), range: full)
        return try? mutable.data(from: full,
                                 documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    /// Switch Highlightr's theme to match the current appearance, only when it
    /// actually changed (the swap reparses the theme CSS).
    private func applyTheme(dark: Bool) {
        let themeName = dark ? "atom-one-dark" : "xcode"
        if currentTheme != themeName {
            _ = highlightr?.setTheme(to: themeName)
            currentTheme = themeName
            cache.removeAll()
        }
    }

    var cachedResultCount: Int { cache.count }

    func containsCachedResult(_ source: String, language: String?, dark: Bool) -> Bool {
        guard currentTheme == (dark ? "atom-one-dark" : "xcode"), let name = languageName(language) else { return false }
        return cache.hasValue(forKey: CacheKey(contents: Data(source.utf8), language: name))
    }

    private nonisolated static func foregroundOnly(_ attributed: NSAttributedString) -> AttributedString {
        var out = AttributedString()
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.foregroundColor, in: fullRange) { value, range, _ in
            var piece = AttributedString(attributed.attributedSubstring(from: range).string)
            if let color = value as? PlatformColor {
                piece.foregroundColor = Color(platformColor: color)
            }
            out.append(piece)
        }
        return out
    }
}
