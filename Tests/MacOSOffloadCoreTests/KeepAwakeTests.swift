import Foundation
import IOKit.pwr_mgt
import Testing
@testable import MacOSOffloadCore

/// What macOS knows about this process.
private func assertions() -> [String] {
    var all: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess,
          let table = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
    let own = table[NSNumber(value: getpid())] ?? []
    return own.compactMap { $0[kIOPMAssertionNameKey] as? String }.filter { $0.hasPrefix("macos-offload") }
}

@Test func theMacStaysAwakeOnlyWhileACommandMovesOrDetaches() throws {
    let long = [["mounts", "install"], ["mounts", "restore", "--only", "archives"], ["mounts", "recover"], ["mounts", "compact"],
                ["eject"], ["mounts", "eject"], ["setup"], ["mounts", "repair", "--load"], ["mounts", "uninstall"], ["repair"],
                ["xcodes", "runtime-import", "/Runtime.dmg"], ["xcodes", "adopt", "/Applications/Xcode.app"]]
    for command in long {
        let name = "macos-offload " + command.prefix(["mounts", "xcodes"].contains(command[0]) ? 2 : 1).joined(separator: " ")
        KeepAwake.during(command) { #expect(assertions().contains(name), "\(command)") }
        #expect(!assertions().contains(name))
        #expect(throws: CommandError.self) { try KeepAwake.during(command) { throw CommandError("no") } }
        #expect(!assertions().contains(name))
    }
    for command in [["mounts", "agent"], ["mounts", "status"], ["wrap-xcodebuild", "build"], ["eject", "--dry-run"], [], ["mounts"]] {
        KeepAwake.during(command) { #expect(assertions().isEmpty, "\(command)") }
    }
}
