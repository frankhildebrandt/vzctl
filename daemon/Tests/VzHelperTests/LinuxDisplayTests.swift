import Foundation
import Testing
import Virtualization
@testable import VzHelper

@Test(arguments: [false, true])
func linuxDisplayAndInputDevicesAreOptIn(enabled: Bool) throws {
    let vm = VZVirtualMachineConfiguration()
    VirtualMachineRuntime.configureGraphics(vm, enabled: enabled)
    if enabled {
        let graphics = try #require(vm.graphicsDevices.first as? VZVirtioGraphicsDeviceConfiguration)
        #expect(vm.graphicsDevices.count == 1)
        #expect(graphics.scanouts.count == 1)
        #expect(graphics.scanouts.first?.widthInPixels == 1920)
        #expect(graphics.scanouts.first?.heightInPixels == 1080)
        #expect(vm.keyboards.first is VZUSBKeyboardConfiguration)
        #expect(vm.pointingDevices.first is VZUSBScreenCoordinatePointingDeviceConfiguration)
    } else {
        #expect(vm.graphicsDevices.isEmpty)
        #expect(vm.keyboards.isEmpty)
        #expect(vm.pointingDevices.isEmpty)
    }
}

@Test func invalidGraphicsFlagCannotEnableADisplay() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data(#"{"resources":{"graphics":1}}"#.utf8).write(to: directory.appendingPathComponent("vm.json"))
    #expect(throws: HelperError.self) {
        try HelperArguments.manifestResources(bundleURL: directory)
    }
}
