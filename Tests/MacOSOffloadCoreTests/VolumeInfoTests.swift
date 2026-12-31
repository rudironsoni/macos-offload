import Foundation
import Testing
@testable import MacOSOffloadCore

/// The answer of `diskutil info -plist` for the fake runners, with only the values that a test needs.
func diskInfo(_ values: [String: Any]) -> ProcessResult {
    let data = try? PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    return ProcessResult(exitCode: 0, stdout: String(decoding: data ?? Data(), as: UTF8.self), stderr: "")
}

@Test func volumeInfoReadsThePropertyList() throws {
    let runner = EngineRunner { _, arguments in
        guard arguments == ["info", "-plist", "UUID-1"] else { return nil }
        return diskInfo(["VolumeUUID": "UUID-1", "MountPoint": "/Volumes/A  B: C", "VolumeName": "A  B: C", "FilesystemType": "apfs",
                         "Locked": false, "BusProtocol": "USB", "Internal": false, "Size": 5])
    }
    let volume = try #require(try VolumeInfo.read("UUID-1", runner: runner))
    #expect(volume.MountPoint == "/Volumes/A  B: C" && volume.VolumeName == "A  B: C" && volume.isAPFS)
    #expect(volume.Locked == false && volume.Internal == false && volume.BusProtocol == "USB")
}

@Test func volumeInfoIsNothingWhenDiskutilFailsOrAnswersInText() {
    let unknown = ProcessResult(exitCode: 1, stdout: diskInfo(["Error": true, "ExitCode": 1]).stdout, stderr: "")
    #expect(VolumeInfo(unknown) == nil)
    #expect(VolumeInfo(ProcessResult(exitCode: 0, stdout: "   Volume UUID:   UUID-1\n", stderr: "")) == nil)
    #expect(VolumeInfo(diskInfo(["MountPoint": ""]))?.isAPFS == false)
}
