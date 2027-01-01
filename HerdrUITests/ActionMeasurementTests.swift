import XCTest
import UIKit

final class ActionMeasurementTests: XCTestCase {
    func testMountedDuplicateActions() {
        let app = XCUIApplication.launched(mock: "list", environment: [
            "HERDR_AX_ACTION_MEASURE": "1", "HERDR_AX_PAIR_MEASURE": "1",
        ])
        let phase = app.staticTexts["pair-phase"].firstMatch
        let matches = app.buttons.matching(NSPredicate(format: "label == %@", "Escape"))
        let first = app.buttons["Escape"].firstMatch
        var readings: [String] = []
        for front in [1, 0] {
            guard poll(10, every: 0.1, { phase.exists && phase.label == "Front \(front)" }) else {
                return XCTFail("Fixture did not reach front \(front)")
            }
            let count = matches.count
            let prefix = "AXPAIR front=\(front) count=\(count)"
            func record(_ key: String, _ element: XCUIElement) {
                guard element.exists else {
                    readings.append("\(prefix) key=\(key) exists=false")
                    return
                }
                let rect = element.frame
                let frame = "\(rect.minX),\(rect.minY),\(rect.width),\(rect.height)"
                readings.append("\(prefix) key=\(key) exists=true hittable=\(element.isHittable) frame=\(frame)")
            }
            record("first", first)
            for index in 0..<count {
                record(String(index), matches.element(boundBy: index))
            }
            if front == 1 { app.buttons["pair-swap"].tap() }
        }
        let text = readings.joined(separator: "\n")
        print(text)
        let evidence = XCTAttachment(string: text)
        evidence.name = "Mounted duplicate Escape actions before and after foreground swap"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    func testMountedHiddenAndRemovedActions() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad measurement") }
        let app = XCUIApplication.launched(mock: "list", environment: ["HERDR_AX_ACTION_MEASURE": "1"])
        let all = app.descendants(matching: .any)
        let phase = all.matching(identifier: "phase").firstMatch
        let dismiss = all.matching(identifier: "dismiss").firstMatch
        var readings: [String] = []
        for step in 0...2 {
            guard poll(10, every: 0.1, { phase.exists && phase.label == "Step \(step)" }) else {
                return XCTFail("Fixture did not reach step \(step)")
            }
            for id in ["dismiss", "nested", "faded", "ordinary", "display", "unidentified"] {
                let element = id == "unidentified"
                    ? all.matching(NSPredicate(format: "label == %@", "No identifier")).firstMatch
                    : all.matching(identifier: id).firstMatch
                let exists = element.exists
                let hit = exists ? String(element.isHittable) : "n/a"
                let type = exists ? String(element.elementType.rawValue) : "n/a"
                let line = "AXACTION step=\(step) id=\(id) exists=\(exists) hittable=\(hit) type=\(type)"
                readings.append(line)
                print(line)
            }
            if step == 0 {
                dismiss.tap()
            } else if step == 1 {
                app.buttons["remove"].tap()
            }
        }
        let evidence = XCTAttachment(string: readings.joined(separator: "\n"))
        evidence.name = "Mounted, hidden and removed accessibility actions"
        evidence.lifetime = .keepAlways
        add(evidence)
    }
}
