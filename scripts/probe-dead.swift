// TEMPORARY. What the tool's own code says about a folder: main.swift FOLDER IMAGE
import Foundation
import IOKit
let folder = CommandLine.arguments[1], image = CommandLine.arguments[2]
let state = SystemMountState()
let listed = try state.attachments().filter { PathMatching.same($0.imagePath, image) || $0.mountPoints.contains(folder) }
print("tool: listed=\(listed.map { "\($0.imagePath.suffix(24)) \($0.devices) at \($0.mountPoints.count)" })", terminator: " ")
print("file=\(FileManager.default.fileExists(atPath: image)) dead=\(SystemMountProbe().isDead(mountPoint: folder))")
// Where the device of the folder hangs in the registry.
if let device = try state.mounts().entry(at: folder)?.device.dropFirst("/dev/".count),
   let matching = IOBSDNameMatching(kIOMainPortDefault, 0, String(device)) {
    var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    var chain: [String] = []
    while entry != 0 {
        var name = [CChar](repeating: 0, count: 128)
        IOObjectGetClass(entry, &name)
        let keys = ["DiskImageURL", "image-path", "DeviceOnline", "Removable"].filter {
            IORegistryEntryCreateCFProperty(entry, $0 as CFString, kCFAllocatorDefault, 0) != nil
        }
        chain.append(String(cString: name) + (keys.isEmpty ? "" : "\(keys)"))
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
        IOObjectRelease(entry)
        entry = parent
    }
    print("chain: \(device) " + chain.joined(separator: " < "))
}
