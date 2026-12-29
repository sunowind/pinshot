import Foundation
import PinshotTinycastAdapter
import TinycastExtRuntime

@main
enum PinshotExtensionMain {
    static func main() async {
        let handler = PinshotHandler()
        do {
            try await ExtensionHostClient().run { input, host in
                try await handler.handle(input, host: host)
            }
        } catch is CancellationError {
            return
        } catch {
            FileHandle.standardError.write(Data("Pinshot Tinycast extension: \(error)\n".utf8))
            exit(1)
        }
    }
}
