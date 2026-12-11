import Foundation
import AppKit
import PDFKit
import CoreText

enum HealthReportPDF {
    enum Failure: Error { case empty, invalid, tooLarge }
    static func render(_ preview: HealthReportPreview, maxPages: Int = 10, maxBytes: Int = 5 * 1024 * 1024) throws -> Data {
        guard !preview.sections.isEmpty else { throw Failure.empty }
        guard maxPages > 0, maxBytes > 0, preview.snapshot.createdAt.timeIntervalSince1970.isFinite else { throw Failure.invalid }
        func block(_ text: String, size: CGFloat, bold: Bool = false) -> NSAttributedString {
            let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 3; paragraph.paragraphSpacing = 3
            return NSAttributedString(string: text, attributes: [
                .font: CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil),
                .foregroundColor: NSColor.black, .paragraphStyle: paragraph])
        }
        var groups: [(NSAttributedString, [NSAttributedString])] = [], rowCount = 0
        for section in HealthReportSection.allCases where preview.sections.contains(section) {
            var rows: [NSAttributedString] = []
            for row in preview.snapshot.rows[section, default: []] {
                rowCount += 1
                guard rowCount <= 128, [row.label, row.value, row.source, row.freshness].allSatisfy({ $0.utf8.count <= 512 }),
                      row.observedAt?.timeIntervalSince1970.isFinite != false else { throw Failure.tooLarge }
                let time = row.observedAt.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "No reading time"
                rows.append(block("\(row.label): \(row.value)\n\(row.freshness) · \(row.source)\n\(time)", size: 10))
            }
            groups.append((block(section.title, size: 15, bold: true), rows))
        }
        let bytes = NSMutableData()
        guard let consumer = CGDataConsumer(data: bytes) else { throw Failure.invalid }
        var media = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        let info: [CFString: Any] = [kCGPDFContextTitle: "Haris Mac Report", kCGPDFContextCreator: "Haris"]
        guard let context = CGContext(consumer: consumer, mediaBox: &media, info as CFDictionary) else { throw Failure.invalid }
        var pages = 0, y: CGFloat = 758, pageOpen = false, closed = false
        defer { if pageOpen { context.endPDFPage() }; if !closed { context.closePDF() } }
        func line(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat) {
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(block(text, size: size)), context)
        }
        func newPage() throws {
            if pageOpen { context.endPDFPage(); pageOpen = false }
            guard pages < min(maxPages, 10) else { throw Failure.tooLarge }
            context.beginPDFPage(nil); pageOpen = true; context.textMatrix = .identity; pages += 1; y = 758
            line("Haris Mac Report", x: 42, y: 802, size: 18)
            line("Snapshot: " + preview.snapshot.createdAt.formatted(date: .abbreviated, time: .standard), x: 42, y: 782, size: 9)
            line("Page \(pages) · Selected sections only · No personal identifiers", x: 42, y: 32, size: 9)
        }
        func height(_ text: NSAttributedString) -> CGFloat {
            ceil(CTFramesetterSuggestFrameSizeWithConstraints(CTFramesetterCreateWithAttributedString(text), CFRange(location:0,length:0), nil,
                CGSize(width:511.28,height:CGFloat.greatestFiniteMagnitude),nil).height) + 3
        }
        func draw(_ text: NSAttributedString) throws {
            let h = height(text)
            guard h <= 698 else { throw Failure.tooLarge }
            if y - h < 60 { try newPage() }
            let path = CGPath(rect:CGRect(x:42,y:y-h,width:511.28,height:h),transform:nil)
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text),CFRange(location:0,length:0),path,nil)
            guard CTFrameGetVisibleStringRange(frame).length == text.length else { throw Failure.invalid }
            CTFrameDraw(frame,context); y -= h + 12
        }
        try newPage()
        try draw(block("Current-state snapshot. Missing readings stay visible. No additional scan or speed test was run. Times refer to the original readings.",size:11))
        for (heading, rows) in groups {
            // Keep the heading with its first row. Whole reading blocks move together;
            // wrapping is measured by the same CoreText framesetter that draws them.
            let needed = height(heading) + 12 + (rows.first.map(height) ?? 0)
            guard needed <= 698 else { throw Failure.tooLarge }
            if y - needed < 60 { try newPage() }
            try draw(heading)
            for row in rows { try draw(row) }
        }
        context.endPDFPage(); pageOpen = false; context.closePDF(); closed = true
        guard bytes.length <= min(maxBytes, 5 * 1024 * 1024), let document = PDFDocument(data:bytes as Data) else { throw Failure.tooLarge }
        document.documentAttributes = [PDFDocumentAttribute.titleAttribute:"Haris Mac Report",
            PDFDocumentAttribute.producerAttribute:"Haris"]
        guard let result = document.dataRepresentation(),result.count <= min(maxBytes,5*1024*1024) else { throw Failure.tooLarge }
        return result
    }
}
