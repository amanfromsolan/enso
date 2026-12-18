import Foundation

/// Turns the release-notes HTML from a Sparkle appcast item back into
/// WhatsNewSheet sections.
///
/// The happy path is the strict <h2>/<ul><li>/<p> subset our own release
/// pipeline emits (script/release_notes.py): <li> is a bulleted item, <p>
/// a paragraph shown without a bullet. But this end never assumes it:
/// unknown tags are flattened to their text, stray prose becomes a
/// paragraph (in an untitled section if it precedes every heading), HTML
/// entities are tolerated, and input that isn't
/// parseable XML at all falls back to stripping tags — so a hand-edited
/// or future-format appcast degrades to plain readable text instead of
/// breaking the sheet. Returns nil only when nothing displayable is left,
/// which callers should treat as "don't show the popup".
enum ReleaseNotesParser {
    static func parse(html: String, version: String) -> WhatsNewSheet.Content? {
        let sections = structured(html) ?? strippedFallback(html)

        let displayable = sections
            .map { WhatsNewSheet.Content.Section(title: $0.title, items: $0.items) }
            .filter { !$0.items.isEmpty }
        guard !displayable.isEmpty else { return nil }

        return WhatsNewSheet.Content(version: version, sections: displayable)
    }

    // MARK: - Structured pass (XML walk)

    private typealias Item = WhatsNewSheet.Content.Item
    private typealias RawSection = (title: String, items: [Item])

    private static func structured(_ html: String) -> [RawSection]? {
        // XMLParser chokes on HTML-only entities; normalize the common
        // ones (and any fragment needs a single root).
        var normalized = html
        for (entity, plain) in htmlEntities {
            normalized = normalized.replacingOccurrences(of: entity, with: plain)
        }
        let wrapped = "<notes>\(normalized)</notes>"

        let collector = Collector()
        let parser = XMLParser(data: Data(wrapped.utf8))
        parser.delegate = collector
        guard parser.parse() else { return nil }
        return collector.sections
    }

    /// Collects h2/h3 headings as section boundaries and li/p contents as
    /// items; text inside any other tag flows through untouched, so
    /// inline markup like <b> flattens to its words. Rebuild the two inline
    /// forms the sheet understands: `code` and [label](url).
    private final class Collector: NSObject, XMLParserDelegate {
        var sections: [RawSection] = []
        private var buffer = ""
        /// In-flight <a>: its href and where in the buffer its label began.
        private var anchorHref: String?
        private var anchorStartOffset: Int?

        func parser(
            _ parser: XMLParser, didStartElement name: String,
            namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String]
        ) {
            switch name.lowercased() {
            case "h1", "h2", "h3", "li", "p":
                flushStrayText()
            case "br":
                buffer += " "
            case "code":
                buffer += "`"
            case "a":
                // Nested anchors collapse into the outer one.
                if anchorHref == nil {
                    anchorHref = attributes["href"]
                    anchorStartOffset = buffer.count
                }
            default:
                break
            }
        }

        func parser(
            _ parser: XMLParser, didEndElement name: String,
            namespaceURI: String?, qualifiedName: String?
        ) {
            switch name.lowercased() {
            case "h1", "h2", "h3":
                let title = collapsed(buffer)
                if !title.isEmpty {
                    sections.append((title: title, items: []))
                }
                buffer = ""
            case "li":
                appendItem(.bullet(collapsed(buffer)))
                buffer = ""
            case "p":
                appendItem(.paragraph(collapsed(buffer)))
                buffer = ""
            case "code":
                buffer += "`"
            case "a":
                // The offset guard drops a stale anchor whose buffer was
                // flushed mid-tag (malformed input) instead of mislinking.
                if let href = anchorHref, let start = anchorStartOffset,
                   !href.isEmpty, start <= buffer.count {
                    let labelStart = buffer.index(buffer.startIndex, offsetBy: start)
                    let label = String(buffer[labelStart...])
                    if !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        buffer.replaceSubrange(labelStart..., with: "[\(label)](\(href))")
                    }
                }
                anchorHref = nil
                anchorStartOffset = nil
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            buffer += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            buffer += String(data: CDATABlock, encoding: .utf8) ?? ""
        }

        func parserDidEndDocument(_ parser: XMLParser) {
            flushStrayText()
        }

        /// Text sitting outside any h2/li/p (an intro line without tags,
        /// say) still deserves to show — file it as a paragraph.
        private func flushStrayText() {
            appendItem(.paragraph(collapsed(buffer)))
            buffer = ""
        }

        private func appendItem(_ item: Item) {
            guard !item.text.isEmpty else { return }
            if sections.isEmpty {
                sections.append((title: "", items: []))
            }
            sections[sections.count - 1].items.append(item)
        }
    }

    // MARK: - Fallback pass (tag strip)

    private static func strippedFallback(_ html: String) -> [RawSection] {
        var text = html.replacingOccurrences(
            of: "<[^>]*>", with: "\n", options: .regularExpression
        )
        for (entity, plain) in htmlEntities + xmlEntities {
            text = text.replacingOccurrences(of: entity, with: plain)
        }
        let items = text
            .components(separatedBy: .newlines)
            .map { collapsed($0) }
            .filter { !$0.isEmpty }
            .map { Item.bullet($0) }
        return [(title: "", items: items)]
    }

    // MARK: - Shared helpers

    private static let htmlEntities: [(String, String)] = [
        ("&nbsp;", " "), ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"),
        ("&lsquo;", "\u{2018}"), ("&rsquo;", "\u{2019}"),
        ("&ldquo;", "\u{201C}"), ("&rdquo;", "\u{201D}")
    ]

    private static let xmlEntities: [(String, String)] = [
        ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"),
        ("&amp;", "&")  // last, so it can't re-expand the others
    ]

    private static func collapsed(_ text: String) -> String {
        // Collapse HTML indentation, but preserve literal spaces in commands.
        text.replacing(/`[^`]+`|\s+/) { match in
            match.0.first == "`" ? match.0 : " "
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
