// Raw HID access through IOKit: finding Logitech HID++ devices, and reading and
// writing their reports.

import Foundation
import IOKit
import IOKit.hid

public let logitechVendor = 0x046D
public let hidppUsagePages: Set<Int> = [0xFF00, 0xFF43]  // USB/receiver, Bluetooth LE

public enum HIDError: Error, CustomStringConvertible {
    case io(String)                      // the device can't be reached
    case hidpp(code: UInt8, proto: Int)  // the device refused a request
    case timeout                         // no reply
    case missing(String)                 // a feature the device doesn't have

    public var description: String {
        switch self {
        case .io(let what): return what
        case .hidpp(let code, let proto): return "HID++ \(proto).0 error \(code)"
        case .timeout: return "no reply (is the mouse awake? move it and retry)"
        case .missing(let what): return what
        }
    }
}

/// Seconds on a clock that only goes forward.
public func monotonic() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1e9
}

public func logWarning(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}

/// A HID device that speaks HID++: its registry entry ID, which identifies it for as
/// long as it stays connected, and its product name.
public struct HIDInfo {
    public let id: UInt64
    public let product: String
}

/// The Logitech devices connected now that have a HID++ collection.
public func enumerateHIDPP() -> [HIDInfo] {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"),
                                       &iterator) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(iterator) }
    var found: [HIDInfo] = []
    while true {
        let service = IOIteratorNext(iterator)
        if service == 0 { break }
        defer { IOObjectRelease(service) }
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue()
        }
        guard (property("VendorID") as? Int) == logitechVendor else { continue }
        var pages = Set<Int>()
        if let page = property("PrimaryUsagePage") as? Int { pages.insert(page) }
        for pair in property("DeviceUsagePairs") as? [[String: Any]] ?? [] {
            if let page = pair["DeviceUsagePage"] as? Int { pages.insert(page) }
        }
        guard !pages.isDisjoint(with: hidppUsagePages) else { continue }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { continue }
        found.append(HIDInfo(id: id, product: property("Product") as? String ?? "?"))
    }
    return found
}

/// One opened HID device. It belongs to the thread that opened it: reports arrive
/// through that thread's run loop, which read() runs.
public final class HIDHandle {
    private let device: IOHIDDevice
    private let buffer: UnsafeMutablePointer<UInt8>
    private let bufferSize: Int
    private var queue: [[UInt8]] = []  // reports that have arrived and not been read
    private var removed = false
    private var closed = false

    /// Opens without seizing the device, so the pointer and buttons keep working.
    public init(id: UInt64) throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard service != 0 else { throw HIDError.io("the device is gone") }
        defer { IOObjectRelease(service) }
        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else {
            throw HIDError.io("the device can't be opened")
        }
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            throw HIDError.io("the device can't be opened (Input Monitoring permission?)")
        }
        self.device = device
        let size = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int
        bufferSize = max(size ?? 64, 64)
        buffer = .allocate(capacity: bufferSize)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buffer, bufferSize, { context, _, _, _, _, report, length in
            // For a device with numbered reports, as these are, the first byte is the
            // report's number.
            let handle = Unmanaged<HIDHandle>.fromOpaque(context!).takeUnretainedValue()
            handle.queue.append(Array(UnsafeBufferPointer(start: report, count: length)))
        }, context)
        IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
            Unmanaged<HIDHandle>.fromOpaque(context!).takeUnretainedValue().removed = true
        }, context)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    /// Wait up to timeout seconds for a report. Empty if none came.
    public func read(timeout: Double) throws -> [UInt8] {
        if queue.isEmpty && !removed {
            if CFRunLoopRunInMode(.defaultMode, timeout, true) == .finished {
                Thread.sleep(forTimeInterval: timeout)  // nothing to wait on: don't spin
            }
        }
        if !queue.isEmpty { return queue.removeFirst() }
        if removed { throw HIDError.io("the device was disconnected") }
        return []
    }

    /// Send an output report; its first byte is the report's number.
    public func write(_ bytes: [UInt8]) throws {
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(bytes[0]),
                                          bytes, bytes.count)
        guard result == kIOReturnSuccess else {
            throw HIDError.io(String(format: "write failed (0x%08x)", result))
        }
    }

    public func close() {
        if closed { return }
        closed = true
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit {
        close()
        buffer.deallocate()
    }
}
