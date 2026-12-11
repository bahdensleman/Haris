import XCTest
import Darwin
import AppKit
import PDFKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

final class HealthReportSnapshotTests: XCTestCase {
    static let time = Date(timeIntervalSince1970: 1700000000)
    static func snapshot() -> HealthReportSnapshot {
        let charge=MetricSample(id:MetricCatalog.standard.resolve("battery.charge")!,unit:.percent,state:.unavailable(.noBattery),capturedAt:0,displayTime:time)!
        let cpu=MetricSample(id:MetricCatalog.standard.resolve("cpu.usage")!,unit:.percent,state:.stale(FiniteNumber(25)!),capturedAt:0,displayTime:time)!
        return .capture(samples:[charge,cpu],health:.init(result:.init(state:.verified,stores:[.init(identifier:"PRIVATE_VOLUME",state:.verified)],device:.init(model:"PRIVATE_DEVICE",size:nil,internalDrive:nil,busProtocol:nil,solidState:nil)),capturedAt:0,checkedAt:time),
                        version:"PRIVATE_APP_PATH",now:time.addingTimeInterval(100),monotonic:100)
    }
    func testAllowlistRetainsMissingBatteryFreshnessAndOriginalTimes() throws {
        let value=Self.snapshot(), all=value.rows.values.flatMap{$0}
        XCTAssertEqual(try XCTUnwrap(all.first{$0.label == "Battery charge"}).value,"Not present")
        let cpu=try XCTUnwrap(all.first{$0.label == "CPU usage"});XCTAssertTrue(cpu.value.contains("25"));XCTAssertEqual(cpu.freshness,"Stale");XCTAssertEqual(cpu.observedAt,Self.time)
        let words=all.map{$0.label+" "+$0.value+" "+$0.source}.joined(separator:" ")
        for forbidden in ["PRIVATE_VOLUME","PRIVATE_DEVICE","PRIVATE_APP_PATH"]{XCTAssertFalse(words.contains(forbidden))}
        XCTAssertEqual(Set(value.rows.keys),Set(HealthReportSection.allCases))
        XCTAssertNotEqual(value.id,Self.snapshot().id)
    }
    func testRealCompositionBoundaryCopiesHeldFrameWithoutAcquisition() throws {
        let sources=SourceID.allCases.map(FakeSource.init)
        let service=MonitoringService(sources:sources,clock:{10})
        let runtime=MenuMonitoringRuntime(service:service,startPulse:{_ in {}},clock:{10})
        defer{runtime.shutdown()}
        _=runtime.subscribe(category:.cpu){_ in };runtime.pulse()
        let cpu=try XCTUnwrap(sources.first{$0.source == .cpuFast})
        let sample=MetricSample(id:MetricCatalog.standard.resolve("cpu.usage")!,unit:.percent,state:.available(FiniteNumber(42)!),capturedAt:10,displayTime:Self.time)!
        let payload=CPUDetail(userPercent:FiniteNumber(42)!,systemPercent:FiniteNumber(0)!,idlePercent:FiniteNumber(58)!,loadAverages:[nil,nil,nil],topologyVerified:false,levels:[])!
        let detail=DetailSample(kind:.cpu,state:.available(.cpu(payload)),capturedAt:10,displayTime:Self.time,completeness:.complete)!
        XCTAssertEqual(cpu.terminals.last?(MonitoringResult(samples:[sample],details:[detail])!),true);runtime.pulse()
        let before=sources.map{service.diagnostics($0.source).requests}
        let owner=HealthReportController(environment:.init(capture:{AppDelegate.captureHeldReport(runtime:runtime,version:"1.5.0",now:Self.time,monotonic:10)},render:{try HealthReportPDF.render($0)},prepareWrite:{_,_,_ in XCTFail("No export requested")}))
        owner.open();owner.refresh();owner.select(.speed,included:true)
        XCTAssertTrue(owner.preview?.snapshot.rows[.load]?.first?.value.contains("42") == true)
        XCTAssertEqual(sources.map{service.diagnostics($0.source).requests},before)
        XCTAssertEqual(cpu.requests.count,1);owner.close()
    }
    func testWrongUnitsAndNonNumericHeldValuesNeverBecomeHealthyZeros() throws {
        let wrong=MetricSample(id:MetricCatalog.standard.resolve("cpu.usage")!,unit:.bytes,state:.available(FiniteNumber(42)!),capturedAt:1,displayTime:Self.time)!
        let value=HealthReportSnapshot.capture(samples:[wrong],version:"1.5.0",now:Self.time,monotonic:1)
        XCTAssertEqual(value.rows[.load]?.first{$0.label == "CPU usage"}?.value,"Unavailable")
        XCTAssertEqual(value.rows[.speed]?.first?.value,"Not measured")
    }
}

final class HealthReportControllerTests: XCTestCase {
    func testCommittedSaveBeforeCloseIsShownOnceEvenWhenCallbackArrivesLater() {
        var done:((Bool)->Void)?,commits=0
        let owner=HealthReportController(environment:.init(capture:HealthReportSnapshotTests.snapshot,render:{_ in Data([1])},prepareWrite:{_,_,finished in
            finished(.init(commit:{commits += 1;return true},discard:{}))
        },resolve:{staged,_,finished in _ = staged.commit();done=finished}))
        owner.open();owner.save {finished in finished(URL(fileURLWithPath:"/synthetic/report.pdf"));return {}}
        XCTAssertEqual(commits,1);owner.close();done?(true);owner.open()
        XCTAssertEqual(owner.message,"Saved the preview as PDF.");owner.close();owner.open()
        XCTAssertEqual(owner.message,"Preview ready. Save exports these exact readings.")
    }
    func testUncommittedSaveCancellationAppearsOnReturnOnlyOnce() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);f.choice?(f.url);f.owner.close();f.finish();f.owner.open()
        XCTAssertEqual(f.commits,0);XCTAssertTrue(f.owner.message.contains("Save cancelled"))
        f.owner.close();f.owner.open();XCTAssertEqual(f.owner.message,"Preview ready. Save exports these exact readings.")
    }
    func testCompletedSaveWhileAttachedIsShownOnceAndNotReplayedOnReturn() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);f.choice?(f.url);f.finish()
        XCTAssertEqual(f.commits,1);XCTAssertEqual(f.owner.message,"Saved the preview as PDF.")
        f.owner.close();f.owner.open();XCTAssertEqual(f.owner.message,"Preview ready. Save exports these exact readings.")
    }
    func testLateSavedOutcomeArrivingAfterReopenIsShownOnceNotReplayed() {
        var done:((Bool)->Void)?
        let owner=HealthReportController(environment:.init(capture:HealthReportSnapshotTests.snapshot,render:{_ in Data([1])},prepareWrite:{_,_,finished in
            finished(.init(commit:{true},discard:{}))
        },resolve:{staged,_,finished in _ = staged.commit();done=finished}))
        owner.open();owner.save {finished in finished(URL(fileURLWithPath:"/synthetic/report.pdf"));return {}}
        owner.close();owner.open();done?(true)
        XCTAssertEqual(owner.message,"Saved the preview as PDF.")
        owner.close();owner.open();XCTAssertEqual(owner.message,"Preview ready. Save exports these exact readings.")
    }
    func testLateCancelledOutcomeArrivingAfterReopenIsShownOnceNotReplayed() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);f.choice?(f.url);f.owner.close();f.owner.open();f.finish()
        XCTAssertEqual(f.commits,0);XCTAssertEqual(f.owner.message,"Save cancelled.")
        f.owner.close();f.owner.open();XCTAssertEqual(f.owner.message,"Preview ready. Save exports these exact readings.")
    }

    func testSectionSelectionPersistsInRunAndResetsWithNewOwner() {
        let f=Fixture();f.owner.open();f.owner.select(.speed,included:true);f.owner.close();f.owner.open();XCTAssertTrue(f.owner.sections.contains(.speed))
        let fresh=Fixture();fresh.owner.open();XCTAssertFalse(fresh.owner.sections.contains(.speed))
    }

    func testLeavingDuringSaveReportsCancellationOnReturn() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);f.choice?(f.url);f.owner.close();f.finish();f.owner.open()
        XCTAssertEqual(f.commits,0);XCTAssertEqual(f.discards,1);XCTAssertTrue(f.owner.message.contains("Save cancelled"))
    }

    final class Fixture {
        var captures = 0, commits = 0, discards = 0, chooserCancels = 0, commitResult = true
        var written: Data?, done: ((HealthReportStagedWrite?) -> Void)?, choice: ((URL?) -> Void)?
        lazy var owner = HealthReportController(environment: .init(capture: { [unowned self] in captures += 1; return HealthReportSnapshotTests.snapshot() },
            render: { preview in Data((preview.snapshot.id.uuidString + preview.sections.map(\.rawValue).sorted().joined()).utf8) },
            prepareWrite: { [unowned self] data, _, finish in written = data; done = finish }))
        func choose(_ done: @escaping (URL?) -> Void) -> (() -> Void) { choice=done;return { [unowned self] in chooserCancels += 1 } }
        func finish() { let callback=done;done=nil;callback?(.init(commit: { [unowned self] in commits += 1;return commitResult }, discard: { [unowned self] in discards += 1 })) }
        let url = URL(fileURLWithPath: "/synthetic/report.pdf")
    }
    func testImmutableSelectionAndSaveUseExactPreviewBytesWithoutRecapture() throws {
        let f=Fixture();f.owner.open();let id=try XCTUnwrap(f.owner.preview?.snapshot.id)
        XCTAssertEqual(f.captures,1);XCTAssertFalse(f.owner.sections.contains(.speed))
        f.owner.select(.speed,included:true);XCTAssertEqual(f.owner.preview?.snapshot.id,id);XCTAssertEqual(f.captures,1)
        let data=try XCTUnwrap(f.owner.data);f.owner.save(choose:f.choose);XCTAssertTrue(f.owner.busy)
        f.owner.refresh();XCTAssertEqual(f.captures,1);f.choice?(f.url);XCTAssertEqual(f.written,data)
        f.finish();XCTAssertEqual(f.commits,1);XCTAssertFalse(f.owner.busy);XCTAssertEqual(f.captures,1)
        XCTAssertTrue(f.owner.message.contains("Saved"));f.owner.refresh();XCTAssertEqual(f.captures,2)
    }
    func testCancelAndEmptySelectionNeverWrite() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);f.choice?(nil);XCTAssertNil(f.written);XCTAssertFalse(f.owner.busy)
        for section in HealthReportSection.allCases {f.owner.select(section,included:false)}
        XCTAssertFalse(f.owner.canSave);f.choice=nil;f.owner.save(choose:f.choose);XCTAssertNil(f.choice)
    }
    func testCloseAtChooserAndBeforeAtomicCommitDiscardsWithoutSuccess() {
        // Leaving while the destination chooser is still open cancels it once and refuses its late answer.
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);let old=f.choice
        XCTAssertNotNil(old,"setup: the chooser is waiting");XCTAssertTrue(f.owner.busy)
        var idle=false;f.owner.whenIdle{idle=true};XCTAssertFalse(idle,"setup: waiting while the chooser is open")
        f.owner.close();XCTAssertEqual(f.chooserCancels,1);XCTAssertTrue(idle,"the wait ends");XCTAssertFalse(f.owner.busy);XCTAssertNil(f.owner.data)
        old?(f.url);XCTAssertNil(f.written,"a late destination starts no write");XCTAssertNil(f.done);XCTAssertEqual(f.commits,0)
        XCTAssertEqual(f.chooserCancels,1);XCTAssertFalse(f.owner.busy);XCTAssertFalse(f.owner.message.contains("Saved"))
        f.owner.open();XCTAssertEqual(f.owner.message,"Save cancelled.");XCTAssertNil(f.written)
        // Leaving after the copy is staged but before its atomic commit runs: the standard resolve discards it.
        let standard=HealthReportEnvironment(capture:HealthReportSnapshotTests.snapshot,render:{_ in Data([1])},prepareWrite:{_,_,_ in}).resolve
        var pending:(()->Void)?,commits=0,discards=0
        let owner=HealthReportController(environment:.init(capture:HealthReportSnapshotTests.snapshot,render:{_ in Data([1])},prepareWrite:{_,_,finished in
            finished(.init(commit:{commits += 1;return true},discard:{discards += 1}))
        },resolve:{staged,permit,finished in pending={standard(staged,permit,finished)}}))
        owner.open();owner.save {finished in finished(URL(fileURLWithPath:"/synthetic/report.pdf"));return {}}
        XCTAssertNotNil(pending,"setup: the staged copy waits for its commit");XCTAssertTrue(owner.busy)
        var waited=false;owner.whenIdle{waited=true};owner.close();XCTAssertFalse(waited,"close waits for the staged copy")
        pending?()
        XCTAssertEqual(commits,0);XCTAssertEqual(discards,1);XCTAssertTrue(waited);XCTAssertFalse(owner.busy)
        XCTAssertFalse(owner.message.contains("Saved"));owner.open();XCTAssertEqual(owner.message,"Save cancelled.")
    }
    func testCloseWaitsForStagingCleanupAndCommitFailureStaysFailure() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);f.choice?(f.url);f.owner.close()
        var idle=false;f.owner.whenIdle{idle=true};XCTAssertFalse(idle);f.finish();XCTAssertTrue(idle);XCTAssertEqual(f.commits,0);XCTAssertEqual(f.discards,1)
        let g=Fixture();g.commitResult=false;g.owner.open();g.owner.save(choose:g.choose);g.choice?(g.url);g.finish()
        XCTAssertEqual(g.commits,1);XCTAssertEqual(g.discards,1);XCTAssertFalse(g.owner.message.contains("Saved"))
    }
    func testAppQuitCancelsExportAndWaitsForOwnedTemporaryCleanup() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);f.choice?(f.url)
        let runtime=MenuMonitoringRuntime(service:MonitoringService(sources:[],clock:{0}),startPulse:{_ in {}},clock:{0})
        let app=AppDelegate(preferences:PreferencesStore(persistence:FakePreferencesStorage(PreferencesSchema())),runtime:runtime,controllers:[],healthReport:f.owner)
        var replies:[Bool]=[];app.replyToTermination={replies.append($0)}
        XCTAssertEqual(app.applicationShouldTerminate(NSApplication.shared),.terminateLater)
        XCTAssertTrue(replies.isEmpty);f.finish();XCTAssertEqual(replies,[true]);XCTAssertEqual(f.commits,0);XCTAssertEqual(f.discards,1);runtime.shutdown()
    }
    func testLateDuplicateChooserCannotWriteAgain() {
        let f=Fixture();f.owner.open();f.owner.save(choose:f.choose);let callback=f.choice
        callback?(f.url);f.finish();callback?(f.url);XCTAssertNil(f.done);XCTAssertEqual(f.commits,1)
    }
}

final class HealthReportViewTests: XCTestCase {
    private func all(_ view:NSView)->[NSView]{[view]+view.subviews.flatMap(all)}
    func testGalleryHasDiscoverableProReportCard() throws {
        let gallery=ExtensionsView(suggest:{})
        let button=try XCTUnwrap(all(gallery).compactMap{$0 as? NSButton}.first{$0.accessibilityIdentifier() == "extensions.healthReport.open"})
        XCTAssertEqual(button.title,"Open")
        XCTAssertTrue(all(gallery).compactMap{$0 as? NSTextField}.contains{$0.stringValue == "Mac Report"})
    }
    func testActualPDFPreviewSelectionAndLightDarkRendering() throws {
        let owner=HealthReportController(environment:.init(capture:HealthReportSnapshotTests.snapshot,render:{try HealthReportPDF.render($0)},prepareWrite:{_,_,_ in XCTFail("No destination on preview")}))
        let view=HealthReportView(controller:{owner},back:{})
        let window=NSWindow(contentRect:view.bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.contentView=view;view.start();defer{view.stop();window.contentView=nil}
        XCTAssertNotNil(view.firstControl)
        let fields=all(view).compactMap{$0 as? NSTextField}.map(\.stringValue).joined(separator:" ")
        XCTAssertTrue(fields.contains("No app names"));XCTAssertTrue(fields.contains("Mac Report"))
        let preview=try XCTUnwrap(all(view).compactMap{$0 as? HealthReportPreviewView}.first)
        XCTAssertGreaterThan(try XCTUnwrap(preview.document).pageCount,0)
        let checks=all(view).compactMap{$0 as? NSButton}.filter{$0.accessibilityIdentifier().hasPrefix("healthReport.section.") == true}
        XCTAssertEqual(checks.count,6);XCTAssertEqual(checks.filter{$0.state == .on}.count,5)
        for (name,suffix) in [(NSAppearance.Name.aqua,"light"),(.darkAqua,"dark")] {
            view.appearance=NSAppearance(named:name);view.layoutSubtreeIfNeeded();preview.displayIfNeeded()
            let bitmap=try XCTUnwrap(ovBitmap(of:view)),color=try XCTUnwrap(bitmap.colorAt(x:4,y:4)?.usingColorSpace(.sRGB))
            if suffix == "light"{XCTAssertGreaterThan(color.brightnessComponent,0.8)}else{XCTAssertLessThan(color.brightnessComponent,0.3)}
            if let path=ProcessInfo.processInfo.environment["HARIS_D6_RENDER_DIR"]{try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path).appendingPathComponent("health-report-native-\(suffix).png"))}
        }
    }
}

final class HealthReportDestinationTests: XCTestCase {
    func testReplacePreservesModeAndSyncsParentAfterRename() {
        var events:[String]=[],mode:mode_t=0
        let ops=HealthReportDurability(setMode:{_,value in mode=value;events.append("mode");return true},sync:{fd in events.append("sync:\(fd)");return true})
        XCTAssertTrue(ops.prepare(file:30,previousMode:0o640));XCTAssertEqual(mode,0o640)
        XCTAssertTrue(ops.prepare(file:30,previousMode:nil));XCTAssertEqual(mode,0o644)
        XCTAssertTrue(ops.prepare(file:30,previousMode:0o7644));XCTAssertEqual(mode,0o644)
        XCTAssertEqual(ops.replace(directory:10,rename:{events.append("rename");return true}),.durable)
        XCTAssertEqual(Array(events.suffix(2)),["rename","sync:10"])
        let failing=HealthReportDurability(setMode:{_,_ in true},sync:{_ in false})
        XCTAssertEqual(failing.replace(directory:10,rename:{true}),.uncertain)
    }

    func testOwnedSyntheticDestinationDiscardAtomicReplaceAndChangedDestination() throws {
        let root=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("haris-report-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false);defer{try? FileManager.default.removeItem(at:root)}
        let target=root.appendingPathComponent("fixture.pdf"),old=Data("old fixture".utf8),new=Data("new fixture".utf8)
        try old.write(to:target)
        try FileManager.default.setAttributes([.posixPermissions:0o644],ofItemAtPath:target.path)
        let cancel=try XCTUnwrap(HealthReportController.prepare(data:new,destination:target))
        XCTAssertEqual(try Data(contentsOf:target),old);cancel.discard();cancel.discard()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path),["fixture.pdf"])
        var directorySyncs=0
        let durability=HealthReportDurability(setMode:HealthReportDurability.live.setMode,sync:{ fd in
            var info=stat();if fstat(fd,&info)==0 && info.st_mode & S_IFMT == S_IFDIR {directorySyncs += 1}
            return HealthReportDurability.live.sync(fd)
        })
        let replace=try XCTUnwrap(HealthReportController.prepare(data:new,destination:target,durability:durability));XCTAssertTrue(replace.commit());XCTAssertFalse(replace.commit())
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:target.path)[.posixPermissions] as? NSNumber)?.intValue,0o644)
        XCTAssertEqual(directorySyncs,1)
        XCTAssertEqual(try Data(contentsOf:target),new)
        let race=try XCTUnwrap(HealthReportController.prepare(data:old,destination:target))
        try Data("third fixture".utf8).write(to:target,options:.atomic)
        XCTAssertFalse(race.commit());race.discard();XCTAssertEqual(try Data(contentsOf:target),Data("third fixture".utf8))
        let link=root.appendingPathComponent("link.pdf");try FileManager.default.createSymbolicLink(at:link,withDestinationURL:target)
        XCTAssertNil(HealthReportController.prepare(data:new,destination:link))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath:root.path)),["fixture.pdf","link.pdf"])
        XCTAssertNil(HealthReportController.prepare(data:Data(count:5*1024*1024+1),destination:target))
    }
    func testRendererFailureNeverEnablesSaveOrChoosesDestination() {
        var captures=0
        let owner=HealthReportController(environment:.init(capture:{captures += 1;return HealthReportSnapshotTests.snapshot()},render:{_ in throw HealthReportPDF.Failure.invalid},prepareWrite:{_,_,_ in XCTFail("No prepared data")}))
        owner.open();XCTAssertEqual(captures,1);XCTAssertFalse(owner.canSave)
        owner.save{_ in XCTFail("No chooser on failed preview");return {}}
    }
}
