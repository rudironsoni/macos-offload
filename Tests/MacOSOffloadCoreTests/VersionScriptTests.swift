import Foundation
import Testing

@Test func versionScriptUsesCleanSemVerReleaseTag() throws {
    let output = try temporaryOutputPath()
    defer { try? FileManager.default.removeItem(atPath: output) }

    let version = try runVersionScript(output: output, environment: ["MACOS_OFFLOAD_RELEASE_TAG": "v1.2.3-beta.1+build.7"])

    #expect(version == "1.2.3-beta.1+build.7")
    #expect(try String(contentsOfFile: output, encoding: .utf8).contains("public static let version = \"1.2.3-beta.1+build.7\""))
}

@Test func versionScriptStillSupportsGitHubTagRefs() throws {
    let output = try temporaryOutputPath()
    defer { try? FileManager.default.removeItem(atPath: output) }

    let version = try runVersionScript(output: output, environment: ["GITHUB_REF_NAME": "v2.0.1"])

    #expect(version == "2.0.1")
}

@Test func versionScriptDoesNotMarkSourceTarballBuildsDirty() throws {
    let sourceDirectory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: sourceDirectory) }

    try FileManager.default.copyItem(
        atPath: "\(FileManager.default.currentDirectoryPath)/Makefile",
        toPath: sourceDirectory.appendingPathComponent("Makefile").path
    )

    let output = try temporaryOutputPath()
    defer { try? FileManager.default.removeItem(atPath: output) }

    let version = try runVersionScript(
        output: output,
        environment: ["MACOS_OFFLOAD_RELEASE_TAG": "v3.2.1"],
        currentDirectory: sourceDirectory.path
    )
    let generated = try String(contentsOfFile: output, encoding: .utf8)

    #expect(version == "3.2.1")
    #expect(generated.contains("public static let dirty = false"))
}

@Test func versionScriptUsesDevelopmentBuildMetadataForInvalidTagLikeValues() throws {
    let output = try temporaryOutputPath()
    defer { try? FileManager.default.removeItem(atPath: output) }

    let version = try runVersionScript(output: output, environment: ["GITHUB_REF_NAME": "v1.2.3.not-semver"])

    #expect(version.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+-dev\.[0-9]+\+[0-9a-f]+/#) != nil)
}

@Test func versionScriptCurrentCheckoutVersionIsSemVerCompatible() throws {
    let output = try temporaryOutputPath()
    defer { try? FileManager.default.removeItem(atPath: output) }

    let version = try runVersionScript(output: output, environment: [:])

    #expect(version.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?/#) != nil)
}

private func runVersionScript(
    output: String,
    environment: [String: String],
    currentDirectory: String = FileManager.default.currentDirectoryPath
) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/make")
    process.arguments = ["--no-print-directory", "generate-version-source", "OUTPUT=\(output)"]
    process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }

    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr

    try process.run()
    process.waitUntilExit()

    let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
    let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
    let outputText = String(data: outputData, encoding: .utf8) ?? ""
    let errorText = String(data: errorData, encoding: .utf8) ?? ""

    #expect(process.terminationStatus == 0, Comment(rawValue: errorText))
    return outputText.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func temporaryOutputPath() throws -> String {
    try temporaryDirectory()
        .appendingPathComponent("GeneratedBuildMetadata.swift")
        .path
}

private func temporaryDirectory() throws -> URL {
    let directory = URL(fileURLWithPath: testFolder)
        .appendingPathComponent("macos-offload-version-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func releaseRepository(_ changelog: String) throws -> String {
    let folder = try temporaryDirectory().path
    try changelog.write(toFile: folder + "/CHANGELOG.md", atomically: true, encoding: .utf8)
    _ = try shell("""
    git init -q . && git add . && git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm first
    git -c tag.gpgsign=false tag v0.3.3
    """, in: folder)
    return folder
}

private func shell(_ script: String, in folder: String) throws -> (status: Int32, output: String) {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", script]
    process.currentDirectoryURL = URL(fileURLWithPath: folder)
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

private let writtenRelease = "bash '\(FileManager.default.currentDirectoryPath)/scripts/written-release.sh' owner/repo notes.md"

@Test func releaseUsesTheVersionWrittenInTheChangelog() throws {
    let folder = try releaseRepository("## 1.0.0 (unreleased)\n\n- New\n\n## 0.3.3\n\n- Old\n")
    let result = try shell(writtenRelease, in: folder)
    #expect(result.status == 0)
    #expect(result.output == "v1.0.0")
    #expect(try String(contentsOfFile: folder + "/notes.md", encoding: .utf8).contains("- New"))
    #expect(try !String(contentsOfFile: folder + "/notes.md", encoding: .utf8).contains("- Old"))
    let changelog = try String(contentsOfFile: folder + "/CHANGELOG.md", encoding: .utf8)
    #expect(changelog.hasPrefix("## [1.0.0](https://github.com/owner/repo/compare/v0.3.3...v1.0.0) ("))
    #expect(changelog.hasSuffix(")\n\n- New\n\n## 0.3.3\n\n- Old\n") && !changelog.contains("unreleased"))
}

@Test func releaseWithoutAWrittenVersionChangesNothing() throws {
    let text = "## 0.3.3\n\n- Old\n"
    let folder = try releaseRepository(text)
    let result = try shell(writtenRelease, in: folder)
    #expect(result.status == 0 && result.output.isEmpty)
    #expect(try String(contentsOfFile: folder + "/CHANGELOG.md", encoding: .utf8) == text)
}

@Test(arguments: ["0.3.3", "0.2.0"])
func releaseRejectsAVersionThatIsNotNewer(_ version: String) throws {
    let text = "## \(version) (unreleased)\n\n- New\n"
    let folder = try releaseRepository(text)
    let result = try shell(writtenRelease, in: folder)
    #expect(result.status == 1 && result.output.isEmpty)
    #expect(try String(contentsOfFile: folder + "/CHANGELOG.md", encoding: .utf8) == text)
}

@Test func aRepeatedReleaseTakesItsNotesFromTheChangelog() throws {
    let folder = try releaseRepository("## [1.0.0](https://x) (2027-01-01)\n\n- New\n\n## [0.3.3](https://x) (2026-07-26)\n\n### Fixes\n\n- Old\n")
    func notes(_ tag: String) throws -> String {
        try shell("'\(FileManager.default.currentDirectoryPath)/scripts/release-notes.sh' \(tag)", in: folder).output
    }
    #expect(try notes("v1.0.0") == "- New")
    #expect(try notes("v0.3.3") == "### Fixes\n\n- Old")
    #expect(try notes("v0.3").isEmpty)
}

/// A tag that is pushed before a failed build cannot be prepared again.
@Test func aReleaseIsPushedOnlyAfterItsPackageIsBuiltAndChecked() throws {
    let text = try String(contentsOfFile: FileManager.default.currentDirectoryPath + "/.github/workflows/prepare-release.yml", encoding: .utf8)
    let order = try ["written-release.sh", "build-release", "shasum -a 256 -c", "git push --atomic", "action-gh-release"].map {
        try #require(text.range(of: $0)).lowerBound
    }
    #expect(order == order.sorted())
}
