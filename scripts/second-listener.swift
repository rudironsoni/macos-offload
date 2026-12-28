// Another program with a say in the eject of one disk: second-listener BSD_NAME refuse|hang
import DiskArbitration
import Foundation

let name = CommandLine.arguments[1]
let hangs = CommandLine.arguments[2] == "hang"
guard name.hasPrefix("disk"), name.contains("s"), let session = DASessionCreate(nil) else { exit(64) }
// Never without a match: macOS would ask about every disk of this Mac.
let match = [kDADiskDescriptionMediaBSDNameKey: name] as CFDictionary
let context = UnsafeMutableRawPointer(bitPattern: hangs ? 1 : 2)
DARegisterDiskUnmountApprovalCallback(session, match, { _, context in
    if context == UnsafeMutableRawPointer(bitPattern: 1) { sleep(60) }
    return Unmanaged.passRetained(DADissenterCreate(nil, DAReturn(bitPattern: 0xF8DA_0002), "the second listener says no" as CFString))
}, context)
DASessionSetDispatchQueue(session, DispatchQueue(label: "second-listener"))
print("ready")
fflush(stdout)
sleep(120)
