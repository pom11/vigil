import Foundation

/// Errors raised while parsing an ISAPI document. A parse either produces a
/// complete model or throws — never a partly-filled struct.
public enum ISAPIParseError: Error, Equatable, CustomStringConvertible {
    /// The bytes are not well-formed XML (`XMLParser` reported a fatal error).
    case malformedXML(String)
    /// Well-formed XML, but a required element is absent. The detail is the
    /// element name (or a short description of the missing piece).
    case missingElement(String)
    /// Well-formed XML, but a numeric element could not be read as an integer.
    case badValue(field: String, raw: String)
    /// Two lists that must cover the same channels have different lengths.
    case countMismatch(expected: Int, actual: Int)

    public var description: String {
        switch self {
        case .malformedXML(let detail): return "malformed XML: \(detail)"
        case .missingElement(let name): return "missing element: \(name)"
        case .badValue(let field, let raw): return "bad value for \(field): \(raw)"
        case .countMismatch(let expected, let actual):
            return "count mismatch: expected \(expected), got \(actual)"
        }
    }
}

/// SAX visitor. Implementations ignore what they do not need; a parse throws
/// out of `visit` to abort.
protocol ISAXIXMLVisitor: AnyObject {
    func open(_ name: String, attributes: [String: String]) throws
    func text(_ chars: String) throws
    func close(_ name: String) throws
}

extension ISAXIXMLVisitor {
    func open(_ name: String, attributes: [String: String]) throws {}
    func text(_ chars: String) throws {}
    func close(_ name: String) throws {}
}

/// Namespace-agnostic SAX front end. Every element arrives by its LOCAL name —
/// a prefixed, a namespaced and a bare document are the same element stream —
/// which is what lets one parser serve both the `xmlns` and the no-`xmlns`
/// variants real Hikvision firmware emits.
///
/// The `version` attribute on the root element is deliberately not surfaced
/// yet; no model field keys off it.
final class ISAXIXMLDocument: NSObject, XMLParserDelegate {
    private let visitor: ISAXIXMLVisitor
    private var parserError: Error?
    private var textBuffer = ""

    init(visitor: ISAXIXMLVisitor) {
        self.visitor = visitor
    }

    /// Parse `data` end to end. Throws `ISAPIParseError.malformedXML` when the
    /// document itself is broken.
    static func parse(_ data: Data, visitor: ISAXIXMLVisitor) throws {
        let doc = ISAXIXMLDocument(visitor: visitor)
        let parser = XMLParser(data: data)
        parser.delegate = doc
        // Apple's XMLParser routes to libxml2 with external-entity loading
        // disabled by default, so a device document carrying a DOCTYPE or an
        // external DTD cannot cause any network access from this process.
        let finished = parser.parse()
        if !finished {
            let detail = parser.parserError?.localizedDescription ?? "unknown parser error"
            throw ISAPIParseError.malformedXML(detail)
        }
        if let thrown = doc.parserError { throw thrown }
    }

    private func flushText() throws {
        let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        textBuffer = ""
        if !trimmed.isEmpty { try visitor.text(trimmed) }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard parserError == nil else { return }
        do {
            try flushText()
            try visitor.open(elementName, attributes: attributeDict)
        } catch {
            parserError = error
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard parserError == nil else { return }
        textBuffer += string
    }

    func parser(_ parser: XMLParser, foundIgnorableWhitespace whitespaceString: String) {
        guard parserError == nil else { return }
        textBuffer += whitespaceString
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard parserError == nil else { return }
        do {
            try flushText()
            try visitor.close(elementName)
        } catch {
            parserError = error
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        if parserError == nil { parserError = parseError }
    }
}
