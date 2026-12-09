import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

final class XMLNode {
    let name: String
    var text = ""
    var children: [XMLNode] = []
    init(_ name: String) { self.name = name }
    func child(_ name: String) -> XMLNode? { children.first { $0.name == name } }
    var value: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    func find(_ name: String) -> XMLNode? {
        if self.name == name { return self }
        for child in children {
            if let match = child.find(name) { return match }
        }
        return nil
    }
}

final class XMLTree: NSObject, XMLParserDelegate {
    let root = XMLNode("")
    private var stack: [XMLNode] = []

    static func parse(_ data: Data) throws -> XMLNode {
        let tree = XMLTree()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = true
        parser.delegate = tree
        tree.stack = [tree.root]
        guard parser.parse(), !tree.root.children.isEmpty else {
            throw RendererError.invalid(L10n.text("Couldn't read the response from the TV."))
        }
        return tree.root
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        guard stack.count < 64 else { parser.abortParsing(); return }
        let node = XMLNode(elementName)
        stack.last?.children.append(node)
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { stack.last?.text += String(decoding: data, as: UTF8.self) }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) { stack.removeLast() }
}
