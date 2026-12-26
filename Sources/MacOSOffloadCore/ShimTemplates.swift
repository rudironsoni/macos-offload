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

    /// A shell argument in a script written by this tool. The caller renders the script again
    /// with it and compares, so a wrong answer never makes a foreign script look like ours.
    static func argument(in body: String, after prefix: String, before suffix: String) -> String? {
        guard let start = body.range(of: prefix),
              let end = body.range(of: suffix, range: start.upperBound..<body.endIndex) else { return nil }
        let text = String(body[start.upperBound..<end.lowerBound])
        guard text.count > 1, text.hasPrefix("'"), text.hasSuffix("'") else { return text }
        return text.dropFirst().dropLast().replacingOccurrences(of: "'\\''", with: "'")
    }

    /// True for a shim this tool wrote for this home, whatever storage root it names.
    static func matchesInstalled(_ body: String, name: String, config: StorageConfig) -> Bool {
        guard let root = argument(in: body, after: " --root ", before: " --home \(config.home.shellQuoted) \"$@\"") else { return false }
        let config = config.replacingRoot(root)
        if let original = self.toolPath(inShim: body) {
            return renderAll(config: config, toolPath: original).contains { $0.name == name && $0.body == body }
        }
        // 0.3.3 lacked the marker. Accept only the exact old script, wherever that version was.
        guard let original = argument(in: body, after: "exec ", before: " wrap-") else { return false }
        let invocation = "\(original.shellQuoted) wrap-"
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
