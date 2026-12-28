import Foundation
import Testing
@testable import MacOSOffloadCore

@Suite(.serialized)
struct ProcessRunnerTests {
    @Test func returnsTimeoutWithoutWaitingForProcessExit() throws {
        let result = try SystemCommandRunner().run(
            "/bin/sleep",
            arguments: ["2"],
            timeoutSeconds: 0.05
        )

        #expect(result.exitCode == 124)
        #expect(result.stderr.contains("command timed out after 0.05 seconds"))
    }

    @Test func preservesSuccessfulTimedCommandOutput() throws {
        let result = try SystemCommandRunner().run(
            "/bin/echo",
            arguments: ["responsive"],
            timeoutSeconds: 1
        )

        #expect(result.exitCode == 0)
        #expect(result.stdout == "responsive\n")
        #expect(result.stderr.isEmpty)
    }

    @Test func drainsOutputLargerThanPipeBuffer() throws {
        let result = try SystemCommandRunner().run(
            "/bin/sh",
            arguments: ["-c", "/usr/bin/yes x | /usr/bin/head -c 200000"],
            timeoutSeconds: 5
        )

        #expect(result.exitCode == 0)
        #expect(result.stdout.utf8.count == 200_000)
    }

    @Test func timeoutTerminatesDescendantProcessGroup() throws {
        let startedAt = Date()
        let result = try SystemCommandRunner().run(
            "/bin/sh",
            arguments: ["-c", "trap '' TERM; (trap '' TERM; /bin/sleep 30) & wait"],
            timeoutSeconds: 0.05
        )

        #expect(result.exitCode == 124)
        #expect(result.stderr.contains("command timed out after 0.05 seconds"))
        #expect(Date().timeIntervalSince(startedAt) < 2)
    }

    @Test func doesNotWaitForAnEscapedDescendantHoldingOutputPipes() throws {
        let startedAt = Date()
        let result = try SystemCommandRunner().run(
            "/usr/bin/perl",
            arguments: [
                "-e",
                "if (fork() == 0) { setpgrp(0, 0); sleep 3; exit 0; } exit 0;"
            ],
            timeoutSeconds: 1
        )

        #expect(result.exitCode == 0)
        #expect(Date().timeIntervalSince(startedAt) < 2)
    }
}

/// The threads of a dispatch queue block signals. A child that inherits that ignores the SIGTERM
/// at its time limit, and each limit then costs a second more.
@Test func aChildStartedFromADispatchQueueCanBeStopped() throws {
    let results = LockedBox<[ProcessResult]>([])
    let group = DispatchGroup()
    DispatchQueue(label: "signals").async(group: group) {
        let result = try? SystemCommandRunner().run("/bin/sh", arguments: ["-c", "kill -TERM $$; echo survived"])
        if let result { results.update { $0.append(result) } }
    }
    group.wait()
    #expect(results.value == [ProcessResult(exitCode: 128 + SIGTERM, stdout: "", stderr: "")])
}

/// A signal that this process ignores still ends its children.
@Test func aChildDoesNotInheritAnIgnoredSignal() throws {
    let previous = signal(SIGUSR2, SIG_IGN)
    defer { signal(SIGUSR2, previous) }
    let result = try SystemCommandRunner().run("/bin/sh", arguments: ["-c", "kill -USR2 $$; echo survived"])
    #expect(result == ProcessResult(exitCode: 128 + SIGUSR2, stdout: "", stderr: ""))
}

@Test func phaseEightConcurrentProbesDrainBothStreams() async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for index in 0..<12 {
            group.addTask {
                let result = try SystemCommandRunner().run("/bin/sh",
                    arguments: ["-c", "echo \(index); echo diagnostic >&2"], environment: [:], timeoutSeconds: 5)
                #expect(result.exitCode == 0)
                #expect(result.stdout == "\(index)\n")
                #expect(result.stderr == "diagnostic\n")
            }
        }
        try await group.waitForAll()
    }
}

@Test func phaseEightProbeCannotInheritAnOpenStoreFile() throws {
    let dir = try engineTemporaryDirectory()
    let path = dir + "/writer"
    let fd = open(path, O_CREAT | O_WRONLY, 0o600)
    try #require(fd >= 0)
    defer { close(fd) }
    // A concurrent probe must never keep another task's open file busy during eject.
    let result = try SystemCommandRunner().run("/bin/sh",
        arguments: ["-c", "test ! -e /dev/fd/\(fd)"], environment: [:], timeoutSeconds: 5)
    #expect(result.exitCode == 0)
}
