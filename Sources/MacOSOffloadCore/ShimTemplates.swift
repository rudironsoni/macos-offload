import Foundation

public struct ShimTemplate: Equatable, Sendable {
    public let name: String
    public let body: String
}

public enum ShimTemplates {
    public static func renderAll(config: StorageConfig, toolPath: String) -> [ShimTemplate] {
        [
            ShimTemplate(name: "xcrun", body: xcrun(toolPath: toolPath, config: config)),
            ShimTemplate(name: "simctl", body: simctl(toolPath: toolPath, config: config)),
            ShimTemplate(name: "xcodebuild", body: xcodebuild(toolPath: toolPath, config: config))
        ]
    }

    /// A comment line in every shim that names the tool it calls, so that `doctor` can tell
    /// a working shim from one that silently falls back to the real command.
    static let toolMarker = "# macos-offload-tool: "

    /// The tool a shim calls. Nil for a file that is not one of these shims, and for a shim
    /// written by 0.3.3 or earlier.
    public static func toolPath(inShim body: String) -> String? {
        body.split(separator: "\n", omittingEmptySubsequences: false)
            .first { $0.hasPrefix(toolMarker) }
            .map { String($0.dropFirst(toolMarker.count)) }
    }

    static func matchesInstalled(_ body: String, name: String, toolPath: String, config: StorageConfig) -> Bool {
        if let original = self.toolPath(inShim: body) {
            return renderAll(config: config, toolPath: original).contains { $0.name == name && $0.body == body }
        }
        // 0.3.3 lacked the marker. Accept only the exact old script for this installation.
        let invocation = "\(toolPath.shellQuoted) wrap-"
        let options = " --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) \"$@\""
        var legacy = "#!/bin/zsh\nset -euo pipefail\n\n"
        if name == "xcrun" {
            legacy += "if [ \"${1:-}\" = \"simctl\" ]; then\n  shift\n  exec \(invocation)simctl\(options)\nfi\n\n"
        }
        return body == legacy + "exec \(invocation)\(name)\(options)"
    }

    public static func xcrun(toolPath: String, config: StorageConfig) -> String {
        """
        #!/bin/zsh
        \(toolMarker)\(toolPath)
        set -euo pipefail

        # The tool is gone (uninstalled or moved): never break the real command over it.
        if [ ! -x \(toolPath.shellQuoted) ]; then
          exec /usr/bin/xcrun "$@"
        fi

        if [ "${1:-}" = "simctl" ]; then
          shift
          exec \(toolPath.shellQuoted) wrap-simctl --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) "$@"
        fi

        exec \(toolPath.shellQuoted) wrap-xcrun --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) "$@"
        """
    }

    public static func simctl(toolPath: String, config: StorageConfig) -> String {
        """
        #!/bin/zsh
        \(toolMarker)\(toolPath)
        set -euo pipefail

        # The tool is gone (uninstalled or moved): never break the real command over it.
        if [ ! -x \(toolPath.shellQuoted) ]; then
          exec /usr/bin/xcrun simctl "$@"
        fi

        exec \(toolPath.shellQuoted) wrap-simctl --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) "$@"
        """
    }

    public static func xcodebuild(toolPath: String, config: StorageConfig) -> String {
        """
        #!/bin/zsh
        \(toolMarker)\(toolPath)
        set -euo pipefail

        # The tool is gone (uninstalled or moved): never break the real command over it.
        if [ ! -x \(toolPath.shellQuoted) ]; then
          exec /usr/bin/xcodebuild "$@"
        fi

        exec \(toolPath.shellQuoted) wrap-xcodebuild --root \(config.root.shellQuoted) --home \(config.home.shellQuoted) "$@"
        """
    }
}
