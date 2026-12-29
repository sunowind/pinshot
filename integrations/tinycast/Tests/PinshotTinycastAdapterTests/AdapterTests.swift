import XCTest
@testable import PinshotTinycastAdapter

final class AdapterTests: XCTestCase {
    func testCommandMapping() {
        XCTAssertEqual(PinshotCommand(command: "capture"), .capture)
        XCTAssertEqual(PinshotCommand(command: "pin-clipboard"), .pinClipboard)
        XCTAssertNil(PinshotCommand(command: "capture-extra"))
        XCTAssertEqual(PinshotCommand.capture.argument, "--capture")
        XCTAssertEqual(PinshotCommand.pinClipboard.argument, "--clipboard")
    }

    func testLaunchArgumentsAreFixed() {
        let app = "/tmp/My Apps/Pinshot.app"
        XCTAssertEqual(
            PinshotLaunch.arguments(appPath: app, command: .capture),
            ["-g", "-n", app, "--args", "--capture"])
        XCTAssertEqual(
            PinshotLaunch.arguments(appPath: app, command: .pinClipboard),
            ["-g", "-n", app, "--args", "--clipboard"])
        XCTAssertEqual(PinshotLaunch.arguments(appPath: app, command: .capture).count, 5)
    }

    func testBoundAppPathLoadsFromBundleResources() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "pinshot-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appending(path: "Contents/MacOS/pinshot")
        let resources = root.appending(path: "Contents/Resources")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data().write(to: executable)
        let bound = "/tmp/Fake Pinshot.app"
        try Data("\(bound)\n".utf8).write(to: resources.appending(path: BoundAppPath.resourceName))

        XCTAssertEqual(try BoundAppPath.load(executablePath: executable.path), bound)
    }

    func testBoundAppPathRejectsRelativePath() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "pinshot-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appending(path: "Contents/MacOS/pinshot")
        let resources = root.appending(path: "Contents/Resources")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data().write(to: executable)
        try Data("build/Pinshot.app\n".utf8).write(
            to: resources.appending(path: BoundAppPath.resourceName))

        XCTAssertThrowsError(try BoundAppPath.load(executablePath: executable.path))
    }
}
