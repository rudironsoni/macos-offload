import Testing
@testable import MacOSOffloadCore

@Test(arguments: ["--help", "-h"]) func helpWorksAfterEveryCommand(_ flag: String) {
    for command in ["setup", "doctor", "repair", "init", "mount", "unmount", "install-shims", "install-launchd", "uninstall-launchd",
                    "eject", "components", "tools", "version"] {
        #expect(HelpTopic.requested(by: [command, flag]) == .general, "\(command)")
    }
    for (line, topic) in [(["mounts"], HelpTopic.mounts), (["mounts", "install", "--root", "/x"], .mounts), (["mounts", "compact"], .mounts),
                          (["sim"], .sim), (["sim", "recreate"], .sim), (["xcodes", "doctor"], .xcodes), (["xcodes", "env", "install"], .xcodes),
                          (["daemon", "install"], .daemon), (["launchd", "install"], .launchd)] {
        #expect(HelpTopic.requested(by: line + [flag]) == topic, "\(line)")
    }
    #expect(HelpTopic.requested(by: ["mounts", flag, "restore", "--unload"]) == .mounts)
}

@Test func helpForAnotherProgramIsNotOurs() {
    for line in [["tools", "run", "go", "--", "go", "--help"], ["xcodes", "run", "Xcode.app", "--", "xcodebuild", "-h"],
                 ["wrap-xcrun", "--help"], ["wrap-simctl", "--root", "/x", "--help"], ["wrap-xcodebuild", "-h"],
                 ["mounts", "status"], ["nonsense", "--help"], ["help"], []] {
        #expect(HelpTopic.requested(by: line) == nil, "\(line)")
    }
}
