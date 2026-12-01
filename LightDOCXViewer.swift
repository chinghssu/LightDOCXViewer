import Cocoa
import Quartz
import UniformTypeIdentifiers

/// Stores the full-resolution image so copying never uses the reduced display preview.
final class DocumentImageAttachment: NSTextAttachment {
    let originalImage: NSImage

    /// Creates an attachment scaled for reading while retaining the original pixels.
    init(image: NSImage, maxWidth: CGFloat = 760) {
        self.originalImage = image
        super.init(data: nil, ofType: nil)
        let source = image.size
        let scale = source.width > 0 ? min(1, maxWidth / source.width) : 1
        self.image = image
        self.bounds = CGRect(x: 0, y: 0, width: source.width * scale, height: source.height * scale)
    }

    /// Required for NSCoding-based attachment initialization; unused in normal opening.
    required init?(coder: NSCoder) { return nil }
}

/// Parses document relationships and records image paths keyed by relationship ID.
final class RelationshipsParser: NSObject, XMLParserDelegate {
    private(set) var paths: [String: String] = [:]
    private let typeSuffix: String

    /// Filters relationships by Type suffix: "/image" for pictures, "/slide" for PPTX slides.
    init(typeSuffix: String = "/image") {
        self.typeSuffix = typeSuffix
        super.init()
    }

    /// Extracts only matching relationships from start tags, ignoring unsupported targets.
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        guard elementName == "Relationship" || elementName.hasSuffix(":Relationship"),
              let type = attributeDict["Type"], type.hasSuffix(typeSuffix),
              let id = attributeDict["Id"], let target = attributeDict["Target"],
              attributeDict["TargetMode"] != "External" else { return }
        paths[id] = target
    }
}

/// Converts the main WordprocessingML document into ordered text and image events.
final class DocumentXMLParser: NSObject, XMLParserDelegate {
    enum Event { case text(String), image(String), lineBreak }
    private(set) var events: [Event] = []
    private var collectingText = false
    private var textBuffer = ""
    private var inParagraph = false

    /// Begins collecting paragraphs, text runs, embedded image references, and line breaks.
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "w:p": inParagraph = true
        case "w:t": collectingText = true; textBuffer = ""
        case "w:tab": if inParagraph { events.append(.text("\t")) }
        case "w:br", "w:cr": if inParagraph { events.append(.text("\n")) }
        case "a:blip":
            if inParagraph, let id = attributeDict["r:embed"] { events.append(.image(id)) }
        default: break
        }
    }

    /// Accumulates character chunks, which XMLParser may split arbitrarily.
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if collectingText { textBuffer += string }
    }

    /// Finalizes text spans and paragraph boundaries in original document order.
    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "w:t":
            if !textBuffer.isEmpty { events.append(.text(textBuffer)) }
            textBuffer = ""; collectingText = false
        case "w:p": events.append(.lineBreak); inParagraph = false
        default: break
        }
    }
}

/// Extracts a DOCX using macOS's built-in ditto and renders only its inline reading order.
enum DOCXReader {
    enum ReaderError: LocalizedError {
        case missingDocument, missingPresentation, invalidXML(String), extractionFailed(String)
        var errorDescription: String? {
            switch self {
            case .missingDocument: return "word/document.xml was not found in the DOCX."
            case .missingPresentation: return "ppt/presentation.xml was not found in the PPTX."
            case .invalidXML(let name): return "Unable to parse document content: \(name)"
            case .extractionFailed(let message): return "Unable to extract file: \(message)"
            }
        }
    }

    /// Opens a DOCX archive and returns attributed content with original images attached.
    static func read(_ url: URL) throws -> NSAttributedString {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try extract(url, to: root)

        let documentURL = root.appendingPathComponent("word/document.xml")
        guard let documentData = try? Data(contentsOf: documentURL) else { throw ReaderError.missingDocument }
        let documentParser = DocumentXMLParser()
        let xml = XMLParser(data: documentData)
        xml.delegate = documentParser
        guard xml.parse() else { throw ReaderError.invalidXML(xml.parserError?.localizedDescription ?? "document.xml") }

        let relationships = relationships(at: root.appendingPathComponent("word/_rels/document.xml.rels"))

        let output = NSMutableAttributedString(string: "")
        let normal: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16),
            .foregroundColor: NSColor.textColor
        ]
        let imageBase = root.appendingPathComponent("word", isDirectory: true).standardizedFileURL
        for event in documentParser.events {
            switch event {
            case .text(let text): output.append(NSAttributedString(string: text, attributes: normal))
            case .lineBreak: output.append(NSAttributedString(string: "\n", attributes: normal))
            case .image(let relationshipID):
                guard let target = relationships[relationshipID] else { continue }
                let candidate = imageBase.appendingPathComponent(target).standardizedFileURL
                guard candidate.path.hasPrefix(imageBase.path + "/"),
                      let image = NSImage(contentsOf: candidate) else { continue }
                let attachment = DocumentImageAttachment(image: image)
                output.append(NSAttributedString(attachment: attachment))
            }
        }
        return output
    }

    /// Parses a .rels file; a missing or invalid file yields no relationships.
    static func relationships(at url: URL, typeSuffix: String = "/image") -> [String: String] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let parser = RelationshipsParser(typeSuffix: typeSuffix)
        let xml = XMLParser(data: data)
        xml.delegate = parser
        return xml.parse() ? parser.paths : [:]
    }

    /// Resolves a relationship target and rejects paths that escape allowedRoot.
    static func resolve(_ target: String, base: URL, allowedRoot: URL, packageRoot: URL) -> URL? {
        let candidate = (target.hasPrefix("/") ? packageRoot.appendingPathComponent(String(target.dropFirst()))
                                               : base.appendingPathComponent(target)).standardizedFileURL
        return candidate.path.hasPrefix(allowedRoot.path + "/") ? candidate : nil
    }

    /// Extracts the ZIP container using macOS's built-in ditto.
    static func extract(_ url: URL, to root: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", url.path, root.path]
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "Unknown error"
            throw ReaderError.extractionFailed(message)
        }
    }
}

// MARK: - PPTX

/// One positioned element on a slide, measured in slide points (1/72 inch).
struct SlideItem {
    enum Content {
        case text(NSAttributedString, insets: NSEdgeInsets, anchor: String, wrap: Bool)
        case image(NSImage)
    }
    var frame: CGRect
    var content: Content
    var bordered = false
}

struct Slide { var items: [SlideItem] = [] }

/// A parsed presentation: slide size in points plus slides in presentation order.
struct Deck {
    var size: CGSize
    var slides: [Slide]
}

private extension XMLElement {
    /// First direct child with the given qualified name, such as "p:spPr".
    func child(_ name: String) -> XMLElement? {
        children?.first { $0.name == name } as? XMLElement
    }

    /// Direct child elements, optionally filtered by qualified name.
    func childElements(_ name: String? = nil) -> [XMLElement] {
        (children ?? []).compactMap { $0 as? XMLElement }.filter { name == nil || $0.name == name }
    }

    /// Follows a chain of direct children.
    func path(_ names: String...) -> XMLElement? {
        var element: XMLElement? = self
        for name in names { element = element?.child(name) }
        return element
    }

    func attr(_ name: String) -> String? { attribute(forName: name)?.stringValue }

    func number(_ name: String) -> CGFloat? { attr(name).flatMap { Double($0) }.map { CGFloat($0) } }
}

/// Maps child EMU coordinates into slide EMU coordinates, composed through nested groups.
private struct EMUTransform {
    var sx: CGFloat = 1, sy: CGFloat = 1, tx: CGFloat = 0, ty: CGFloat = 0

    func apply(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * sx + tx, y: rect.minY * sy + ty, width: rect.width * sx, height: rect.height * sy)
    }

    /// Adds a group's child coordinate space (a:off/a:ext vs a:chOff/a:chExt).
    func entering(group xfrm: XMLElement) -> EMUTransform {
        guard let off = xfrm.child("a:off"), let ext = xfrm.child("a:ext") else { return self }
        let chOff = xfrm.child("a:chOff"), chExt = xfrm.child("a:chExt")
        let scaleX = (chExt?.number("cx")).flatMap { $0 > 0 ? (ext.number("cx") ?? 0) / $0 : nil } ?? 1
        let scaleY = (chExt?.number("cy")).flatMap { $0 > 0 ? (ext.number("cy") ?? 0) / $0 : nil } ?? 1
        let localX = (off.number("x") ?? 0) - (chOff?.number("x") ?? 0) * scaleX
        let localY = (off.number("y") ?? 0) - (chOff?.number("y") ?? 0) * scaleY
        return EMUTransform(sx: sx * scaleX, sy: sy * scaleY, tx: sx * localX + tx, ty: sy * localY + ty)
    }
}

/// A placeholder on a slide layout or master whose position and styles slides inherit.
private struct PlaceholderInfo {
    let type: String
    let idx: String?
    let frame: CGRect?
    let lstStyle: XMLElement?
    let bodyPr: XMLElement?
}

/// Reads a PPTX into positioned slide items without recreating themes or backgrounds.
enum PPTXReader {
    static let emuPerPoint: CGFloat = 12700

    /// Opens a PPTX archive and returns its slides with absolute item positions.
    static func read(_ url: URL) throws -> Deck {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try DOCXReader.extract(url, to: root)

        let ppt = root.appendingPathComponent("ppt", isDirectory: true).standardizedFileURL
        guard let presentation = loadXML(ppt.appendingPathComponent("presentation.xml")) else {
            throw DOCXReader.ReaderError.missingPresentation
        }
        let sizeElement = presentation.child("p:sldSz")
        let size = CGSize(width: (sizeElement?.number("cx") ?? 9_144_000) / emuPerPoint,
                          height: (sizeElement?.number("cy") ?? 6_858_000) / emuPerPoint)
        let slideTargets = DOCXReader.relationships(at: ppt.appendingPathComponent("_rels/presentation.xml.rels"),
                                                    typeSuffix: "/slide")
        let slideIDs = presentation.child("p:sldIdLst")?.childElements("p:sldId").compactMap { $0.attr("r:id") } ?? []

        var slides: [Slide] = []
        for id in slideIDs {
            guard let target = slideTargets[id],
                  let slideURL = DOCXReader.resolve(target, base: ppt, allowedRoot: ppt, packageRoot: root),
                  let slideXML = loadXML(slideURL) else { continue }
            var builder = SlideBuilder(slideURL: slideURL, ppt: ppt, root: root,
                                       defaultTextStyle: presentation.child("p:defaultTextStyle"))
            slides.append(builder.build(slideXML))
        }
        return Deck(size: size, slides: slides)
    }

    /// Parses an XML part without resolving external entities.
    static func loadXML(_ url: URL) -> XMLElement? {
        guard let data = try? Data(contentsOf: url),
              let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) else { return nil }
        return document.rootElement()
    }

    /// Location of a part's relationships file, e.g. slides/_rels/slide1.xml.rels.
    static func relsURL(for part: URL) -> URL {
        part.deletingLastPathComponent().appendingPathComponent("_rels/\(part.lastPathComponent).rels")
    }
}

/// Converts one slide's shape tree into positioned items, inheriting layout and master placeholders.
private struct SlideBuilder {
    let slideURL: URL, ppt: URL, root: URL
    let defaultTextStyle: XMLElement?
    private var images: [String: String] = [:]
    private var layoutPlaceholders: [PlaceholderInfo] = []
    private var masterPlaceholders: [PlaceholderInfo] = []
    private var masterTextStyles: XMLElement?
    /// Theme font references such as "+mn-lt" mapped to typeface names.
    private var themeFonts: [String: String] = [:]
    private var items: [SlideItem] = []

    init(slideURL: URL, ppt: URL, root: URL, defaultTextStyle: XMLElement?) {
        self.slideURL = slideURL; self.ppt = ppt; self.root = root
        self.defaultTextStyle = defaultTextStyle
        let slideRels = PPTXReader.relsURL(for: slideURL)
        images = DOCXReader.relationships(at: slideRels)
        guard let layoutTarget = DOCXReader.relationships(at: slideRels, typeSuffix: "/slideLayout").values.first,
              let layoutURL = DOCXReader.resolve(layoutTarget, base: slideURL.deletingLastPathComponent(),
                                                 allowedRoot: ppt, packageRoot: root),
              let layout = PPTXReader.loadXML(layoutURL) else { return }
        layoutPlaceholders = Self.placeholders(in: layout)
        guard let masterTarget = DOCXReader.relationships(at: PPTXReader.relsURL(for: layoutURL),
                                                          typeSuffix: "/slideMaster").values.first,
              let masterURL = DOCXReader.resolve(masterTarget, base: layoutURL.deletingLastPathComponent(),
                                                 allowedRoot: ppt, packageRoot: root),
              let master = PPTXReader.loadXML(masterURL) else { return }
        masterPlaceholders = Self.placeholders(in: master)
        masterTextStyles = master.child("p:txStyles")
        guard let themeTarget = DOCXReader.relationships(at: PPTXReader.relsURL(for: masterURL),
                                                         typeSuffix: "/theme").values.first,
              let themeURL = DOCXReader.resolve(themeTarget, base: masterURL.deletingLastPathComponent(),
                                                allowedRoot: ppt, packageRoot: root),
              let fontScheme = PPTXReader.loadXML(themeURL)?.path("a:themeElements", "a:fontScheme") else { return }
        for (prefix, name) in [("+mj", "a:majorFont"), ("+mn", "a:minorFont")] {
            themeFonts[prefix + "-lt"] = fontScheme.path(name, "a:latin")?.attr("typeface")
            themeFonts[prefix + "-ea"] = fontScheme.path(name, "a:ea")?.attr("typeface")
        }
    }

    mutating func build(_ slide: XMLElement) -> Slide {
        if let tree = slide.path("p:cSld", "p:spTree") { walk(tree, EMUTransform()) }
        return Slide(items: items)
    }

    // MARK: Placeholders

    private static func placeholders(in part: XMLElement) -> [PlaceholderInfo] {
        guard let tree = part.path("p:cSld", "p:spTree") else { return [] }
        return tree.childElements().compactMap { shape in
            let nvPr = shape.name == "p:pic" ? shape.path("p:nvPicPr", "p:nvPr") : shape.path("p:nvSpPr", "p:nvPr")
            guard let ph = nvPr?.child("p:ph") else { return nil }
            return PlaceholderInfo(type: ph.attr("type") ?? "obj", idx: ph.attr("idx"),
                                   frame: rect(shape.path("p:spPr", "a:xfrm")),
                                   lstStyle: shape.path("p:txBody", "a:lstStyle"),
                                   bodyPr: shape.path("p:txBody", "a:bodyPr"))
        }
    }

    /// Masters only define title, body and footer-like placeholders.
    private static func masterType(_ type: String) -> String {
        switch type {
        case "ctrTitle": return "title"
        case "subTitle", "obj": return "body"
        default: return type
        }
    }

    /// Returns the matching layout placeholder, then master placeholder.
    private func inherited(_ ph: XMLElement?) -> [PlaceholderInfo] {
        guard let ph = ph else { return [] }
        let type = ph.attr("type") ?? "obj", idx = ph.attr("idx")
        var result: [PlaceholderInfo] = []
        let layoutMatch = layoutPlaceholders.first { idx != nil && $0.idx == idx }
            ?? layoutPlaceholders.first { $0.type == type }
        if let match = layoutMatch { result.append(match) }
        let wanted = Self.masterType(layoutMatch?.type ?? type)
        if let match = masterPlaceholders.first(where: { Self.masterType($0.type) == wanted }) { result.append(match) }
        return result
    }

    private static func rect(_ xfrm: XMLElement?) -> CGRect? {
        guard let off = xfrm?.child("a:off"), let ext = xfrm?.child("a:ext") else { return nil }
        return CGRect(x: off.number("x") ?? 0, y: off.number("y") ?? 0,
                      width: ext.number("cx") ?? 0, height: ext.number("cy") ?? 0)
    }

    /// Own transform, else the inherited placeholder position, converted to slide points.
    private func frame(_ xfrm: XMLElement?, _ inherited: [PlaceholderInfo], _ transform: EMUTransform) -> CGRect? {
        guard let emu = Self.rect(xfrm) ?? inherited.lazy.compactMap({ $0.frame }).first else { return nil }
        let r = transform.apply(emu), k = PPTXReader.emuPerPoint
        return CGRect(x: r.minX / k, y: r.minY / k, width: r.width / k, height: r.height / k)
    }

    // MARK: Shape tree

    private mutating func walk(_ tree: XMLElement, _ transform: EMUTransform) {
        for element in tree.childElements() {
            switch element.name {
            case "p:sp": addShape(element, transform)
            case "p:pic": addPicture(element, transform)
            case "p:grpSp":
                let inner = element.path("p:grpSpPr", "a:xfrm").map { transform.entering(group: $0) } ?? transform
                walk(element, inner)
            case "p:graphicFrame": addTable(element, transform)
            default: break
            }
        }
    }

    private mutating func addShape(_ shape: XMLElement, _ transform: EMUTransform) {
        let ph = shape.path("p:nvSpPr", "p:nvPr", "p:ph")
        let parents = inherited(ph)
        guard let frame = frame(shape.path("p:spPr", "a:xfrm"), parents, transform) else { return }
        if let fill = shape.path("p:spPr", "a:blipFill"), let blip = fill.child("a:blip") {
            addImage(blip, frame, crop: fill.child("a:srcRect"))
        }
        guard let body = shape.child("p:txBody") else { return }

        let textStyle: XMLElement?
        if ph == nil {
            textStyle = defaultTextStyle
        } else {
            switch Self.masterType(parents.first?.type ?? ph?.attr("type") ?? "obj") {
            case "title": textStyle = masterTextStyles?.child("p:titleStyle")
            case "body": textStyle = masterTextStyles?.child("p:bodyStyle")
            default: textStyle = masterTextStyles?.child("p:otherStyle")
            }
        }
        let styles = ([body.child("a:lstStyle")] + parents.map { $0.lstStyle } + [textStyle]).compactMap { $0 }
        let bodyPrs = ([body.child("a:bodyPr")] + parents.map { $0.bodyPr }).compactMap { $0 }
        func inset(_ name: String, _ fallback: CGFloat) -> CGFloat {
            bodyPrs.lazy.compactMap { $0.number(name) }.first.map { $0 / PPTXReader.emuPerPoint } ?? fallback
        }
        let insets = NSEdgeInsets(top: inset("tIns", 3.6), left: inset("lIns", 7.2),
                                  bottom: inset("bIns", 3.6), right: inset("rIns", 7.2))
        let anchor = bodyPrs.lazy.compactMap { $0.attr("anchor") }.first ?? "t"
        let wrap = bodyPrs.lazy.compactMap { $0.attr("wrap") }.first != "none"
        let fontScale = (body.path("a:bodyPr", "a:normAutofit")?.number("fontScale") ?? 100_000) / 100_000
        let text = Self.attributedText(body, styles: styles, fontScale: fontScale, fonts: themeFonts)
        guard text.length > 0 else { return }
        items.append(SlideItem(frame: frame, content: .text(text, insets: insets, anchor: anchor, wrap: wrap)))
    }

    private mutating func addPicture(_ picture: XMLElement, _ transform: EMUTransform) {
        let parents = inherited(picture.path("p:nvPicPr", "p:nvPr", "p:ph"))
        guard let frame = frame(picture.path("p:spPr", "a:xfrm"), parents, transform),
              let fill = picture.child("p:blipFill"), let blip = fill.child("a:blip") else { return }
        addImage(blip, frame, crop: fill.child("a:srcRect"))
    }

    private mutating func addImage(_ blip: XMLElement, _ frame: CGRect, crop: XMLElement?) {
        guard let id = blip.attr("r:embed"), let target = images[id],
              let url = DOCXReader.resolve(target, base: slideURL.deletingLastPathComponent(),
                                           allowedRoot: ppt, packageRoot: root),
              let image = NSImage(contentsOf: url) else { return }
        items.append(SlideItem(frame: frame, content: .image(crop.map { Self.cropped(image, $0) } ?? image)))
    }

    /// Applies a:srcRect (l/t/r/b in 1/100000 of the image) at full pixel resolution.
    private static func cropped(_ image: NSImage, _ crop: XMLElement) -> NSImage {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        func fraction(_ name: String) -> CGFloat { min(1, max(0, (crop.number(name) ?? 0) / 100_000)) }
        let width = CGFloat(cgImage.width), height = CGFloat(cgImage.height)
        let rect = CGRect(x: width * fraction("l"), y: height * fraction("t"),
                          width: width * (1 - fraction("l") - fraction("r")),
                          height: height * (1 - fraction("t") - fraction("b"))).integral
        guard rect.width >= 1, rect.height >= 1, let result = cgImage.cropping(to: rect) else { return image }
        return NSImage(cgImage: result, size: NSSize(width: image.size.width * rect.width / width,
                                                     height: image.size.height * rect.height / height))
    }

    /// Lays table cells out from grid column widths; rows grow to fit their text like PowerPoint does.
    /// Charts and SmartArt graphic frames are skipped.
    private mutating func addTable(_ graphicFrame: XMLElement, _ transform: EMUTransform) {
        guard let box = Self.rect(graphicFrame.child("p:xfrm")),
              let table = graphicFrame.path("a:graphic", "a:graphicData", "a:tbl") else { return }
        let widths = table.child("a:tblGrid")?.childElements("a:gridCol").map { $0.number("w") ?? 0 } ?? []
        let rows = table.childElements("a:tr")
        var heights = rows.map { $0.number("h") ?? 0 }
        let k = PPTXReader.emuPerPoint

        typealias Cell = (row: Int, x: CGFloat, width: CGFloat, rowSpan: Int,
                          text: NSAttributedString, insets: NSEdgeInsets, anchor: String)
        var cells: [Cell] = []
        for (rowIndex, row) in rows.enumerated() {
            var x = box.minX
            for (column, cell) in row.childElements("a:tc").enumerated() where column < widths.count {
                defer { x += widths[column] }
                if cell.attr("hMerge") == "1" || cell.attr("vMerge") == "1" { continue }
                let span = max(1, Int(cell.attr("gridSpan") ?? "1") ?? 1)
                let rowSpan = min(rows.count - rowIndex, max(1, Int(cell.attr("rowSpan") ?? "1") ?? 1))
                let properties = cell.child("a:tcPr")
                func margin(_ name: String, _ fallback: CGFloat) -> CGFloat { (properties?.number(name) ?? fallback) / k }
                let insets = NSEdgeInsets(top: margin("marT", 45_720), left: margin("marL", 91_440),
                                          bottom: margin("marB", 45_720), right: margin("marR", 91_440))
                let text = cell.child("a:txBody").map {
                    Self.attributedText($0, styles: [$0.child("a:lstStyle"), defaultTextStyle].compactMap { $0 },
                                        fontScale: 1, fonts: themeFonts)
                } ?? NSAttributedString()
                cells.append((rowIndex, x, widths[column..<min(widths.count, column + span)].reduce(0, +),
                              rowSpan, text, insets, properties?.attr("anchor") ?? "t"))
            }
        }

        // Grow rows (in EMU) so each cell's measured text plus margins fits; spanning cells extend their last row.
        for cell in cells.sorted(by: { $0.rowSpan < $1.rowSpan }) where cell.text.length > 0 {
            let textWidth = max(1, cell.width * transform.sx / k - cell.insets.left - cell.insets.right)
            let needed = (SlideCanvasView.textHeight(cell.text, width: textWidth)
                          + cell.insets.top + cell.insets.bottom) * k / max(transform.sy, 0.0001)
            let spanned = cell.row..<(cell.row + cell.rowSpan)
            let available = heights[spanned].reduce(0, +)
            if needed > available { heights[spanned.upperBound - 1] += needed - available }
        }

        var rowTops: [CGFloat] = []
        var y = box.minY
        for height in heights { rowTops.append(y); y += height }
        for cell in cells {
            let height = heights[cell.row..<(cell.row + cell.rowSpan)].reduce(0, +)
            let r = transform.apply(CGRect(x: cell.x, y: rowTops[cell.row], width: cell.width, height: height))
            let frame = CGRect(x: r.minX / k, y: r.minY / k, width: r.width / k, height: r.height / k)
            items.append(SlideItem(frame: frame, content: .text(cell.text, insets: cell.insets,
                                                                anchor: cell.anchor, wrap: true),
                                   bordered: true))
        }
    }

    // MARK: Text

    /// Builds paragraphs from a:txBody, cascading paragraph and run defaults through the given list styles.
    private static func attributedText(_ body: XMLElement, styles: [XMLElement], fontScale: CGFloat,
                                       fonts: [String: String]) -> NSAttributedString {
        let output = NSMutableAttributedString()
        let paragraphs = body.childElements("a:p")
        var numbers: [Int: Int] = [:]
        for (index, paragraph) in paragraphs.enumerated() {
            let pPr = paragraph.child("a:pPr")
            let level = min(8, max(0, Int(pPr?.attr("lvl") ?? "0") ?? 0))
            let levelStyles = ([pPr] + styles.map { $0.child("a:lvl\(level + 1)pPr") }).compactMap { $0 }
            func paragraphValue(_ name: String) -> String? { levelStyles.lazy.compactMap { $0.attr(name) }.first }
            func paragraphChild(_ name: String) -> XMLElement? { levelStyles.lazy.compactMap { $0.child(name) }.first }
            let defaults = levelStyles.compactMap { $0.child("a:defRPr") }

            let style = NSMutableParagraphStyle()
            switch paragraphValue("algn") {
            case "ctr": style.alignment = .center
            case "r": style.alignment = .right
            case "just", "dist": style.alignment = .justified
            default: style.alignment = .left
            }
            let marginLeft = (paragraphValue("marL").flatMap { Double($0) }.map { CGFloat($0) } ?? 0) / PPTXReader.emuPerPoint
            let indent = (paragraphValue("indent").flatMap { Double($0) }.map { CGFloat($0) } ?? 0) / PPTXReader.emuPerPoint
            style.headIndent = marginLeft
            style.firstLineHeadIndent = max(0, marginLeft + indent)
            style.tabStops = marginLeft > 0 ? [NSTextTab(textAlignment: .left, location: marginLeft)] : []
            style.defaultTabInterval = 36

            let line = NSMutableAttributedString()
            for run in paragraph.childElements() {
                switch run.name {
                case "a:r", "a:fld":
                    let string = run.child("a:t")?.stringValue ?? ""
                    line.append(NSAttributedString(string: string,
                                                   attributes: runAttributes(run.child("a:rPr"), defaults, fontScale,
                                                                             fonts, text: string)))
                case "a:br":
                    line.append(NSAttributedString(string: "\u{2028}",
                                                   attributes: runAttributes(run.child("a:rPr"), defaults, fontScale,
                                                                             fonts, text: "")))
                default: break
                }
            }
            let endAttributes = runAttributes(paragraph.child("a:endParaRPr"), defaults, fontScale, fonts, text: "")
            if line.length > 0, let bullet = bulletText(levelStyles, level: level, numbers: &numbers) {
                let first = line.attributes(at: 0, effectiveRange: nil)
                line.insert(NSAttributedString(string: bullet + "\t", attributes: first), at: 0)
            }
            // PowerPoint sets single spacing to 1.2 x font size, independent of the font's own line metrics.
            var largest: CGFloat = (endAttributes[.font] as? NSFont)?.pointSize ?? 18
            if line.length > 0 {
                largest = 0
                line.enumerateAttribute(.font, in: NSRange(location: 0, length: line.length)) { value, _, _ in
                    largest = max(largest, (value as? NSFont)?.pointSize ?? 0)
                }
            }
            let spacing = paragraphChild("a:lnSpc")
            let lineHeight = spacing?.child("a:spcPts")?.number("val").map { $0 / 100 }
                ?? largest * 1.2 * ((spacing?.child("a:spcPct")?.number("val") ?? 100_000) / 100_000)
            style.minimumLineHeight = lineHeight
            style.maximumLineHeight = lineHeight
            if let before = paragraphChild("a:spcBef") {
                let size = (line.length > 0 ? line.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil)?.pointSize
                    ?? (endAttributes[.font] as? NSFont)?.pointSize ?? 18
                if let points = before.child("a:spcPts")?.number("val") {
                    style.paragraphSpacingBefore = points / 100
                } else if let percent = before.child("a:spcPct")?.number("val") {
                    style.paragraphSpacingBefore = size * percent / 100_000
                }
            }
            if index < paragraphs.count - 1 || line.length == 0 {
                line.append(NSAttributedString(string: index < paragraphs.count - 1 ? "\n" : "", attributes: endAttributes))
            }
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            output.append(line)
        }
        // A body with only empty paragraphs carries no readable text.
        return output.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? NSAttributedString() : output
    }

    private static func runAttributes(_ rPr: XMLElement?, _ defaults: [XMLElement], _ fontScale: CGFloat,
                                      _ fonts: [String: String], text: String) -> [NSAttributedString.Key: Any] {
        let sources = ([rPr] + defaults.map { Optional($0) }).compactMap { $0 }
        func value(_ name: String) -> String? { sources.lazy.compactMap { $0.attr(name) }.first }
        let size = max(1, (value("sz").flatMap { Double($0) }.map { CGFloat($0) } ?? 1800) / 100 * fontScale)
        let bold = value("b") == "1"
        var font = font(size: size, bold: bold, sources: sources, fonts: fonts, text: text)
        if value("i") == "1" { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        let color = textColor(sources)
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if bold && !NSFontManager.shared.traits(of: font).contains(.boldFontMask) {
            // No bold face installed (e.g. Noto Sans TC Regular only): thicken strokes like PowerPoint's synthetic bold.
            attributes[.strokeWidth] = -3.0
            attributes[.strokeColor] = color
        }
        if let underline = value("u"), underline != "none" { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }

    /// Uses the run's East Asian or Latin typeface when installed, otherwise the system font.
    private static func font(size: CGFloat, bold: Bool, sources: [XMLElement],
                             fonts: [String: String], text: String) -> NSFont {
        func typeface(_ tag: String) -> String? {
            guard var name = sources.lazy.compactMap({ $0.child(tag)?.attr("typeface") }).first(where: { !$0.isEmpty })
            else { return nil }
            if name.hasPrefix("+") { name = fonts[name] ?? "" }
            return name.isEmpty ? nil : name
        }
        let eastAsian = text.unicodeScalars.contains {
            (0x2E80...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value)
                || (0xF900...0xFAFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value)
        }
        let names = eastAsian ? [typeface("a:ea"), typeface("a:latin")] : [typeface("a:latin"), typeface("a:ea")]
        guard let base = names.lazy.compactMap({ $0 }).compactMap({ NSFont(name: $0, size: size) }).first else {
            return NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        }
        guard bold else { return base }
        return NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
    }

    /// Uses an explicit RGB color unless it is too light to read on the white slide canvas.
    private static func textColor(_ sources: [XMLElement]) -> NSColor {
        guard let hex = sources.lazy.compactMap({ $0.path("a:solidFill", "a:srgbClr")?.attr("val") }).first,
              hex.count == 6, let value = Int(hex, radix: 16) else { return .black }
        let color = NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        return color.brightnessComponent > 0.85 && color.saturationComponent < 0.2 ? .black : color
    }

    /// Resolves the first explicit bullet setting; symbol-font glyphs become a plain bullet.
    private static func bulletText(_ levelStyles: [XMLElement], level: Int, numbers: inout [Int: Int]) -> String? {
        for style in levelStyles {
            if style.child("a:buNone") != nil { return nil }
            if let character = style.child("a:buChar")?.attr("char") {
                let typeface = levelStyles.lazy.compactMap { $0.child("a:buFont")?.attr("typeface") }.first ?? ""
                return typeface.contains("Wingdings") || typeface.contains("Symbol") ? "•" : character
            }
            if let autoNumber = style.child("a:buAutoNum") {
                let next = numbers[level] ?? (Int(autoNumber.attr("startAt") ?? "1") ?? 1)
                numbers[level] = next + 1
                return "\(next)."
            }
        }
        return nil
    }
}

/// Picture on a slide that can be selected by clicking and copied at full resolution.
final class SlideImageView: NSImageView {
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }

    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    /// Draws a selection outline while this image is the copy target.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard window?.firstResponder === self else { return }
        NSColor.controlAccentColor.setStroke()
        let outline = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        outline.lineWidth = 3
        outline.stroke()
    }

    /// Copies the original image to the system clipboard.
    @objc func copy(_ sender: Any?) {
        guard let image = image else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }
}

/// One slide drawn at its native point size; its bounds stay in slide points so AppKit scales all subviews.
final class SlideCanvasView: NSView {
    private let borders: [CGRect]
    override var isFlipped: Bool { true }

    init(slide: Slide, size: CGSize) {
        borders = slide.items.filter { $0.bordered }.map { $0.frame }
        super.init(frame: CGRect(origin: .zero, size: size))
        // Items parked off-slide must not spill onto neighbouring slides (macOS 14+ no longer clips by default).
        if #available(macOS 14, *) { clipsToBounds = true }
        for item in slide.items {
            switch item.content {
            case .image(let image):
                let view = SlideImageView(frame: item.frame)
                view.image = image
                view.imageScaling = .scaleAxesIndependently
                addSubview(view)
            case .text(let string, let insets, let anchor, let wrap):
                addSubview(Self.textView(string, in: item.frame, insets: insets, anchor: anchor, wrap: wrap))
            }
        }
    }

    required init?(coder: NSCoder) { return nil }

    /// Height of wrapped text at the given width, matching the text views' layout settings.
    static func textHeight(_ string: NSAttributedString, width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(attributedString: string)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).height)
    }

    /// Creates a read-only text view sized to its text and placed by vertical anchor.
    private static func textView(_ string: NSAttributedString, in box: CGRect, insets: NSEdgeInsets,
                                 anchor: String, wrap: Bool) -> NSTextView {
        let inner = CGRect(x: box.minX + insets.left, y: box.minY + insets.top,
                           width: max(1, box.width - insets.left - insets.right),
                           height: max(1, box.height - insets.top - insets.bottom))
        let view = NSTextView(frame: inner)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        guard let container = view.textContainer, let layout = view.layoutManager else { return view }
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.containerSize = NSSize(width: wrap ? inner.width : .greatestFiniteMagnitude,
                                         height: .greatestFiniteMagnitude)
        view.textStorage?.setAttributedString(string)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        var frame = inner
        frame.size.height = max(1, ceil(used.height))
        if !wrap { frame.size.width = max(inner.width, ceil(used.width)) }
        switch anchor {
        case "ctr": frame.origin.y = inner.midY - frame.height / 2
        case "b": frame.origin.y = inner.maxY - frame.height
        default: break
        }
        view.frame = frame
        return view
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        NSColor(white: 0.55, alpha: 1).setStroke()
        for rect in borders {
            let path = NSBezierPath(rect: rect)
            path.lineWidth = 0.75
            path.stroke()
        }
        NSColor(white: 0.75, alpha: 1).setStroke()
        NSBezierPath(rect: bounds).stroke()
    }
}

/// Stacks slide canvases vertically, scaling them to the scroll view's width.
final class SlideDeckView: NSView {
    private let slideSize: CGSize
    private let canvases: [SlideCanvasView]
    private let margin: CGFloat = 24
    override var isFlipped: Bool { true }

    init(deck: Deck, width: CGFloat) {
        slideSize = deck.size
        canvases = deck.slides.map { SlideCanvasView(slide: $0, size: deck.size) }
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 1))
        autoresizingMask = [.width]
        canvases.forEach(addSubview)
        setFrameSize(frame.size)
    }

    required init?(coder: NSCoder) { return nil }

    /// Re-flows the slide stack whenever the window width changes; height follows the content.
    override func setFrameSize(_ newSize: NSSize) {
        let width = max(160, newSize.width - margin * 2)
        let height = slideSize.width > 0 ? width * slideSize.height / slideSize.width : width * 0.75
        var y = margin
        for canvas in canvases {
            canvas.frame = NSRect(x: margin, y: y, width: width, height: height)
            canvas.setBoundsSize(slideSize)
            y += height + margin
        }
        super.setFrameSize(NSSize(width: newSize.width, height: max(y, margin * 2)))
    }
}

/// Read-only text view that copies a clicked inline image as actual image data.
final class ReaderTextView: NSTextView {
    /// Selects an image attachment when the user clicks it, enabling Command-C copying.
    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard let manager = layoutManager, let container = textContainer else {
            super.mouseDown(with: event); return
        }
        let point = NSPoint(x: location.x - textContainerOrigin.x, y: location.y - textContainerOrigin.y)
        let glyph = manager.glyphIndex(for: point, in: container)
        let character = manager.characterIndexForGlyph(at: glyph)
        if character < textStorage?.length ?? 0,
           textStorage?.attribute(.attachment, at: character, effectiveRange: nil) is DocumentImageAttachment {
            setSelectedRange(NSRange(location: character, length: 1))
            return
        }
        super.mouseDown(with: event)
    }

    /// Copies the original image to the system clipboard, otherwise uses normal text copying.
    override func copy(_ sender: Any?) {
        let range = selectedRange()
        if range.length == 1, range.location < (textStorage?.length ?? 0),
           let attachment = textStorage?.attribute(.attachment, at: range.location, effectiveRange: nil) as? DocumentImageAttachment {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([attachment.originalImage])
            return
        }
        super.copy(sender)
    }
}

/// Quick Look view for PPTX "Original" mode. Its built-in copy: puts nothing on the pasteboard,
/// so ⌘C is forwarded to the app to explain how to copy instead.
final class OriginalPreviewView: QLPreviewView {
    var onCopy: (() -> Void)?

    @objc func copy(_ sender: Any?) { onCopy?() }
}

/// Owns the app window, Open command, Finder file-opening, and document presentation.
final class AppDelegate: NSObject, NSApplicationDelegate, NSToolbarDelegate, NSMenuItemValidation {
    /// PPTX opens in Quick Look ("Original", read-only) and can switch to the selectable slide layout.
    private enum PPTXMode: Int { case original = 0, copyable = 1 }
    private static let modeItemIdentifier = NSToolbarItem.Identifier("PPTXViewMode")

    private var window: NSWindow!
    private var textView: ReaderTextView!
    private var scrollView: NSScrollView!
    private var quickLookView: OriginalPreviewView!
    private var modeControl: NSSegmentedControl?
    private var currentPPTX: URL?
    /// Parsed lazily the first time Copyable view is shown.
    private var deck: Deck?
    private var mode = PPTXMode.original
    /// Holds a Finder open request that arrives before the window exists.
    private var pendingURL: URL?

    /// Creates a native read-only viewer and opens any file passed on the command line.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Light DOCX Viewer"
        window.center()
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let viewer = ReaderTextView(frame: scroll.bounds)
        viewer.isEditable = false
        viewer.isSelectable = true
        viewer.isRichText = true
        viewer.drawsBackground = true
        viewer.backgroundColor = .textBackgroundColor
        viewer.textContainerInset = NSSize(width: 24, height: 28)
        viewer.isVerticallyResizable = true
        viewer.isHorizontallyResizable = false
        viewer.autoresizingMask = [.width]
        viewer.textContainer?.widthTracksTextView = true
        viewer.textContainer?.containerSize = NSSize(width: scroll.bounds.width, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = viewer
        window.contentView?.addSubview(scroll)
        let preview = OriginalPreviewView(frame: window.contentView!.bounds, style: .normal)!
        preview.autoresizingMask = [.width, .height]
        preview.onCopy = { [weak self] in self?.copy(nil) }
        preview.isHidden = true
        window.contentView?.addSubview(preview)
        let toolbar = NSToolbar(identifier: "PPTXToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.isVisible = false
        window.toolbar = toolbar
        window.makeKeyAndOrderFront(nil)
        self.window = window
        self.textView = viewer
        self.scrollView = scroll
        self.quickLookView = preview
        buildMenu()

        if let url = pendingURL {
            pendingURL = nil
            showDocument(url)
        } else if CommandLine.arguments.count > 1 {
            showDocument(URL(fileURLWithPath: CommandLine.arguments[1]))
        } else {
            showWelcome()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Accepts Finder's Open With / double-click document requests.
    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        // Finder may deliver this before applicationDidFinishLaunching builds the window.
        guard textView != nil else { pendingURL = url; return true }
        showDocument(url)
        return true
    }

    /// Sets up standard Open, Copy, and Quit shortcuts without a storyboard.
    private func buildMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Light DOCX Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let open = NSMenuItem(title: "Open Document…", action: #selector(openDocument(_:)), keyEquivalent: "o")
        open.target = self
        fileMenu.addItem(open)
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let original = NSMenuItem(title: "Original", action: #selector(showOriginal(_:)), keyEquivalent: "1")
        original.target = self
        let copyable = NSMenuItem(title: "Copyable", action: #selector(showCopyable(_:)), keyEquivalent: "2")
        copyable.target = self
        viewMenu.addItem(original)
        viewMenu.addItem(copyable)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)
        NSApp.mainMenu = mainMenu
    }

    /// Presents an open panel restricted to DOCX and PPTX files.
    @objc private func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "docx")!, .init(filenameExtension: "pptx")!]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { showDocument(url) }
    }

    /// Renders a friendly instruction before the first document is opened.
    private func showWelcome() {
        textView.textStorage?.setAttributedString(NSAttributedString(
            string: "Press ⌘O to open a DOCX or PPTX file.\n\nClick an image and press ⌘C to paste it into another app.\nText can be selected and copied directly.\n\nPPTX files open in Original view (⌘1). Switch to Copyable view (⌘2) to select text or copy images.",
            attributes: [.font: NSFont.systemFont(ofSize: 17)]))
    }

    /// Loads a document and displays a native alert if the archive cannot be parsed.
    private func showDocument(_ url: URL) {
        do {
            if url.pathExtension.lowercased() == "pptx" {
                currentPPTX = url
                deck = nil
                scrollView.documentView = nil
                quickLookView.previewItem = url as NSURL
                window.toolbar?.isVisible = true
                setMode(.original)
            } else {
                let content = try DOCXReader.read(url)
                currentPPTX = nil
                deck = nil
                quickLookView.previewItem = nil
                quickLookView.isHidden = true
                scrollView.isHidden = false
                window.toolbar?.isVisible = false
                if scrollView.documentView !== textView {
                    textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: textView.frame.height))
                    scrollView.documentView = textView
                }
                textView.textStorage?.setAttributedString(content)
                textView.setSelectedRange(NSRange(location: 0, length: 0))
                textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
            }
            window.title = "\(url.lastPathComponent) — Light DOCX Viewer"
        } catch {
            showError(error)
        }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Unable to Open Document"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: PPTX view modes

    @objc private func showOriginal(_ sender: Any?) { setMode(.original) }

    @objc private func showCopyable(_ sender: Any?) { setMode(.copyable) }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        setMode(PPTXMode(rawValue: sender.selectedSegment) ?? .original)
    }

    /// Shows Quick Look or the selectable slide layout, parsing the PPTX on first use.
    private func setMode(_ newMode: PPTXMode) {
        guard let url = currentPPTX else { return }
        if newMode == .copyable && deck == nil {
            do {
                deck = try PPTXReader.read(url)
            } catch {
                modeControl?.selectedSegment = mode.rawValue
                showError(error)
                return
            }
        }
        mode = newMode
        modeControl?.selectedSegment = newMode.rawValue
        if newMode == .copyable, let deck = deck, !(scrollView.documentView is SlideDeckView) {
            let slides = SlideDeckView(deck: deck, width: scrollView.contentSize.width)
            scrollView.documentView = slides
            slides.scroll(.zero)
        }
        quickLookView.isHidden = newMode != .original
        scrollView.isHidden = newMode == .original
        window.makeFirstResponder(newMode == .original ? quickLookView : scrollView.documentView)
    }

    /// Last stop in the responder chain for ⌘C: Quick Look cannot copy, so offer to switch views.
    @objc func copy(_ sender: Any?) {
        guard currentPPTX != nil, mode == .original else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "Original view is read-only"
        alert.informativeText = "Switch to Copyable view to select text or copy images."
        alert.addButton(withTitle: "Switch to Copyable")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.setMode(.copyable) }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showOriginal(_:)):
            menuItem.state = currentPPTX != nil && mode == .original ? .on : .off
            return currentPPTX != nil
        case #selector(showCopyable(_:)):
            menuItem.state = currentPPTX != nil && mode == .copyable ? .on : .off
            return currentPPTX != nil
        default:
            return true
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.modeItemIdentifier, .flexibleSpace]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard itemIdentifier == Self.modeItemIdentifier else { return nil }
        let control = NSSegmentedControl(labels: ["Original", "Copyable"], trackingMode: .selectOne,
                                         target: self, action: #selector(modeChanged(_:)))
        control.selectedSegment = mode.rawValue
        control.setToolTip("Looks exactly like Finder's Quick Look preview (read-only) — ⌘1", forSegment: 0)
        control.setToolTip("Select text and click images to copy them — ⌘2", forSegment: 1)
        modeControl = control
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.view = control
        item.label = "View"
        return item
    }

    /// Quits the standalone viewer when its final window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Starts the Cocoa run loop without requiring Xcode project files or storyboards.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
