import Foundation
import IOKit
var it: io_iterator_t = 0
IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &it)
while case let e = IOIteratorNext(it), e != 0 {
  if let n = IORegistryEntryCreateCFProperty(e, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
    var id: UInt64 = 0; IORegistryEntryGetRegistryEntryID(e, &id)
    var c = [CChar](repeating: 0, count: 128); IOObjectGetClass(e, &c)
    print(id, n, String(cString: c))
  }
  IOObjectRelease(e)
}
