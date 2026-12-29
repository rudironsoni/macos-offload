import Darwin
import Foundation

/// How safe it is to keep a component on a disk that can be unplugged.
public enum ComponentTier: String, Codable, Sendable, CaseIterable {
    /// Unplugging the disk makes the tools that use it fail cleanly. Nothing else breaks.
    case standard = "default"
    /// Unplugging the disk can crash running tools or needs manual steps afterwards.
    /// Only installed when asked for with `--profile yolo`.
    case yolo
}

/// Whether the files of a component exist anywhere else.
public enum ComponentData: String, Codable, Sendable {
    /// The tools make it again on this Mac.
    case rebuildable
    case downloadable
    /// Cannot be made again.
    case yours

    public var note: String {
        switch self {
        case .rebuildable: "can be built again"
        case .downloadable: "can be downloaded again"
        case .yours: "yours, cannot be made again. Keep a backup on another disk"
        }
    }
}

/// One thing that can be moved to the external disk.
public struct Component: Sendable {
    public let id: String
    public let title: String
    public let tier: ComponentTier
    /// What the user sees while the disk is unplugged.
    public let whenUnplugged: String
    public let minimumMacOS: Int
    public let data: ComponentData
    /// What to know about the data beyond `data`.
    public let dataNote: String?
    /// Major versions on which a test used the real tool or a real disk image. Often empty.
    public let testedMacOS: [Int]
    private let makeMounts: @Sendable (StorageConfig) -> [ManagedMount]

    public init(
        id: String,
        title: String,
        tier: ComponentTier,
        whenUnplugged: String,
        minimumMacOS: Int = 13,
        data: ComponentData = .yours,
        dataNote: String? = nil,
        testedMacOS: [Int] = [],
        mounts: @escaping @Sendable (StorageConfig) -> [ManagedMount]
    ) {
        self.id = id
        self.title = title
        self.tier = tier
        self.whenUnplugged = whenUnplugged
        self.minimumMacOS = minimumMacOS
        self.data = data
        self.dataNote = dataNote
        self.testedMacOS = testedMacOS
        self.makeMounts = mounts
    }

    public func mounts(config: StorageConfig) -> [ManagedMount] {
        makeMounts(config)
    }
}

/// What the user asked for on the command line. Empty means "what is installed already", or
/// the default profile on a first install.
public struct ComponentRequest: Equatable, Sendable {
    public let profile: ComponentTier?
    public let only: [String]?
    public let except: [String]
    /// The part of `only` that the user did not name.
    var implied: [String] = []
    var named: Set<String> { Set(only ?? []).subtracting(implied) }

    public static let none = ComponentRequest()

    public init(profile: ComponentTier? = nil, only: [String]? = nil, except: [String] = []) {
        self.profile = profile
        self.only = only
        self.except = except
    }

    public var isEmpty: Bool {
        profile == nil && only == nil && except.isEmpty
    }

    /// Reads `--profile default|yolo`, `--only a,b` and `--except c,d`.
    public static func parse(profile: String?, only: String?, except: String?) throws -> ComponentRequest {
        var tier: ComponentTier?
        if let profile {
            guard let parsed = ComponentTier(rawValue: profile) else {
                throw CommandError("expected profile: default or yolo", exitCode: 64)
            }
            tier = parsed
        }
        let included = only.map(list)
        let excluded = except.map(list)
        guard included?.isEmpty != true, excluded?.isEmpty != true else {
            throw CommandError("--only and --except require at least one component", exitCode: 64)
        }
        return ComponentRequest(profile: tier, only: included, except: excluded ?? [])
    }

    private static func list(_ value: String) -> [String] {
        value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

public enum Components {
    static func requireSupported(
        _ ids: [String], catalogue: [Component] = all,
        major: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) throws {
        for component in catalogue where ids.contains(component.id) && component.minimumMacOS > major {
            throw CommandError("\(component.id) requires macOS \(component.minimumMacOS) or later", exitCode: 69)
        }
    }

    /// What 0.3.3 and earlier always installed. An install without a saved list has these.
    public static let classicIDs = ["devices", "derived-data", "archives"]

    public static let all: [Component] = [
        Component(id: "xcode-apps", title: "Xcode applications (experimental, not tested with a real Xcode)", tier: .yolo,
                  whenUnplugged: "running tools can crash or hang, use the internal Command Line Tools", data: .downloadable) { config in
            [ManagedMount(id: "xcode-apps", scope: .user, imagePath: config.mountXcodeAppsImage,
                mountPoint: config.appMount, volumeName: "OffloadXcodes", defaultSize: "300g",
                requiredOwner: "user", requiredMode: "0755")]
        },
        Component(id: "runtimes", title: "Writable simulator runtimes (experimental, not tested with a real Apple runtime)", tier: .yolo,
                  whenUnplugged: "simulators using external runtimes become unavailable until reconnected", data: .downloadable) { config in
            [ManagedMount(id: "runtimes", scope: .user, imagePath: config.coreSimulatorRoot + "/Runtimes.sparsebundle",
                mountPoint: config.userProfiles + "/Runtimes", volumeName: "OffloadRuntimes", defaultSize: "200g",
                requiredOwner: "user", requiredMode: "0755")]
        },
        Component(id: "runtime-image", title: "Read-only Apple runtime image (explicit --only, experimental, not tested with a real Apple runtime)", tier: .yolo,
                  whenUnplugged: "simctl cannot use the external runtime until the image is reattached", data: .downloadable) { config in
            [ManagedMount(id: "runtime-image", scope: .user, imagePath: config.runtimeInstallers + "/Runtime.dmg",
                mountPoint: config.runtimeImageMount, volumeName: "OffloadRuntimeImage", defaultSize: "0",
                requiredOwner: "user", requiredMode: "0755")]
        },
        Component(
            id: "devices",
            title: "Simulator devices",
            tier: .standard,
            whenUnplugged: "simctl and simulator builds are refused by the shims; a booted simulator stops working until the disk is back",
            data: .yours, testedMacOS: [15, 26, 27]
        ) { config in
            [ManagedMount(
                id: "devices", scope: .user, imagePath: config.deviceStoreImage, mountPoint: config.deviceMount,
                volumeName: "XcodeSimulatorDevices", defaultSize: "900g", requiredOwner: "user", requiredMode: "0755"
            )]
        },
        Component(
            id: "derived-data",
            title: "Xcode DerivedData",
            tier: .standard,
            whenUnplugged: "builds are refused by the shims, or fail in Xcode with a permission error; everything in it can be rebuilt",
            data: .rebuildable, testedMacOS: [15, 26, 27]
        ) { config in
            [ManagedMount(
                id: "derived-data", scope: .user, imagePath: config.mountDerivedDataImage, mountPoint: config.mountDerivedDataMount,
                volumeName: "XcodeDerivedData", defaultSize: "300g", requiredOwner: "user", requiredMode: "0755"
            )]
        },
        Component(
            id: "archives",
            title: "Xcode Archives",
            tier: .standard,
            whenUnplugged: "archiving fails with a permission error, and the Organizer shows no archives",
            data: .yours, testedMacOS: [15, 26, 27]
        ) { config in
            [ManagedMount(
                id: "archives", scope: .user, imagePath: config.mountArchivesImage, mountPoint: config.mountArchivesMount,
                volumeName: "XcodeArchives", defaultSize: "200g", requiredOwner: "user", requiredMode: "0755"
            )]
        },
        Component(
            id: "device-support",
            title: "iOS device support files",
            tier: .standard,
            whenUnplugged: "Xcode cannot prepare a connected iPhone or iPad for development until the disk is back",
            data: .rebuildable, testedMacOS: [15, 26, 27]
        ) { config in
            [ManagedMount(
                id: "device-support", scope: .user,
                imagePath: "\(config.xcodeRoot)/XcodeDefaults/iOSDeviceSupport.sparsebundle",
                mountPoint: "\(config.home)/Library/Developer/Xcode/iOS DeviceSupport",
                volumeName: "XcodeDeviceSupport", defaultSize: "200g", requiredOwner: "user", requiredMode: "0755"
            )]
        },
    ] + otherDeviceSupport + [
        Component(
            id: "previews",
            title: "SwiftUI preview data",
            tier: .standard,
            whenUnplugged: "SwiftUI previews fail to start until the disk is back",
            data: .rebuildable, testedMacOS: [15, 26, 27]
        ) { config in
            [ManagedMount(
                id: "previews", scope: .user,
                imagePath: "\(config.xcodeRoot)/XcodeDefaults/Previews.sparsebundle",
                mountPoint: "\(config.home)/Library/Developer/Xcode/UserData/Previews",
                volumeName: "XcodePreviews", defaultSize: "100g", requiredOwner: "user", requiredMode: "0755"
            )]
        },
        Component(
            id: "test-devices",
            title: "Simulator devices made by test runs",
            tier: .standard,
            whenUnplugged: "tests that clone simulators fail until the disk is back",
            data: .rebuildable, testedMacOS: [15, 26, 27]
        ) { config in
            [ManagedMount(
                id: "test-devices", scope: .user,
                imagePath: "\(config.xcodeRoot)/CoreSimulator/XCTestDevices.sparsebundle",
                mountPoint: "\(config.home)/Library/Developer/XCTestDevices",
                volumeName: "XcodeTestDevices", defaultSize: "200g", requiredOwner: "user", requiredMode: "0755"
            )]
        },
        toolFolder("rustup", "Rust toolchains", ".rustup", image: "Rustup", size: "100g",
                   data: .downloadable, "rustc and cargo from rustup stop until the SSD returns"),
        // An IDE that starts from the Dock has no launcher, so its folder has to be there itself.
        // The same is true for scripts, notebooks and activated shells of the tools below.
        toolFolder("jetbrains", "JetBrains IDE caches, indexes and Local History", "Library/Caches/JetBrains", image: "JetBrains", size: "200g",
                   data: .yours, "a running JetBrains IDE can crash, and none starts until the SSD returns"),
        toolFolder("uv-python", "Pythons that uv installed", ".local/share/uv/python", image: "UVPython", size: "100g",
                   data: .downloadable, "projects that use these Pythons stop, and uv installs none until the SSD returns"),
        toolFolder("mise", "Tools that mise installed", ".local/share/mise", image: "Mise", size: "200g",
                   data: .downloadable, "tools from mise are missing, so a shell can find another version or none"),
        toolFolder("nvm", "nvm and its Node versions", ".nvm", image: "NVM", size: "100g",
                   data: .downloadable, note: "can be downloaded again. Keep a list of your global npm packages (npm list -g), nvm keeps none",
                   "nvm and its Node versions are missing until the SSD returns"),
        toolFolder("android-sdk", "Android SDK", "Library/Android/sdk", image: "AndroidSDK", size: "300g",
                   data: .downloadable, "Android Studio and Android builds stop until the SSD returns"),
        toolFolder("android-avd", "Android virtual devices", ".android/avd", image: "AndroidAVD", size: "300g",
                   data: .yours, "the list of emulators is empty and a running emulator can crash until the SSD returns"),
        toolFolder("playwright", "Playwright browsers", "Library/Caches/ms-playwright", image: "Playwright", size: "100g",
                   data: .downloadable, "browser tests stop until the SSD returns"),
        toolFolder("huggingface", "Hugging Face models and datasets", ".cache/huggingface/hub", image: "HuggingFace", size: "900g",
                   data: .downloadable, "models neither load nor download until the SSD returns, your sign-in stays on this Mac"),
        toolFolder("ollama", "Ollama models", ".ollama/models", image: "Ollama", size: "900g",
                   data: .yours, note: "yours. Models that you made with ollama create cannot be downloaded again. Keep a backup on another disk",
                   "Ollama has no models and downloads none until the SSD returns, your keys stay on this Mac"),
        toolFolder("pnpm", "pnpm store", "Library/pnpm/store", image: "PNPM", size: "200g",
                   data: .downloadable, "pnpm stops until the SSD returns. Projects on this Mac get full copies, not links, so it can use more space here"),
        toolFolder("colima", "Colima virtual machines", ".colima", image: "Colima", size: "300g",
                   data: .yours, "Colima and its containers stop until the SSD returns, so stop it before you unplug"),
        Component(id: "runtime-installers", title: "Runtime installer downloads", tier: .standard,
                   whenUnplugged: "downloads wait for the SSD, installed runtimes stay available", data: .downloadable) { _ in [] }
    ] + ToolStorage.all.map(\.component)

    /// The optional components that setup can offer: tools whose folder it can move by itself.
    /// Not pnpm, which can use more space on this Mac than before.
    public static let optionalForSetup = ["rustup", "jetbrains", "npm", "uv-python", "mise", "nvm", "android-sdk", "android-avd",
                                          "playwright", "huggingface", "ollama", "colima"]

    /// Few people have these devices, and each image makes an eject slower. So no profile adds one
    /// whose folder is missing or empty.
    private static let otherDeviceSupport: [Component] = [
        otherDeviceSupport("watchos", "watchOS", "Watch", "an Apple Watch"),
        otherDeviceSupport("tvos", "tvOS", "TV", "an Apple TV"),
        otherDeviceSupport("visionos", "visionOS", "Vision", "an Apple Vision Pro"),
        otherDeviceSupport("macos", "macOS", "Mac", "another Mac")
    ]

    /// The files that Xcode copies from devices, of every kind.
    static let deviceSupport = ["device-support"] + otherDeviceSupport.map(\.id)

    /// Why setup and the profiles leave out one of these parts.
    enum LeftOut: Equatable {
        /// By name it can be installed.
        case empty
        /// With the reason. An install by name stops at it too.
        case unusable(String)
    }

    /// Looks only at this Mac. `MountActions.leftOut` also knows the SSD.
    static func leftOut(_ id: String, config: StorageConfig) -> LeftOut? {
        guard let path = otherDeviceSupport.first(where: { $0.id == id })?.mounts(config: config).first?.mountPoint else { return nil }
        if let link = link(at: path, below: config.home) { return .unusable("\(link.path) is your own link to \(link.target)") }
        do {
            guard let node = try StorageTransfer.info(path) else { return .empty }
            guard node.st_mode & S_IFMT == S_IFDIR else { return .unusable("\(path) is not a folder") }
            return try StorageTransfer.entries(path).isEmpty ? .empty : nil
        } catch { return .unusable("\(path) cannot be read") }
    }

    /// `root` is the SSD when it is there. Without it nobody knows what the SSD has.
    static func note(_ id: String, _ reason: LeftOut, root: String?) -> String {
        switch reason {
        case .empty:
            let found = root.map { " and \($0) has no files of it." }
                ?? ". The SSD was not checked for files of it. To check it, connect it and run macos-offload components --root PATH."
            return "Not offered while its folder on this Mac is missing or empty" + found + " To use the SSD for it anyway: " + installCommand([id])
        case .unusable(let why): return "Not offered, because \(why). To use the SSD for it, solve this first."
        }
    }

    /// Like `device-support`. Xcode keeps a folder for each platform that it can debug on a device.
    private static func otherDeviceSupport(_ id: String, _ platform: String, _ name: String, _ device: String) -> Component {
        Component(id: "device-support-" + id, title: platform + " device support files", tier: .standard,
                  whenUnplugged: "Xcode cannot prepare \(device) for development until the disk is back", data: .rebuildable) { config in
            [ManagedMount(id: "device-support-" + id, scope: .user,
                imagePath: "\(config.xcodeRoot)/XcodeDefaults/\(platform)DeviceSupport.sparsebundle",
                mountPoint: "\(config.home)/Library/Developer/Xcode/\(platform) DeviceSupport",
                volumeName: "Xcode\(name)DeviceSupport", defaultSize: "200g", requiredOwner: "user", requiredMode: "0755")]
        }
    }

    /// Stores that link or clone their files into projects, which only works on one disk.
    private static let sharedStores = ["uv", "bun", "pnpm"]

    /// What to know before the component goes to the SSD.
    public static func note(_ id: String) -> String? {
        if component(id)?.data == .yours { return unplugRisk }
        guard sharedStores.contains(id) else { return nil }
        return "Projects on this Mac get full copies of its files, because files cannot be shared between two disks. "
            + "That can use more space here. To leave it out, add --except \(id)."
    }

    /// For the stores that are in use. The others have no project to copy to.
    static func copiesNotice(_ ids: [String], home: String) -> String? {
        let folders = ["uv": home + "/.cache/uv", "bun": home + "/.bun/install/cache"]
        let used = ids.filter { id in
            sharedStores.contains(id) && folders[id].map { FileManager.default.fileExists(atPath: $0) } != false
        }
        guard !used.isEmpty else { return nil }
        return "Projects on this Mac get full copies of files from \(used.joined(separator: " and ")), because files cannot be shared between two disks. "
            + "That can use more space here. To leave them out, add --except \(used.joined(separator: ","))"
    }

    /// A folder of another tool, mounted at the place where that tool looks for it.
    private static func toolFolder(_ id: String, _ title: String, _ folder: String, image: String, size: String,
                                   data: ComponentData, note: String? = nil, _ whenUnplugged: String) -> Component {
        Component(id: id, title: title, tier: .yolo, whenUnplugged: whenUnplugged, data: data, dataNote: note, testedMacOS: [27]) { config in
            [ManagedMount(id: id, scope: .user, imagePath: config.root + "/Tools/" + image + ".sparsebundle",
                mountPoint: config.home + "/" + folder, volumeName: "Offload" + image, defaultSize: size,
                requiredOwner: "user", requiredMode: "0755")]
        }
    }

    /// Where a tool looks for its folder before it uses the one of its component. The first
    /// entry that applies decides. From the source or the manual of each tool.
    struct FolderSetting {
        enum Condition {
            case none
            /// The tool ignores the setting while its folder is missing.
            case folderExists
            /// The tool ignores the setting as soon as the folder of the component exists.
            case usualFolderIsMissing
        }
        /// A variable, or a folder below the home that needs no variable.
        let name: String
        let ending: String
        let condition: Condition

        init(_ name: String, _ ending: String = "", _ condition: Condition = .none) {
            (self.name, self.ending, self.condition) = (name, ending, condition)
        }
        var isFolder: Bool { name.hasPrefix("~/") }
    }

    static let folderSettings: [String: [FolderSetting]] = [
        "rustup": [.init("RUSTUP_HOME")],
        "uv-python": [.init("UV_PYTHON_INSTALL_DIR"), .init("~/Library/Application Support/uv", "/python"), .init("XDG_DATA_HOME", "/uv/python")],
        "mise": [.init("MISE_DATA_DIR"), .init("XDG_DATA_HOME", "/mise")],
        "nvm": [.init("NVM_DIR")],
        "android-sdk": [.init("ANDROID_HOME"), .init("ANDROID_SDK_ROOT")],
        "android-avd": [.init("ANDROID_AVD_HOME"), .init("ANDROID_EMULATOR_HOME", "/avd"), .init("ANDROID_USER_HOME", "/avd")],
        "playwright": [.init("PLAYWRIGHT_BROWSERS_PATH")],
        "huggingface": [.init("HF_HUB_CACHE"), .init("HUGGINGFACE_HUB_CACHE"), .init("HF_HOME", "/hub"), .init("XDG_CACHE_HOME", "/huggingface/hub")],
        "ollama": [.init("OLLAMA_MODELS")],
        // npm_config_store_dir up to pnpm 10, pnpm_config_store_dir since pnpm 11.
        "pnpm": [.init("npm_config_store_dir"), .init("pnpm_config_store_dir"), .init("PNPM_HOME", "/store"), .init("XDG_DATA_HOME", "/pnpm/store")],
        "colima": [.init("COLIMA_HOME", "", .folderExists), .init("XDG_CONFIG_HOME", "/colima", .usualFolderIsMissing),
                   .init("~/.config/colima", "", .usualFolderIsMissing)]
    ]

    /// The setting that makes the tool use another folder than `path`, in words. Nil when it uses `path`.
    static func otherFolder(_ id: String, than path: String, home: String, environment: [String: String]) -> (reason: String, advice: String)? {
        let files = FileManager.default
        for setting in folderSettings[id] ?? [] {
            let value: String = setting.isFolder ? home + setting.name.dropFirst() : environment[setting.name] ?? ""
            if value.isEmpty { continue }
            if setting.condition == .usualFolderIsMissing, files.fileExists(atPath: path) { continue }
            if setting.isFolder || setting.condition == .folderExists, !files.fileExists(atPath: value) { continue }
            if isSame(value + setting.ending, path) { return nil }
            return setting.isFolder ? ("\(value) exists", "move that folder to \(path) first")
                : ("\(setting.name) is set to \(value)", "remove that setting")
        }
        return nil
    }

    private static func isSame(_ path: String, _ other: String) -> Bool {
        if PathMatching.same(path, other) { return true }
        var first = stat(), second = stat()
        return stat(path, &first) == 0 && stat(other, &second) == 0 && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// A folder of a tool that reads another one is left out when it only came with
    /// `--profile yolo`. By name it is installed, unless making it would hide the other one.
    static func leaveOutUnused(_ plan: (target: [String], notes: [String]), named: Set<String>, installed: [String],
                               config: StorageConfig, environment: [String: String]) throws -> (target: [String], notes: [String]) {
        // The variables of this user say nothing about another home.
        let settings = environment["HOME"].map { isSame($0, config.home) } == true ? environment : [:]
        var (target, notes) = plan
        for id in plan.target where !installed.contains(id) {
            guard let path = mounts(ids: [id], config: config).first?.mountPoint,
                  let other = otherFolder(id, than: path, home: config.home, environment: settings) else { continue }
            let what = "\(other.reason), so \(id) does not use \(path)"
            guard named.contains(id) else {
                target.removeAll { $0 == id }
                notes.append("Skip \(id): \(what). It stays as it is.")
                continue
            }
            let hides = folderSettings[id]?.contains { $0.condition == .usualFolderIsMissing } == true
            guard !hides || FileManager.default.fileExists(atPath: path) else {
                throw CommandError("cannot move \(id): \(what). A new folder there can hide your virtual machines. "
                    + "Leave \(id) out, or move the folder that it uses to \(path) first", exitCode: 78)
            }
            notes.append("Warning: \(what). Only \(path) goes to the SSD. To use it, \(other.advice).")
        }
        guard !target.isEmpty else { throw CommandError("no component is left to install", exitCode: 64) }
        return (target, notes)
    }

    /// Mounts are found by the text of their path, so that a dead one never makes this hang. Below
    /// a link the real path is another one, and unplug, eject and restore would miss the mount.
    static func refuseLink(at path: String, below home: String, thenRun next: String = "macos-offload mounts repair --load") throws {
        guard let link = link(at: path, below: home) else { return try StorageTransfer.checkPath(path, below: home) }
        let folder = (link.path as NSString).deletingLastPathComponent
        let target = link.target.hasPrefix("/") ? link.target : PathMatching.normalized(folder + "/" + link.target)
        let new = (link.path + ".new").shellQuoted
        // The link goes only when the files are in place, so that a step that fails loses nothing.
        let swap = " && rm \(link.path.shellQuoted) && mv \(new) \(link.path.shellQuoted)"
        var info = stat(), own = stat()
        var command = "mv \(target.shellQuoted) \(new)" + swap
        var note = ""
        if stat(target, &info) != 0 {
            command = "rm \(link.path.shellQuoted)"
            note = "\(target) is not there now. Connect its disk and try again, or its files stay there. "
        } else if stat(folder, &own) == 0, own.st_dev != info.st_dev {
            command = "ditto \(target.shellQuoted) \(new)" + swap
            note = "It is on another disk, and step 2 copies it to this Mac. Check the free space first. The files on the other disk stay there too. "
        }
        throw CommandError("\(link.path) is a link to \(target). macos-offload mounts nothing through a symlink, because it could not find the mount again. "
            + note + "Put the real folder there: 1. Restart the Mac, so that nothing is mounted in it. 2. In Terminal, run: \(command) "
            + "3. Run \(next)", exitCode: 78)
    }

    /// A folder that the user linked elsewhere stays theirs. Refuse it by name, and leave it out
    /// when it only came with `--profile yolo`.
    static func leaveOutLinks(_ plan: (target: [String], notes: [String]), named: Set<String>, installed: [String],
                              config: StorageConfig) throws -> (target: [String], notes: [String]) {
        var (target, notes) = plan
        for id in plan.target where component(id)?.tier == .yolo && !installed.contains(id) {
            guard let mount = mounts(ids: [id], config: config).first, let link = link(at: mount.mountPoint, below: config.home) else { continue }
            let what = "\(link.path) is your own link to \(link.target)"
            guard !named.contains(id) else {
                throw CommandError("cannot move \(id): \(what). Leave \(id) out, or replace the link with a folder first", exitCode: 78)
            }
            target.removeAll { $0 == id }
            notes.append("Skip \(id): \(what). It stays as it is.")
        }
        guard !target.isEmpty else { throw CommandError("no component is left to install", exitCode: 64) }
        return (target, notes)
    }

    static func link(at path: String, below home: String) -> (path: String, target: String)? {
        var current = path
        while PathMatching.isDescendant(current, of: home) {
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current) { return (current, target) }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    static func validateVariants(_ ids: [String]) throws {
        if ids.contains("runtime-image") && ids.contains("runtimes") {
            throw CommandError("choose either runtimes or runtime-image, remove the other variant first", exitCode: 64)
        }
    }

    public static func component(_ id: String, in catalogue: [Component] = all) -> Component? {
        catalogue.first { $0.id == id }
    }

    /// The components a request names, in the order of the catalogue.
    ///
    /// - `--profile default` is every component that is safe to unplug; `yolo` is every one.
    /// - `--only` names components exactly. A risky one still needs `--profile yolo` next to
    ///   it, so that it is never installed by a typing mistake.
    /// - `--except` takes components away from either.
    public static func select(_ request: ComponentRequest, catalogue: [Component] = all) throws -> [String] {
        let known = Set(catalogue.map(\.id))
        let unknown = ((request.only ?? []) + request.except).filter { !known.contains($0) }
        guard unknown.isEmpty else {
            throw CommandError(
                "unknown component: \(unknown.joined(separator: ", "))\nComponents: \(catalogue.map(\.id).joined(separator: ", "))",
                exitCode: 64
            )
        }

        let profile = request.profile ?? .standard
        var chosen: Set<String>
        if let only = request.only {
            let risky = only.filter { id in component(id, in: catalogue)?.tier == .yolo }
            guard risky.isEmpty || profile == .yolo else {
                throw CommandError(
                    "\(risky.joined(separator: ", ")) can break running tools when the disk is unplugged. "
                        + "To install it anyway add --profile yolo.",
                    exitCode: 64
                )
            }
            chosen = Set(only)
        } else {
            chosen = Set(catalogue.filter { $0.id != "runtime-image" && (profile == .yolo || $0.tier == .standard) }.map(\.id))
        }
        chosen.subtract(request.except)

        guard !chosen.isEmpty else {
            throw CommandError("no component is left to install", exitCode: 64)
        }
        try validateVariants(Array(chosen))
        return catalogue.map(\.id).filter(chosen.contains)
    }

    /// The saved list of an install. A file from 0.3.3 has no list: it means the classic three.
    /// An id this version does not know is an error, never silently dropped: its mount would be
    /// left without anyone looking after it.
    public static func installedIDs(saved: MountConfiguration?, catalogue: [Component] = all) throws -> [String] {
        guard let saved else { return classicIDs }
        guard MountConfiguration.supportedSchemaVersions.contains(saved.schemaVersion) else {
            throw CommandError("unsupported mount configuration schema version: \(saved.schemaVersion)", exitCode: 78)
        }
        if saved.schemaVersion == 1, saved.components == nil { return classicIDs }
        guard saved.schemaVersion == 2, let ids = saved.components, !ids.isEmpty, Set(ids).count == ids.count else {
            throw CommandError("invalid component list in mounts.json for schema version \(saved.schemaVersion)", exitCode: 78)
        }
        let unknown = ids.filter { component($0, in: catalogue) == nil }
        guard unknown.isEmpty else {
            throw CommandError(
                "the saved configuration names components this version does not know: \(unknown.joined(separator: ", ")). "
                    + "It was written by a newer macos-offload; use that version.",
                exitCode: 78
            )
        }
        try validateVariants(ids)
        return ids
    }

    public static func mounts(ids: [String], config: StorageConfig, catalogue: [Component] = all) -> [ManagedMount] {
        let mounts = catalogue.filter { ids.contains($0.id) }.flatMap { $0.mounts(config: config) }
        guard let roots = config.earlierRoots else { return mounts }
        return mounts.map { mount in
            guard mount.imagePath.hasPrefix(config.root + "/") else { return mount }
            var mount = mount
            let place = mount.imagePath.dropFirst(config.root.count)
            mount.earlierImagePaths = roots.map { $0 + place }
            return mount
        }
    }
}

public struct ComponentStatus: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let tier: ComponentTier
    public let installed: Bool
    public let whenUnplugged: String
    public let mountPoints: [String]
    public var minimumMacOS: Int = 13
    public var supported: Bool = true
    public var data: ComponentData = .yours
    public var testedMacOS: [Int] = []
    public var dataNote: String { Components.component(id)?.dataNote ?? data.note }
    /// The user keeps it on this Mac.
    public var pinned: Bool = false
    public var note: String?
    /// Setup and the profiles leave it out, so nothing advises it.
    public var isLeftOut: Bool = false
}
