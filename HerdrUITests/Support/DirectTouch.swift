import XCTest

/// Touches the screen at `point` at once. `tap()` first waits for the app to be idle, so it can
/// never press during a motion, as a finger does. XCTest offers no public call without that wait;
/// this uses the event record its own taps send. For an upright device: the point is not rotated.
/// Returns false when XCTest no longer has that record or did not send the touch.
@discardableResult
func touchAtOnce(_ point: CGPoint) -> Bool {
    typealias InitRecord = @convention(c) (AnyObject, Selector, NSString, Int) -> Unmanaged<AnyObject>
    typealias InitPath = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Unmanaged<AnyObject>
    typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
    typealias Send = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> Bool
    let initRecord = NSSelectorFromString("initWithName:interfaceOrientation:")
    let initPath = NSSelectorFromString("initForTouchAtPoint:offset:")
    let lift = NSSelectorFromString("liftUpAtOffset:")
    let add = NSSelectorFromString("addPointerEventPath:")
    let send = NSSelectorFromString("synthesizeWithError:")

    guard let recordType = NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type,
          let pathType = NSClassFromString("XCPointerEventPath") as? NSObject.Type,
          recordType.instancesRespond(to: initRecord), recordType.instancesRespond(to: add),
          recordType.instancesRespond(to: send),
          pathType.instancesRespond(to: initPath), pathType.instancesRespond(to: lift),
          let blank = (recordType as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject,
          let empty = (pathType as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject
    else { return false }

    let upright = UIInterfaceOrientation.portrait.rawValue
    guard let record = unsafeBitCast(blank.method(for: initRecord), to: InitRecord.self)(
              blank, initRecord, "touch at once", upright).takeUnretainedValue() as? NSObject,
          let path = unsafeBitCast(empty.method(for: initPath), to: InitPath.self)(
              empty, initPath, point, 0).takeUnretainedValue() as? NSObject
    else { return false }
    unsafeBitCast(path.method(for: lift), to: Lift.self)(path, lift, 0.05)
    _ = record.perform(add, with: path)
    return unsafeBitCast(record.method(for: send), to: Send.self)(record, send, nil)
}
