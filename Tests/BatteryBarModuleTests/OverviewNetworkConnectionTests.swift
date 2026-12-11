import AppKit
import XCTest
import BatteryBarCore
@testable import BatteryBar

// Issue #439 (B1): the Network card's three connection rows under the graph.
// Identifiers: overview.network.{connection,localIP,router} (+ .label for the row names),
// overview.network.connection.badge and overview.network.connection.icon.
// Rendering is synthetic and offscreen only.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let na = OverviewReading.unavailable(.missingSource)

private func display(_ connection: OverviewConnection, status: OverviewLiveStatus = .live) -> OverviewDisplay {
    OverviewDisplay(liveStatus: status, cpu: .value(4, displayTime: t0, isStale: false), gpu: na, memory: na,
                    temperature: na, fanRPM: na, download: .value(28_000, displayTime: t0, isStale: false),
                    upload: .value(11_000, displayTime: t0, isStale: false), batteryCharge: na, batteryHealth: na,
                    batteryCycles: na, batteryTemperature: na, disk: .unavailable(.missingSource),
                    connection: connection)
}

private func laidOut(_ display: OverviewDisplay, _ w: CGFloat = 856, _ h: CGFloat = 640) -> OverviewView {
    let view = OverviewView(display: display)
    view.frame = NSRect(x: 0, y: 0, width: w, height: h)
    view.layoutSubtreeIfNeeded()
    return view
}

private let wifi = OverviewConnection.connected(kind: .wifi, name: "Wi-Fi", localIP: "192.168.1.5",
                                                router: "192.168.1.1", isStale: false)

final class OverviewNetworkConnectionTests: XCTestCase {
    private func rows(_ view: NSView) -> [String?] {
        ["overview.network.connection", "overview.network.localIP", "overview.network.router"].map { ovText(view, $0) }
    }
    private func badge(_ view: NSView) -> OverviewConnectionBadge? {
        ovFind(view, "overview.network.connection.badge") as? OverviewConnectionBadge
    }

    func testTheRowsAreNamedConnectionLocalIPAndRouter() {
        let view = laidOut(display(wifi))
        XCTAssertEqual(["overview.network.connection.label", "overview.network.localIP.label", "overview.network.router.label"]
            .map { ovText(view, $0) }, ["Connection", "Local IP", "Router"])
    }

    func testWiFiShowsTheBlueBadgeWithTheWiFiIcon() {
        let view = laidOut(display(wifi))
        XCTAssertEqual(rows(view), ["Wi-Fi", "192.168.1.5", "192.168.1.1"])
        let b = badge(view)
        XCTAssertNotNil(b)
        XCTAssertTrue(b.map(ovShown) ?? false, "a connection shows its badge")
        XCTAssertEqual(b?.symbolName, "wifi")
        XCTAssertNotNil((ovFind(view, "overview.network.connection.icon") as? NSImageView)?.image, "the icon is drawn")
    }

    func testEthernetShowsTheCableIcon() {
        let view = laidOut(display(.connected(kind: .ethernet, name: "USB 10/100/1000 LAN", localIP: "10.0.0.7",
                                              router: "10.0.0.1", isStale: false)))
        XCTAssertEqual(rows(view), ["Ethernet", "10.0.0.7", "10.0.0.1"])
        XCTAssertEqual(badge(view)?.symbolName, "cable.connector")
    }

    func testAnotherKindShowsMacOSsNameOrConnected() {
        let bridge = laidOut(display(.connected(kind: .other, name: "Thunderbolt Bridge", localIP: "169.254.3.4",
                                                router: nil, isStale: false)))
        XCTAssertEqual(rows(bridge), ["Thunderbolt Bridge", "169.254.3.4", "—"], "a missing router shows the dash")
        XCTAssertEqual(badge(bridge)?.symbolName, "network")
        let vpn = laidOut(display(.connected(kind: nil, name: nil, localIP: nil, router: nil, isStale: false)))
        XCTAssertEqual(rows(vpn), ["Connected", "—", "—"])
        XCTAssertEqual(badge(vpn)?.symbolName, "network")
    }

    func testNotConnectedHasNoBadgeAndTwoDashes() {
        let view = laidOut(display(.notConnected))
        XCTAssertEqual(rows(view), ["Not connected", "—", "—"])
        XCTAssertFalse(badge(view).map(ovShown) ?? true, "no badge without a connection")
    }

    func testWaitingAndFailedStatesAreHonest() {
        let cases: [(OverviewConnection, String)] = [
            (.measuring, "Measuring…"), (.unavailable(.baselineRequired), "Measuring…"),
            (.unavailable(.unsupported), "Not supported"), (.unavailable(.failed), "Unavailable"),
            (.unavailable(.missingSource), "—"),
        ]
        for (connection, text) in cases {
            let view = laidOut(display(connection))
            XCTAssertEqual(rows(view), [text, "—", "—"], "\(connection)")
            XCTAssertFalse(badge(view).map(ovShown) ?? true, "\(connection) has no badge")
        }
        XCTAssertEqual(rows(laidOut(.unavailable)), ["—", "—", "—"], "a detached page claims nothing")
    }

    func testAnOldReadingKeepsItsValuesInAQuieterTone() {
        let view = laidOut(display(.connected(kind: .wifi, name: "Wi-Fi", localIP: "192.168.1.5",
                                              router: "192.168.1.1", isStale: true), status: .stale))
        XCTAssertEqual(rows(view), ["Wi-Fi", "192.168.1.5", "192.168.1.1"])
        let colors = ["overview.network.connection", "overview.network.localIP", "overview.network.router"]
            .map { (ovFind(view, $0) as? NSTextField)?.textColor }
        XCTAssertEqual(colors, [.secondaryLabelColor, .secondaryLabelColor, .secondaryLabelColor], "an old reading is not shown as live")
        let live = laidOut(display(wifi))
        XCTAssertEqual((ovFind(live, "overview.network.localIP") as? NSTextField)?.textColor, .labelColor)
    }

    /// The rows sit under the graph, inside the card, in order, with names on the left and values on the right.
    func testTheRowsFitUnderTheGraphAtEverySize() {
        for (w, h) in [(756, 620), (856, 640), (1096, 860)] as [(CGFloat, CGFloat)] {
            for connection in [wifi, .notConnected, .connected(kind: .other, name: "Thunderbolt Bridge",
                                                                localIP: "169.254.255.255", router: "169.254.255.254", isStale: false)] {
                let view = laidOut(display(connection), w, h)
                let tag = "\(w)x\(h) \(connection)"
                guard let card = ovFind(view, "overview.card.network"), let slot = ovFind(view, "overview.graph.network") else {
                    return XCTFail("\(tag) network card")
                }
                func local(_ id: String) -> CGRect {
                    guard let v = ovFind(view, id) else { XCTFail("\(tag) \(id) missing"); return .zero }
                    return ovTopFrame(v, in: card)
                }
                let graph = ovTopFrame(slot, in: card)
                var previous = graph.maxY
                for id in ["overview.network.connection", "overview.network.localIP", "overview.network.router"] {
                    let name = local("\(id).label")
                    let value = id == "overview.network.connection" && (badge(view).map(ovShown) ?? false)
                        ? local("overview.network.connection.badge") : local(id)
                    XCTAssertGreaterThanOrEqual(name.minY, previous, "\(tag) \(id) below the row above")
                    XCTAssertEqual(name.minX, 16, accuracy: 1, "\(tag) \(id) name on the left")
                    XCTAssertEqual(value.maxX, card.bounds.width - 16, accuracy: 1, "\(tag) \(id) value on the right")
                    XCTAssertEqual(value.midY, name.midY, accuracy: 1, "\(tag) \(id) one line")
                    XCTAssertLessThan(name.maxX, value.minX, "\(tag) \(id) name and value apart")
                    XCTAssertLessThanOrEqual(max(name.maxY, value.maxY), card.bounds.height - 8, "\(tag) \(id) inside the card")
                    previous = max(name.maxY, value.maxY)
                }
            }
        }
    }

    /// The connection state never moves or resizes any card.
    func testTheConnectionNeverChangesTheCards() {
        let states: [OverviewConnection] = [wifi, .notConnected, .measuring, .unavailable(.missingSource),
            .connected(kind: .other, name: "Thunderbolt Bridge", localIP: "255.255.255.255", router: "255.255.255.254", isStale: false)]
        for (w, h) in [(756, 620), (856, 640), (1096, 860)] as [(CGFloat, CGFloat)] {
            func frames(_ connection: OverviewConnection) -> [CGRect] {
                let view = laidOut(display(connection), w, h)
                return ["cpu", "memory", "temperature", "network", "battery", "disk"].map {
                    ovFind(view, "overview.card.\($0)")?.frame ?? .null
                }
            }
            let reference = frames(states[0])
            for connection in states.dropFirst() { XCTAssertEqual(frames(connection), reference, "\(w)x\(h) \(connection)") }
        }
    }

    /// Every text of ours, and any IPv4 address, shows in full at every window size: the value's frame
    /// is as wide as its text in the font it is drawn with. Only a long name macOS gives may shorten.
    func testNoValueIsCutOffAtAnySize() {
        let states: [OverviewConnection] = [
            wifi, .connected(kind: .ethernet, name: nil, localIP: "255.255.255.255", router: "255.255.255.254", isStale: false),
            .connected(kind: nil, name: nil, localIP: "192.168.100.200", router: "192.168.100.254", isStale: false),
            .notConnected, .measuring, .unavailable(.unsupported), .unavailable(.failed),
        ]
        for (w, h) in [(756, 620), (800, 620), (856, 640), (1096, 860)] as [(CGFloat, CGFloat)] {
            for connection in states {
                let view = laidOut(display(connection), w, h)
                for id in ["overview.network.connection", "overview.network.localIP", "overview.network.router"] {
                    guard let field = ovFind(view, id) as? NSTextField, let name = ovFind(view, "\(id).label") as? NSTextField else {
                        XCTFail("\(id) missing"); continue
                    }
                    let tag = "\(w)x\(h) \(connection) \(id)"
                    XCTAssertGreaterThanOrEqual(field.frame.width, ovMeasure(field.stringValue, field.font) - 0.5, "\(tag) cut off")
                    XCTAssertGreaterThanOrEqual(name.frame.width, ovMeasure(name.stringValue, name.font) - 0.5, "\(tag) name cut off")
                    XCTAssertGreaterThanOrEqual(field.font?.pointSize ?? 0, 10, "\(tag) stays readable")
                }
            }
        }
    }

    /// When the badge text can't fit beside its icon, the icon goes before the text is shortened.
    func testANarrowBadgeKeepsItsTextBeforeItsIcon() {
        // Issue #491 widened the cards; 580 pt gives a card as narrow as the old four-card row at 756 pt.
        let view = laidOut(display(.connected(kind: nil, name: nil, localIP: nil, router: nil, isStale: false)), 580, 620)
        XCTAssertEqual(ovText(view, "overview.network.connection"), "Connected")
        XCTAssertTrue(badge(view).map(ovShown) ?? false, "the badge stays")
        XCTAssertFalse((ovFind(view, "overview.network.connection.icon")).map(ovShown) ?? true, "its icon gives way")
        let wide = laidOut(display(wifi), 1096, 860)
        XCTAssertTrue((ovFind(wide, "overview.network.connection.icon")).map(ovShown) ?? false, "a roomy badge keeps its icon")
    }
}
