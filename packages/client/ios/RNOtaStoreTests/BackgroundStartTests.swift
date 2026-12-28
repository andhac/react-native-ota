import XCTest

@testable import RNOtaStore

final class BackgroundStartTests: XCTestCase {
  func testOnlyABackgroundStateTogetherWithTheNonUIRoleIsCertain() {
    XCTAssertTrue(BackgroundStart.isCertain(stateIsBackground: true, role: TASK_NONUI_APPLICATION))

    // A normal launch of an app with scenes reads background too, with the foreground role.
    XCTAssertFalse(BackgroundStart.isCertain(stateIsBackground: true, role: TASK_FOREGROUND_APPLICATION))
    XCTAssertFalse(BackgroundStart.isCertain(stateIsBackground: false, role: TASK_NONUI_APPLICATION))
  }

  func testEveryOtherRoleAndNoAnswerAreCounted() {
    let others = [
      TASK_UNSPECIFIED, TASK_BACKGROUND_APPLICATION, TASK_DEFAULT_APPLICATION,
      TASK_DARWINBG_APPLICATION, TASK_THROTTLE_APPLICATION,
    ]
    for role in others {
      XCTAssertFalse(BackgroundStart.isCertain(stateIsBackground: true, role: role), "\(role)")
    }
    XCTAssertFalse(BackgroundStart.isCertain(stateIsBackground: true, role: nil))
  }
}
