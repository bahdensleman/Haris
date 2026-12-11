import XCTest
import PDFKit
import AppKit
@testable import BatteryBar

final class HealthReportPDFTests: XCTestCase {
    func testSelectedSectionsPrivacyMetadataAndActualPageRenders() throws {
        let snapshot=HealthReportSnapshotTests.snapshot()
        let data=try HealthReportPDF.render(.init(snapshot:snapshot,sections:Set(HealthReportSection.allCases)))
        let document=try XCTUnwrap(PDFDocument(data:data)),text=try XCTUnwrap(document.string)
        XCTAssertGreaterThan(document.pageCount,1);XCTAssertLessThanOrEqual(document.pageCount,10);XCTAssertLessThanOrEqual(data.count,5*1024*1024)
        XCTAssertTrue(text.contains("Battery charge"));XCTAssertTrue(text.contains("Not present"));XCTAssertTrue(text.contains("Stale"));XCTAssertTrue(text.contains("Not measured"))
        for secret in ["PRIVATE_VOLUME","PRIVATE_DEVICE","PRIVATE_APP_PATH"]{XCTAssertFalse(text.contains(secret))}
        let attrs=try XCTUnwrap(document.documentAttributes)
        XCTAssertEqual(attrs[PDFDocumentAttribute.titleAttribute] as? String,"Haris Mac Report");XCTAssertEqual(attrs[PDFDocumentAttribute.producerAttribute] as? String,"Haris")
        XCTAssertEqual(Set(attrs.keys),[AnyHashable(PDFDocumentAttribute.titleAttribute),AnyHashable(PDFDocumentAttribute.producerAttribute)])
        let provider=try XCTUnwrap(CGDataProvider(data:data as CFData)),native=try XCTUnwrap(CGPDFDocument(provider)),catalog=try XCTUnwrap(native.catalog)
        for key in ["Metadata","Names","OpenAction","AA"]{var object:CGPDFObjectRef?;XCTAssertFalse(CGPDFDictionaryGetObject(catalog,key,&object),key)}
        for index in 0..<document.pageCount {
            let page=try XCTUnwrap(document.page(at:index));XCTAssertTrue(page.annotations.isEmpty)
            XCTAssertEqual(page.bounds(for:.mediaBox).width,595.28,accuracy:1);XCTAssertEqual(page.bounds(for:.mediaBox).height,841.89,accuracy:1)
            let rendered=page.thumbnail(of:NSSize(width:894,height:1263),for:.mediaBox)
            let bitmap=try XCTUnwrap(rendered.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            if let directory=ProcessInfo.processInfo.environment["HARIS_D6_RENDER_DIR"] {
                let root=URL(fileURLWithPath:directory);try bitmap.representation(using:.png,properties:[:])?.write(to:root.appendingPathComponent("health-report-page-\(index+1).png"))
                if index == 0 {try data.write(to:root.appendingPathComponent("health-report-synthetic.pdf"))}
            }
        }
    }
    func testNoDateOrOffsetInTheRawBytes() throws {
        let snapshot=HealthReportSnapshotTests.snapshot(),offset=try NSRegularExpression(pattern:"[+-]\\d{2}'\\d{2}'")
        let full=try HealthReportPDF.render(.init(snapshot:snapshot,sections:Set(HealthReportSection.allCases))),battery=try HealthReportPDF.render(.init(snapshot:snapshot,sections:[.battery]))
        for (name,data) in [("full",full),("battery",battery)] {
            let raw=String(decoding:data,as:UTF8.self)
            XCTAssertFalse(raw.contains("/CreationDate"),name);XCTAssertFalse(raw.contains("/ModDate"),name)
            XCTAssertNil(offset.firstMatch(in:raw,range:NSRange(raw.startIndex...,in:raw)),name)
        }
    }
    func testSelectionAndLimitsFailClosed() throws {
        let snapshot=HealthReportSnapshotTests.snapshot()
        XCTAssertThrowsError(try HealthReportPDF.render(.init(snapshot:snapshot,sections:[])))
        let battery=try HealthReportPDF.render(.init(snapshot:snapshot,sections:[.battery]))
        let text=try XCTUnwrap(PDFDocument(data:battery)?.string)
        XCTAssertTrue(text.contains("Battery charge"));XCTAssertFalse(text.contains("CPU usage"))
        XCTAssertThrowsError(try HealthReportPDF.render(.init(snapshot:snapshot,sections:Set(HealthReportSection.allCases)),maxPages:1))
        XCTAssertThrowsError(try HealthReportPDF.render(.init(snapshot:snapshot,sections:[.battery]),maxBytes:1))
    }
}
