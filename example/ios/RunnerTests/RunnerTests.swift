import Flutter
import UIKit
import XCTest

@testable import video_pool

class RunnerTests: XCTestCase {

  func testStartMonitoringTwiceIsANoOp() {
    let monitor = DeviceMonitor()
    let batteryWasOn = UIDevice.current.isBatteryMonitoringEnabled

    monitor.startMonitoring()
    let enabledByMonitor = monitor.enabledBatteryMonitoring
    monitor.startMonitoring()

    XCTAssertTrue(monitor.isMonitoring)
    XCTAssertEqual(monitor.enabledBatteryMonitoring, enabledByMonitor)

    monitor.stopMonitoring()
    XCTAssertFalse(monitor.isMonitoring)
    XCTAssertEqual(UIDevice.current.isBatteryMonitoringEnabled, batteryWasOn)

    // A second stop must not touch state it no longer owns.
    monitor.stopMonitoring()
    XCTAssertEqual(UIDevice.current.isBatteryMonitoringEnabled, batteryWasOn)
  }

  func testBatteryMonitoringEnabledElsewhereIsLeftOn() throws {
    UIDevice.current.isBatteryMonitoringEnabled = true
    // Some simulators refuse to turn battery monitoring on at all.
    try XCTSkipUnless(
      UIDevice.current.isBatteryMonitoringEnabled,
      "battery monitoring unavailable on this device")
    let monitor = DeviceMonitor()
    monitor.startMonitoring()
    XCTAssertFalse(monitor.enabledBatteryMonitoring)
    monitor.stopMonitoring()
    XCTAssertTrue(UIDevice.current.isBatteryMonitoringEnabled)
    UIDevice.current.isBatteryMonitoringEnabled = false
  }

  func testAudioCategoryNames() {
    XCTAssertEqual(VideoPoolPlugin.audioCategory(named: "ambient"), .ambient)
    XCTAssertEqual(VideoPoolPlugin.audioCategory(named: "soloAmbient"), .soloAmbient)
    XCTAssertEqual(VideoPoolPlugin.audioCategory(named: nil), .playback)
    XCTAssertEqual(VideoPoolPlugin.audioCategory(named: "playback"), .playback)
  }
}
