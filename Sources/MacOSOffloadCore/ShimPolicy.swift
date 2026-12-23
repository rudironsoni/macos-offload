import Foundation

public enum WrapperKind: Sendable {
    case xcrun
    case simctl
    case xcodebuild
}

/// How much a wrapped command depends on the external disk.
public enum ShimNeed: Equatable, Sendable {
    /// Never touches the managed folders. Runs exactly as typed, the disk is not even looked at.
    case passThrough
    /// Uses the disk when it is there. Without it the command still runs, with one warning line.
    case prefersStorage
    /// Writes to a managed folder. Without the disk it is not started.
    case requiresStorage
}

/// Why an xcodebuild command needs the disk. Used to explain a refusal.
public enum XcodebuildBlocker: Equatable, Sendable {
    /// DerivedData would go to the managed folder or to the disk.
    case buildData
    /// The build data is elsewhere, but the archive would go to the managed Archives folder.
    case archive
    /// The destination is a simulator, and the simulators are on the disk.
    case simulator
}

/// Decides what a command needs before anything else happens.
public enum ShimPolicy {
    // MARK: xcodebuild

    private static let xcodebuildPassThrough: Set<String> = [
        "-version", "-usage", "-help", "-license", "-showsdks",
        "-runFirstLaunch", "-checkFirstLaunchStatus",
        "-downloadPlatform", "-downloadAllPlatforms", "-importPlatform",
        "-downloadComponent", "-importComponent", "-showComponent", "-deleteComponent",
        "-create-xcframework", "-find-executable", "-find-library",
        "-prepareDeviceSupport", "-convert-project"
    ]

    /// These read a project or an archive. They may want DerivedData, but they are worth
    /// running without it and fail by themselves when they cannot.
    private static let xcodebuildPrefers: Set<String> = [
        "-list", "-showBuildSettings", "-showBuildSettingsForIndex", "-showdestinations", "-showTestPlans",
        "-exportArchive", "-exportNotarizedApp", "-exportLocalizations", "-importLocalizations"
    ]

    /// These never load a project, so there are no packages to resolve.
    private static let xcodebuildWithoutProject: Set<String> = ["-exportArchive", "-exportNotarizedApp"]

    /// Options that are followed by a value. The value is never an action or a mode, whatever
    /// it looks like: a scheme may be called "archive".
    private static let xcodebuildOptionsWithValue: Set<String> = [
        "-project", "-target", "-workspace", "-scheme", "-configuration", "-xcconfig", "-arch", "-sdk",
        "-toolchain", "-destination", "-destination-timeout", "-jobs",
        "-maximum-concurrent-test-device-destinations", "-maximum-concurrent-test-simulator-destinations",
        "-parallel-testing-enabled", "-parallel-testing-worker-count", "-maximum-parallel-testing-workers",
        "-convert-project", "-find-executable", "-find-library",
        "-enableAddressSanitizer", "-enableThreadSanitizer", "-enableUndefinedBehaviorSanitizer",
        "-resultBundlePath", "-resultStreamPath", "-resultBundleVersion",
        "-clonedSourcePackagesDirPath", "-derivedDataPath", "-archivePath", "-exportOptionsPlist",
        "-enableCodeCoverage", "-enableCodesizeProfile", "-codesizeProfileOutputDir", "-exportPath",
        "-localizationPath", "-exportLanguage", "-defaultLanguage", "-xctestrun", "-testProductsPath",
        "-enablePerformanceTestsDiagnostics", "-testPlan", "-only-testing", "-skip-testing",
        "-test-timeouts-enabled", "-default-test-execution-time-allowance",
        "-maximum-test-execution-time-allowance", "-test-iterations", "-test-repetition-relaunch-enabled",
        "-only-test-configuration", "-skip-test-configuration", "-collect-test-diagnostics",
        "-testLanguage", "-testRegion", "-test-enumeration-style", "-test-enumeration-format",
        "-test-enumeration-output-path", "-packageCachePath", "-packageAuthorizationProvider",
        "-defaultPackageRegistryURL", "-packageDependencySCMToRegistryTransformation",
        "-packageFingerprintPolicy", "-packageSigningEntityPolicy",
        "-authenticationKeyPath", "-authenticationKeyID", "-authenticationKeyIssuerID", "-scmProvider",
        "-platform", "-osVersion", "-modelCode", "-architecture", "-importPath",
        "-downloadPlatform", "-importPlatform", "-downloadComponent", "-importComponent",
        "-deleteComponent", "-showComponent"
    ]

    /// The arguments without the values of options: what is left are options, actions and
    /// build settings.
    static func xcodebuildWords(_ arguments: [String]) -> [String] {
        var words: [String] = []
        var index = 0
        while index < arguments.count {
            words.append(arguments[index])
            index += xcodebuildOptionsWithValue.contains(arguments[index]) ? 2 : 1
        }
        return words
    }

    public static func xcodebuild(_ arguments: [String], config: StorageConfig) -> ShimNeed {
        let words = xcodebuildWords(arguments)
        if words.contains(where: xcodebuildPassThrough.contains) {
            return .passThrough
        }
        if words.contains(where: xcodebuildPrefers.contains) {
            return .prefersStorage
        }
        return xcodebuildBlocker(arguments, config: config) == nil ? .prefersStorage : .requiresStorage
    }

    /// For a command that builds: what ties it to the disk, or nil when nothing does.
    public static func xcodebuildBlocker(_ arguments: [String], config: StorageConfig) -> XcodebuildBlocker? {
        // The simulators are on the disk wherever the build data goes.
        if values(of: "-destination", in: arguments).contains(where: { $0.localizedCaseInsensitiveContains("simulator") }) {
            return .simulator
        }
        // A build needs the disk unless it was told to keep its data somewhere that is not a
        // managed folder and not on the disk.
        guard let derivedData = value(of: "-derivedDataPath", in: arguments),
              isElsewhere(derivedData, config: config) else {
            return .buildData
        }
        if xcodebuildWords(arguments).contains("archive") {
            guard let archive = value(of: "-archivePath", in: arguments), isElsewhere(archive, config: config) else {
                return .archive
            }
        }
        return nil
    }

    /// True when the command loads a project, and so may resolve Swift packages.
    static func xcodebuildLoadsProject(_ arguments: [String]) -> Bool {
        let words = xcodebuildWords(arguments)
        return !words.contains(where: xcodebuildPassThrough.contains)
            && !words.contains(where: xcodebuildWithoutProject.contains)
    }

    // MARK: simctl

    private static let simctlHelp: Set<String> = ["help", "-h", "--help", "--version"]
    /// What `simctl list` can show without the disk: both live on the internal disk.
    private static let simctlInternalLists: Set<String> = ["runtimes", "devicetypes"]

    public static func simctl(_ arguments: [String], config: StorageConfig) -> ShimNeed {
        var rest = arguments[...]
        while let option = rest.first, option == "--set" || option == "--profiles" {
            let path = rest.dropFirst().first
            rest = rest.dropFirst(2)
            // Someone else's device set is none of our business.
            if option == "--set", let path, !isManagedOrOnDisk(path, config: config) {
                return .passThrough
            }
        }
        guard let command = rest.first else {
            return .passThrough
        }
        if simctlHelp.contains(command) || command == "runtime" {
            return .passThrough
        }
        if command == "list" {
            // The form is "list [-j | --json] [-v] [devices|devicetypes|runtimes|pairs]".
            // Devices are on the disk: without it simctl prints an empty list and exits 0,
            // which is worse than an error.
            let subject = rest.dropFirst().first { !$0.hasPrefix("-") }
            return subject.map(simctlInternalLists.contains) == true ? .passThrough : .requiresStorage
        }
        return .requiresStorage
    }

    // MARK: xcrun

    /// Written with one dash. xcrun takes every long option with one dash or with two.
    private static let xcrunQueries: Set<String> = [
        "-f", "-find", "-h", "-help", "-version",
        "-show-sdk-path", "-show-sdk-version", "-show-sdk-build-version",
        "-show-sdk-platform-path", "-show-sdk-platform-version", "-show-toolchain-path"
    ]
    private static let xcrunOptionsWithValue: Set<String> = ["-sdk", "-toolchain"]

    private static func oneDash(_ option: String) -> String {
        option.hasPrefix("--") ? String(option.dropFirst()) : option
    }

    /// Where the name of the tool is in an xcrun command. Nil when xcrun only answers a
    /// question, or when no tool is named.
    static func xcrunToolIndex(_ arguments: [String]) -> Int? {
        var index = 0
        while index < arguments.count, arguments[index].hasPrefix("-") {
            let option = oneDash(arguments[index])
            if xcrunQueries.contains(option) {
                return nil
            }
            index += xcrunOptionsWithValue.contains(option) ? 2 : 1
        }
        return index < arguments.count ? index : nil
    }

    public static func xcrun(_ arguments: [String], config: StorageConfig) -> ShimNeed {
        guard let index = xcrunToolIndex(arguments) else {
            return .passThrough
        }
        let toolArguments = Array(arguments[(index + 1)...])
        switch arguments[index] {
        case "simctl":
            return simctl(toolArguments, config: config)
        case "xcodebuild":
            return xcodebuild(toolArguments, config: config)
        default:
            // Compilers and other tools use no managed folder. They run exactly as typed: no
            // check of the disk before every compiler call, and nothing extra on stderr.
            return .passThrough
        }
    }

    /// The tool that really runs, for messages: "xcrun simctl list" is simctl.
    public static func toolName(_ kind: WrapperKind, arguments: [String]) -> String {
        switch kind {
        case .simctl:
            return "simctl"
        case .xcodebuild:
            return "xcodebuild"
        case .xcrun:
            guard let index = xcrunToolIndex(arguments), ["simctl", "xcodebuild"].contains(arguments[index]) else {
                return "xcrun"
            }
            return arguments[index]
        }
    }

    // MARK: helpers

    static func value(of option: String, in arguments: [String]) -> String? {
        guard let index = arguments.lastIndex(of: option), index + 1 < arguments.count else {
            return nil
        }
        return arguments[index + 1]
    }

    /// Every value of an option that may be given more than once.
    static func values(of option: String, in arguments: [String]) -> [String] {
        arguments.indices.filter { arguments[$0] == option && $0 + 1 < arguments.count }.map { arguments[$0 + 1] }
    }

    private static func isElsewhere(_ path: String, config: StorageConfig) -> Bool {
        !isManagedOrOnDisk(path, config: config)
    }

    private static func isManagedOrOnDisk(_ path: String, config: StorageConfig) -> Bool {
        let absolute = path.hasPrefix("/") ? path : "\(FileManager.default.currentDirectoryPath)/\(path)"
        let places = ManagedMounts.user(config: config).map(\.mountPoint) + [config.root]
        return places.contains { PathMatching.same(absolute, $0) || PathMatching.isDescendant(absolute, of: $0) }
    }
}

/// The options that a shim script puts in front of the user's arguments.
public struct WrapperInvocation: Equatable, Sendable {
    public let root: String?
    public let home: String?
    public let toolArguments: [String]

    /// Takes only leading `--root X` and `--home Y`. The same words further on belong to the
    /// user's command and are never touched.
    public static func split(_ arguments: [String]) -> WrapperInvocation {
        var root: String?
        var home: String?
        var rest = arguments[...]
        while let option = rest.first, rest.count >= 2 {
            if option == "--root", root == nil {
                root = rest.dropFirst().first
            } else if option == "--home", home == nil {
                home = rest.dropFirst().first
            } else {
                break
            }
            rest = rest.dropFirst(2)
        }
        return WrapperInvocation(root: root, home: home, toolArguments: Array(rest))
    }
}
