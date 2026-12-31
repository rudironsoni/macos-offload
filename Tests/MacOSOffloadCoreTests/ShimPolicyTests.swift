import Foundation
import Testing
@testable import MacOSOffloadCore

// MARK: - what a command needs

@Test func xcodebuildCommandsThatNeverTouchTheDiskPassThrough() {
    let commands: [[String]] = [
        ["-version"], ["-usage"], ["-help"], ["-license"], ["-showsdks"],
        ["-runFirstLaunch"], ["-checkFirstLaunchStatus"],
        ["-downloadPlatform", "iOS"], ["-downloadAllPlatforms"],
        ["-importPlatform", "/tmp/x.dmg"], ["-downloadComponent", "MetalToolchain"],
        ["-create-xcframework", "-framework", "A.framework", "-output", "A.xcframework"],
        ["-find-executable", "clang"], ["-find-library", "libz.tbd"],
        ["-sdk", "iphoneos", "-version"]
    ]
    for arguments in commands {
        #expect(ShimPolicy.xcodebuild(arguments, config: shimConfig) == .passThrough, "\(arguments)")
    }
}

@Test func xcodebuildBuildsNeedTheDisk() {
    let commands: [[String]] = [
        [], ["build"], ["-scheme", "App"], ["-scheme", "App", "test"], ["clean", "build"],
        ["-workspace", "A.xcworkspace", "-scheme", "App", "archive"],
        ["build-for-testing"], ["test-without-building"], ["analyze"], ["docbuild"],
        ["-resolvePackageDependencies"], ["-scheme", "App", "CODE_SIGNING_ALLOWED=NO"]
    ]
    for arguments in commands {
        #expect(ShimPolicy.xcodebuild(arguments, config: shimConfig) == .requiresStorage, "\(arguments)")
    }
}

@Test func xcodebuildQueriesAndExportsRunWithOrWithoutTheDisk() {
    let commands: [[String]] = [
        ["-list"], ["-list", "-json"], ["-showBuildSettings", "-scheme", "App"], ["-showdestinations", "-scheme", "App"],
        ["-exportArchive", "-archivePath", "/tmp/A.xcarchive", "-exportPath", "/tmp/out", "-exportOptionsPlist", "e.plist"],
        ["-exportLocalizations", "-localizationPath", "/tmp/l", "-project", "A.xcodeproj"],
        ["-exportNotarizedApp", "-archivePath", "/tmp/A.xcarchive", "-exportPath", "/tmp/out"]
    ]
    for arguments in commands {
        #expect(ShimPolicy.xcodebuild(arguments, config: shimConfig) == .prefersStorage, "\(arguments)")
    }
}

@Test func aBuildThatKeepsItsDataElsewhereDoesNotNeedTheDisk() {
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "-derivedDataPath", "/tmp/dd", "build"], config: shimConfig) == .prefersStorage)
    // Pointing at the managed folder or at the disk itself still needs the disk.
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "-derivedDataPath", shimConfig.mountDerivedDataMount], config: shimConfig) == .requiresStorage)
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "-derivedDataPath", "\(shimConfig.root)/dd"], config: shimConfig) == .requiresStorage)
    // An archive also writes to the Archives folder unless it is told where to go.
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "-derivedDataPath", "/tmp/dd", "archive"], config: shimConfig) == .requiresStorage)
    #expect(ShimPolicy.xcodebuild(["-scheme", "App", "-derivedDataPath", "/tmp/dd", "-archivePath", "/tmp/A.xcarchive", "archive"], config: shimConfig) == .prefersStorage)
}

@Test func simctlNeedsTheDiskExceptForHelpRuntimesAndForeignDeviceSets() {
    for arguments in [[], ["help"], ["help", "boot"], ["list", "devicetypes"], ["list", "runtimes"], ["runtime", "list"], ["--set", "/tmp/set", "list"]] as [[String]] {
        #expect(ShimPolicy.simctl(arguments, config: shimConfig) == .passThrough, "\(arguments)")
    }
    for arguments in [["list"], ["list", "devices"], ["list", "-j"], ["boot", "X"], ["create", "A", "B", "C"], ["install", "booted", "A.app"], ["erase", "all"], ["--set", shimConfig.deviceMount, "list"]] as [[String]] {
        #expect(ShimPolicy.simctl(arguments, config: shimConfig) == .requiresStorage, "\(arguments)")
    }
}

@Test func plainXcrunToolsNeverNeedTheDisk() {
    #expect(ShimPolicy.xcrun(["swift", "--version"], config: shimConfig) == .passThrough)
    #expect(ShimPolicy.xcrun(["--find", "clang"], config: shimConfig) == .passThrough)
    #expect(ShimPolicy.xcrun(["--show-sdk-path"], config: shimConfig) == .passThrough)
    #expect(ShimPolicy.xcrun([], config: shimConfig) == .passThrough)
    #expect(ShimPolicy.xcrun(["simctl", "list", "devices"], config: shimConfig) == .requiresStorage)
    #expect(ShimPolicy.xcrun(["--sdk", "iphoneos", "simctl", "help"], config: shimConfig) == .passThrough)
    #expect(ShimPolicy.xcrun(["xcodebuild", "-version"], config: shimConfig) == .passThrough)
    #expect(ShimPolicy.xcrun(["xcodebuild", "-scheme", "App"], config: shimConfig) == .requiresStorage)
}

// MARK: - what the wrapper does with it

@Test func withTheDiskPresentTheUsersArgumentsAreKeptExactly() throws {
    let arguments = ["-workspace", "A.xcworkspace", "-scheme", "App", "-derivedDataPath", "/tmp/mine", "-clonedSourcePackagesDirPath", "/tmp/pkgs", "SYMROOT=/tmp/sym", "build"]

    let plan = WrapperRunner.plan(.xcodebuild, arguments: arguments, config: shimConfig, environment: [:]) { shimConfig }

    #expect(plan == .exec(executable: "/usr/bin/xcodebuild", arguments: arguments, environment: ["TMPDIR": "\(shimConfig.tmp)/", "NSUnbufferedIO": "YES"], warning: nil))
}

@Test func nothingIsForcedOnABuildAnyMore() throws {
    let plan = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App", "build"], config: shimConfig, environment: [:]) { shimConfig }

    guard case .exec(_, let arguments, _, _) = plan else {
        Issue.record("expected exec, got \(plan)")
        return
    }
    #expect(arguments == ["-clonedSourcePackagesDirPath", shimConfig.packageCache, "-scheme", "App", "build"])
    #expect(!arguments.contains { $0.hasPrefix("SYMROOT=") || $0.hasPrefix("OBJROOT=") || $0.contains("MODULE_CACHE") || $0 == "-derivedDataPath" })
}

@Test func aBuildIsRefusedWithAnExplanationWhenTheDiskIsAway() throws {
    let plan = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App", "build"], config: shimConfig, environment: [:]) {
        throw CommandError("configured external root is not available: /Volumes/X", exitCode: 69)
    }

    guard case .refuse(let message, let exitCode) = plan else {
        Issue.record("expected refuse, got \(plan)")
        return
    }
    #expect(exitCode == 69)
    #expect(message.hasPrefix("macos-offload: xcodebuild was not started"))
    #expect(message.contains("configured external root is not available: /Volumes/X"))
    #expect(message.contains("Permission denied"))
    #expect(message.contains("-derivedDataPath"))
    #expect(message.contains("MACOS_OFFLOAD_SHIM_BYPASS=1"))
}

@Test func aCommandThatCanLiveWithoutTheDiskRunsWithOneWarningLine() throws {
    let plan = WrapperRunner.plan(.xcodebuild, arguments: ["-list"], config: shimConfig, environment: [:]) {
        throw CommandError("configured external root is not available: /Volumes/X", exitCode: 69)
    }

    guard case .exec(let executable, let arguments, let environment, let warning) = plan else {
        Issue.record("expected exec, got \(plan)")
        return
    }
    #expect(executable == "/usr/bin/xcodebuild")
    #expect(arguments == ["-list"])
    #expect(environment["TMPDIR"] == nil)   // no TMPDIR on a disk that is not there
    #expect(warning?.contains("\n") == false)
    #expect(warning?.hasPrefix("macos-offload: warning:") == true)
}

@Test func passThroughCommandsNeverLookAtTheDisk() throws {
    for (kind, arguments) in [(WrapperKind.xcodebuild, ["-version"]), (.simctl, ["help"]), (.xcrun, ["--find", "clang"])] {
        let plan = WrapperRunner.plan(kind, arguments: arguments, config: shimConfig, environment: [:]) {
            Issue.record("\(kind) \(arguments) must not prepare the disk")
            return shimConfig
        }
        guard case .exec(_, _, let environment, let warning) = plan else {
            Issue.record("expected exec, got \(plan)")
            continue
        }
        #expect(environment.isEmpty)
        #expect(warning == nil)
    }
}

@Test func simctlIsExecutedNotBufferedAndRefusedWhenTheDiskIsAway() throws {
    let present = WrapperRunner.plan(.simctl, arguments: ["boot", "ABCD"], config: shimConfig, environment: [:]) { shimConfig }
    #expect(present == .exec(executable: "/usr/bin/xcrun", arguments: ["simctl", "boot", "ABCD"], environment: ["TMPDIR": "\(shimConfig.tmp)/"], warning: nil))

    let away = WrapperRunner.plan(.simctl, arguments: ["list", "devices"], config: shimConfig, environment: [:]) {
        throw CommandError("configured external root is not available: /Volumes/X", exitCode: 69)
    }
    guard case .refuse(let message, let exitCode) = away else {
        Issue.record("expected refuse, got \(away)")
        return
    }
    #expect(exitCode == 69)
    #expect(message.contains("simctl was not started"))
    #expect(message.contains("empty list"))
}

@Test func theBypassVariableRunsTheRealToolUntouched() throws {
    let plan = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App"], config: shimConfig, environment: ["MACOS_OFFLOAD_SHIM_BYPASS": "1"]) {
        Issue.record("bypass must not prepare the disk")
        return shimConfig
    }
    #expect(plan == .exec(executable: "/usr/bin/xcodebuild", arguments: ["-scheme", "App"], environment: [:], warning: nil))
}

@Test func onlyTheLeadingOptionsOfTheShimAreTakenFromTheArguments() {
    let split = WrapperInvocation.split(["--root", "/Volumes/X", "--home", "/Users/me", "swift", "build", "--root", "/keep", "--home"])
    #expect(split.root == "/Volumes/X")
    #expect(split.home == "/Users/me")
    #expect(split.toolArguments == ["swift", "build", "--root", "/keep", "--home"])

    let none = WrapperInvocation.split(["-scheme", "App", "--root", "/keep"])
    #expect(none.root == nil && none.home == nil)
    #expect(none.toolArguments == ["-scheme", "App", "--root", "/keep"])
}

// MARK: - the shim scripts

@Test func shimsFallBackToTheRealToolWhenTheBinaryIsGone() {
    let shims = ShimTemplates.renderAll(config: shimConfig, toolPath: "/opt/homebrew/bin/macos-offload")
    let real: [String: String] = ["xcrun": "/usr/bin/xcrun", "simctl": "/usr/bin/xcrun simctl", "xcodebuild": "/usr/bin/xcodebuild"]
    for shim in shims {
        let fallback = real[shim.name]
        #expect(shim.body.contains("if [ ! -x /opt/homebrew/bin/macos-offload ]; then"), "\(shim.name)")
        #expect(shim.body.contains("exec \(fallback ?? "?") \"$@\""), "\(shim.name)")
    }
}

private let shimConfig = StorageConfig(root: "/Volumes/ExternalXcode", home: "/Users/rudi")

@Test func temporaryFilesAndPackagesFollowTheVolumeToWhereItIsMountedNow() throws {
    let moved = shimConfig.replacingRoot("/Volumes/ExternalXcode 1")

    let plan = WrapperRunner.plan(.xcodebuild, arguments: ["-scheme", "App"], config: shimConfig, environment: [:]) { moved }

    #expect(plan == .exec(
        executable: "/usr/bin/xcodebuild",
        arguments: ["-clonedSourcePackagesDirPath", "/Volumes/ExternalXcode 1/Xcode/PackageCache", "-scheme", "App"],
        environment: ["TMPDIR": "/Volumes/ExternalXcode 1/Xcode/tmp/", "NSUnbufferedIO": "YES"],
        warning: nil
    ))
}
