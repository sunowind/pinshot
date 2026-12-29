import Darwin
import Foundation
import TinycastExtRuntime

public enum PinshotCommand: String, Sendable, Equatable {
    case capture
    case pinClipboard = "pin-clipboard"

    public init?(command: String) {
        self.init(rawValue: command)
    }

    public var argument: String {
        switch self {
        case .capture: "--capture"
        case .pinClipboard: "--clipboard"
        }
    }
}

public enum PinshotLaunch {
    public static let openExecutablePath = "/usr/bin/open"

    /// Fixed argv for the thin adapter. Tinycast command arguments are never forwarded.
    public static func arguments(appPath: String, command: PinshotCommand) -> [String] {
        ["-g", "-n", appPath, "--args", command.argument]
    }

    public static func openExecutableURL() -> URL {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["PINSHOT_OPEN_EXECUTABLE"],
            override.hasPrefix("/")
        {
            return URL(fileURLWithPath: override)
        }
        #endif
        return URL(fileURLWithPath: openExecutablePath)
    }
}

public enum BoundAppPath {
    public static let resourceName = "pinshot-app-path"

    public static func load(executablePath: String = currentExecutablePath()) throws -> String {
        let executable = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        let resource = executable
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent(resourceName)
        let raw = try String(contentsOf: resource, encoding: .utf8)
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), !path.contains("\n"), !path.contains("\r") else {
            throw CocoaError(.coderReadCorrupt)
        }
        return path
    }

    public static func currentExecutablePath() -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        var size = UInt32(buffer.count)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else {
            return CommandLine.arguments[0]
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct PinshotLaunchError: Error, CustomStringConvertible, Sendable {
    public let status: Int32

    public init(status: Int32) {
        self.status = status
    }

    public var description: String { "open exited with status \(status)" }
}

public struct PinshotProcessLauncher: Sendable {
    public init() {}

    public func launch(arguments: [String]) throws {
        let process = Process()
        process.executableURL = PinshotLaunch.openExecutableURL()
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw PinshotLaunchError(status: process.terminationStatus)
        }
    }
}

public actor PinshotHandler {
    public init() {}

    public func handle(_ input: ExtensionInput, host: ExtensionHostClient) async throws {
        guard case .start(let start) = input else { return }
        let l10n = ExtensionL10n(start: start)

        guard let command = PinshotCommand(command: start.command) else {
            try await fail(l10n.text(
                "Unknown Pinshot command.", zh: "未知的 Pinshot 命令。"), host: host)
            return
        }

        do {
            let appPath = try BoundAppPath.load()
            let arguments = PinshotLaunch.arguments(appPath: appPath, command: command)
            try PinshotProcessLauncher().launch(arguments: arguments)
        } catch {
            try await fail(l10n.text(
                "Couldn’t open Pinshot. Check that Pinshot.app is available.",
                zh: "无法打开 Pinshot，请确认 Pinshot.app 可用。"), host: host)
            return
        }

        // No HUD on success: leave the screen clear for the capture/editor.
        try await host.finish()
    }

    private func fail(_ message: String, host: ExtensionHostClient) async throws {
        try await host.showFailure(message)
        try await host.finish()
    }
}
