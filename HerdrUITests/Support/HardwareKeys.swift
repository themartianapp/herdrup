import ObjectiveC
import XCTest

extension XCUIApplication {
    /// A key of a hardware keyboard that is pressed alone.
    enum HardwareKey: UInt32 {
        // Usages on USB HID's keyboard page.
        case returnKey = 0x28, escape = 0x29, tab = 0x2B, upArrow = 0x52
    }

    /// Presses `key` as a keyboard does. In the simulator `typeKey` reports Escape and Return
    /// pressed alone as sent, but they never reach the app. XCTest offers no public call for the
    /// key event itself; this uses the one behind its own device buttons, and fails the test when
    /// XCTest no longer has it or did not send the key.
    func pressHardwareKey(_ key: HardwareKey, file: StaticString = #filePath, line: UInt = #line) {
        // The simulator loses the key it attaches its keyboard for: one that does nothing first.
        typeKey(.F19, modifierFlags: .control)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(sendKeyEvent(key.rawValue), "the \(key) key could not be sent", file: file, line: line)
    }

    private func sendKeyEvent(_ usage: UInt32) -> Bool {
        typealias MakeEvent = @convention(c) (AnyClass, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
        typealias Send = @convention(c) (AnyObject, Selector, AnyObject, UnsafeMutableRawPointer?) -> Bool
        let makeEvent = NSSelectorFromString("deviceEventWithPage:usage:duration:")
        let send = NSSelectorFromString("performDeviceEvent:error:")
        let keyboardPage: UInt32 = 0x07

        guard let eventType: AnyClass = NSClassFromString("XCDeviceEvent"),
              let maker = class_getClassMethod(eventType, makeEvent),
              let sender = class_getInstanceMethod(XCUIDevice.self, send),
              let event = unsafeBitCast(method_getImplementation(maker), to: MakeEvent.self)(
                  eventType, makeEvent, keyboardPage, usage, 0.05)?.takeUnretainedValue()
        else { return false }
        return unsafeBitCast(method_getImplementation(sender), to: Send.self)(XCUIDevice.shared, send, event, nil)
    }
}
