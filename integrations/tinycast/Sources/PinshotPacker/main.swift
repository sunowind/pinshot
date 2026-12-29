import Foundation
import ImageIO
import TinycastExtRuntime

struct PackError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func pack(source: URL, binary: URL, destination: URL, appPath: String) throws {
    let files = FileManager.default
    let id = source.lastPathComponent
    var manifest = try ExtensionManifest.validated(
        from: Data(contentsOf: source.appending(path: "extension.json")))
    guard manifest.id == id, destination.lastPathComponent == "\(id).tcext" else {
        throw PackError("Manifest id must match the source directory and bundle stem")
    }
    guard appPath.hasPrefix("/"), !appPath.contains("\n"), !appPath.contains("\r") else {
        throw PackError("Bound app path must be an absolute single-line path")
    }

    let stage = destination.deletingLastPathComponent().appending(path: ".pack-\(UUID())")
    try files.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: stage) }
    let contents = stage.appending(path: "Contents")
    let resources = contents.appending(path: "Resources")
    let executable = contents.appending(path: "MacOS/\(id)")
    try files.createDirectory(at: resources, withIntermediateDirectories: true)
    try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.copyItem(at: binary, to: executable)
    guard try executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
        files.isExecutableFile(atPath: executable.path)
    else { throw PackError("Expected an executable file for \(id)") }

    try files.copyItem(at: source.appending(path: "assets"), to: resources.appending(path: "assets"))
    for path in Set([manifest.icon] + manifest.commands.compactMap(\.icon)) {
        let icon = resources.resolvingSymlinksInPath().appending(path: path)
        guard icon.resolvingSymlinksInPath().path == icon.path,
            try icon.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
            let image = CGImageSourceCreateWithURL(icon as CFURL, nil),
            CGImageSourceGetType(image) as String? == "public.png",
            CGImageSourceCreateImageAtIndex(image, 0, nil) != nil
        else { throw PackError("Expected a regular PNG icon at \(path) without symlinks") }
    }

    manifest.api = .current
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(manifest).write(to: resources.appending(path: "extension.json"))
    try Data("\(appPath)\n".utf8).write(to: resources.appending(path: "pinshot-app-path"))

    if files.fileExists(atPath: destination.path) {
        _ = try files.replaceItemAt(destination, withItemAt: stage)
    } else {
        try files.moveItem(at: stage, to: destination)
    }
}

do {
    guard CommandLine.arguments.count == 5 else {
        throw PackError(
            "Usage: PinshotPacker <source-dir> <binary> <destination.tcext> <absolute-app-path>")
    }
    try pack(
        source: URL(filePath: CommandLine.arguments[1]), binary: URL(filePath: CommandLine.arguments[2]),
        destination: URL(filePath: CommandLine.arguments[3]), appPath: CommandLine.arguments[4])
} catch {
    FileHandle.standardError.write(Data("Pack failed: \(error)\n".utf8))
    exit(1)
}
