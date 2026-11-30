import XCTest
@testable import DictationKit

final class AudioInputRoutePolicyTests: XCTestCase {
    private let airPods = AudioInputDeviceInfo(id: 81, transport: .bluetooth, hasInput: true)
    private let macBookMic = AudioInputDeviceInfo(id: 92, transport: .builtIn, hasInput: true)
    private let macBookSpeakers = AudioInputDeviceInfo(id: 93, transport: .builtIn, hasInput: false)
    private let iPhoneMic = AudioInputDeviceInfo(id: 70, transport: .other, hasInput: true)
    private let usbMic = AudioInputDeviceInfo(id: 60, transport: .other, hasInput: true)

    func testBluetoothDefaultIsReplacedByBuiltInMicrophone() {
        XCTAssertEqual(
            AudioInputRoutePolicy.deviceToPin(
                lidClosed: false,
                defaultInput: airPods.id,
                devices: [iPhoneMic, airPods, macBookSpeakers, macBookMic]
            ),
            macBookMic.id
        )
    }

    func testBuiltInDefaultIsLeftAlone() {
        XCTAssertNil(AudioInputRoutePolicy.deviceToPin(
            lidClosed: false,
            defaultInput: macBookMic.id,
            devices: [airPods, macBookMic]
        ))
    }

    /// A wired or USB microphone was chosen on purpose and has no start-up silence.
    func testNonBluetoothDefaultIsLeftAlone() {
        XCTAssertNil(AudioInputRoutePolicy.deviceToPin(
            lidClosed: false,
            defaultInput: usbMic.id,
            devices: [usbMic, airPods, macBookMic]
        ))
    }

    /// A Mac with no microphone of its own: the headset is the only one there is.
    func testBluetoothDefaultStaysWhenThereIsNoBuiltInMicrophone() {
        XCTAssertNil(AudioInputRoutePolicy.deviceToPin(
            lidClosed: false,
            defaultInput: airPods.id,
            devices: [airPods, macBookSpeakers, iPhoneMic]
        ))
    }

    func testUnknownDefaultIsLeftAlone() {
        XCTAssertNil(AudioInputRoutePolicy.deviceToPin(
            lidClosed: false,
            defaultInput: nil,
            devices: [airPods, macBookMic]
        ))
        XCTAssertNil(AudioInputRoutePolicy.deviceToPin(
            lidClosed: false,
            defaultInput: 999,
            devices: [airPods, macBookMic]
        ))
    }

    /// A MacBook's own microphone is switched off in hardware while the lid is shut.
    /// Choosing it then would trade a late start for no audio at all.
    func testBluetoothDefaultStaysWhileTheLidIsClosed() {
        XCTAssertNil(AudioInputRoutePolicy.deviceToPin(
            lidClosed: true,
            defaultInput: airPods.id,
            devices: [airPods, macBookMic]
        ))
    }
}
