import Foundation
import Testing
@testable import ConfigFile

// Security fixes in the status file and the control commands (#0270, #0271).
@Suite struct ControlFileTests {
    @Test(.timeLimit(.minutes(1))) func replacedFilesNeverFollowLinks() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "photon-hardening-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let victim = folder.appending(path: "victim").path, link = folder.appending(path: "cert-renew").path
        try "keep".write(toFile: victim, atomically: false, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: victim)
        try ServerStatus.replaceFile(at: link, with: Data("due\n".utf8), mode: 0o600)
        #expect(try String(contentsOfFile: victim, encoding: .utf8) == "keep")
        #expect(try String(contentsOfFile: link, encoding: .utf8) == "due\n")
        let attributes = try FileManager.default.attributesOfItem(atPath: link)
        #expect(attributes[.type] as? FileAttributeType == .typeRegular)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["cert-renew", "victim"])
    }

    /// Our own process belongs to the owner of a file we wrote; pid 1 is root's.
    @Test(.timeLimit(.minutes(1))) func onlyTheOwnersProcessIsSignalled() throws {
        #expect(ServerStatus.owner(ofProcess: getpid()) == geteuid())
        #expect(ServerStatus.owner(ofProcess: 1) == 0)
        #expect(ServerStatus.owner(ofProcess: 0x3FFF_FFFF) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func checkDoesNotCreateTheAccessLog() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "photon-hardening-\(UUID())")
        try FileManager.default.createDirectory(at: folder.appending(path: "Public"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appending(path: "c.json").path
        func handler(_ log: String) throws {
            try #"{"accessLog": {"path": "\#(log)"}}"#.write(toFile: config, atomically: false, encoding: .utf8)
            _ = try ConfigFile.load(path: config).settings.makeHandler()
        }
        try handler("access.log")
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "access.log").path))
        #expect(throws: ConfigFileError.self) { try handler("missing/access.log") }
        #expect(throws: ConfigFileError.self) { try handler("Public") }
    }
}
