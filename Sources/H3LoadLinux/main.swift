// `h3load` on Linux (#0227): sws-bench's HTTP/3 load client on its own, since sws-bench itself is
// not built on Linux (Network.framework, #0156). The other files here link to sws-bench's.
import Foundation

enum JSONOutput {
    static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

do {
    exit(try H3LoadCommand.run(Array(CommandLine.arguments.dropFirst())))
} catch {
    printError("h3load: \(error)")
    exit(2)
}
