import Foundation
import Testing
@testable import MacOSOffloadCore

@Test func onlyAReplacedProgramThatCanRunEndsTheAgent() throws {
    let folder = try engineTemporaryDirectory()
    let files = FileManager.default
    func program(_ name: String, mode: Int = 0o755) throws -> String {
        try name.write(toFile: folder + "/" + name, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: folder + "/" + name)
        return folder + "/" + name
    }
    let link = folder + "/macos-offload"
    func point(to target: String?) throws {
        try? files.removeItem(atPath: link)
        if let target { try files.createSymbolicLink(atPath: link, withDestinationPath: target) }
    }
    let old = try program("old")
    try point(to: old)
    var file = ProgramFile(link)
    func ends(after looks: Int = 1) -> Bool { (0..<looks).map { _ in file.isReplaced() }.contains(true) }
    #expect(!ends(after: 2))

    try point(to: nil)
    #expect(!ends(after: 2), "an upgrade is under way")
    try point(to: try program("text", mode: 0o644))
    #expect(!ends(after: 2), "it cannot run")
    // Two different files in two looks: still being changed.
    try point(to: try program("half"))
    #expect(!ends())
    try point(to: try program("new"))
    #expect(!ends())
    #expect(ends())
    try point(to: old)
    #expect(!ends())

    var none = ProgramFile(nil)
    let first = none.isReplaced()
    #expect(!first)
}
