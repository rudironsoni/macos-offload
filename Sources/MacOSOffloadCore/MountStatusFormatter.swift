import Foundation

public enum MountStatusFormatter {
    public static func messages(for report: MountStatusReport) -> [String] {
        var history: [String] = []
        if let sleep = report.lifecycle?.lastSleep {
            history.append("Last sleep \(sleep.startedAt.ISO8601Format()) - \(sleep.summary)")
            for (id, result) in sleep.components.sorted(by: { $0.key < $1.key }) {
                history.append("  \(id) - \(result)")
            }
            if let wake = sleep.wake { history.append("Last wake - \(wake)") }
        }
        if report.isOffline {
            return report.checks.filter { $0.status != .pass }.map(\.humanLine) + history
        }
        if let lifecycle = report.lifecycle, lifecycle.state != .ready {
            let interrupted = ": still running, or interrupted. If nothing runs, run macos-offload mounts repair"
            let detail = lifecycle.lastError.map { ": \($0)" } ?? (lifecycle.state == .reconciling ? interrupted : "")
            return ["FAIL mount lifecycle \(lifecycle.state.rawValue)\(detail)"] + localProblems(report) + history
        }
        let space = report.space?.lines ?? []
        let problemChecks = report.checks.filter { $0.status != .pass }
        if !problemChecks.isEmpty {
            return problemChecks.map(\.humanLine) + space + history
        }

        var messages: [String] = []
        var seen = Set<String>()
        for check in report.checks {
            guard let message = message(for: check), !seen.contains(message) else {
                continue
            }
            seen.insert(message)
            messages.append(message)
        }

        if messages.isEmpty, report.passed {
            messages = ["OK all configured mount checks passed"]
        }
        return messages + space + history + availableMessages(for: report)
    }

    /// The mounts explain themselves in the lifecycle line. These do not.
    private static func localProblems(_ report: MountStatusReport) -> [String] {
        let prefixes = ["Mount agent", "Mount user LaunchAgent", "Local files in", "Old agent", "macOS was updated"]
        return report.checks.filter { check in
            check.status != .pass && prefixes.contains { (prefix: String) in check.label.hasPrefix(prefix) }
        }.map(\.humanLine)
    }

    /// One line about what this version could also move, when the install is healthy.
    private static func availableMessages(for report: MountStatusReport) -> [String] {
        guard let components = report.components, components.contains(where: \.installed) else {
            return []
        }
        func line(_ tier: ComponentTier, _ label: String, _ extra: String) -> String? {
            let hasRuntime = components.contains { $0.installed && $0.id == "runtime-image" }
            let ids = components.filter { !$0.installed && !$0.pinned && $0.supported && $0.tier == tier && $0.id != "runtime-image" && !(hasRuntime && $0.id == "runtimes") }.map(\.id)
            return ids.isEmpty ? nil
                : "\(label): \(ids.joined(separator: ", ")). To add: macos-offload mounts install\(extra) --only \(ids.joined(separator: ","))"
        }
        return [
            line(.standard, "NOTE not installed", ""),
            line(.yolo, "NOTE not installed, risky when unplugged", " --profile yolo")
        ].compactMap { $0 }
    }

    private static func message(for check: DoctorCheck) -> String? {
        if check.label.hasPrefix("Mount "), check.label.contains(" is mounted at") {
            let id = mountID(in: check.label)
            return "OK \(displayName(for: id)) is mounted"
        }
        if check.label == "Mount user LaunchAgent exists" {
            return "OK user LaunchAgent is installed"
        }
        if check.label == "Mount system LaunchDaemon exists" {
            return "OK system LaunchDaemon is installed"
        }
        if check.label == "Mount system helper exists" {
            return "OK system mount helper is installed"
        }
        return nil
    }

    private static func mountID(in label: String) -> String {
        let prefix = "Mount "
        guard label.hasPrefix(prefix) else {
            return label
        }
        let withoutPrefix = String(label.dropFirst(prefix.count))
        return withoutPrefix.components(separatedBy: " ").first ?? withoutPrefix
    }

    private static func displayName(for id: String) -> String {
        switch id {
        case "devices":
            return "CoreSimulator Devices"
        case "derived-data":
            return "Xcode DerivedData"
        case "archives":
            return "Xcode Archives"
        case "caches":
            return "CoreSimulator Caches"
        case "images":
            return "CoreSimulator Images"
        case "volumes":
            return "CoreSimulator Volumes"
        case "xcode-apps":
            return "Xcode applications"
        default:
            return Components.component(id)?.title ?? id
        }
    }
}
