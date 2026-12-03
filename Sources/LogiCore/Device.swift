// HID++ 2.0: requests to a device's features, and their replies.

import Foundation

let reportShort: UInt8 = 0x10, reportLong: UInt8 = 0x11
let longLength = 20
let softwareID: UInt8 = 0x0B  // any non-zero nibble; lets us tell replies from notifications

let rootIndex: UInt8 = 0x00
let featureDeviceInfo = 0x0003
let featureDeviceName = 0x0005
let featureSmartShift = 0x2110
let featureSmartShiftEnhanced = 0x2111
let featureHiResWheel = 0x2121
let featureWirelessStatus = 0x1D4B
let featureDPI = 0x2201  // adjustable DPI
let featureThumbWheel = 0x2150  // the side wheel
let featureControls = 0x1B04    // the buttons: which there are, and having them reported

// Firmware update features: never called, no override.
let firmwareUpdateFeatures: Set<Int> = [0x00C0, 0x00C1, 0x00C2, 0x00C3, 0x00D0, 0x00D1]

public final class Device {
    let handle: HIDHandle
    let index: UInt8  // 0xFF = the device itself (Bluetooth/USB); 1..6 = slots behind a receiver
    public var name: String
    private var features: [Int: UInt8] = [:]  // feature ID -> its index on this device

    init(handle: HIDHandle, index: UInt8, name: String) {
        self.handle = handle
        self.index = index
        self.name = name
    }

    /// Send one long HID++ 2.0 request without waiting for the reply. Returns the
    /// function byte the reply will carry.
    @discardableResult
    func send(_ featureIndex: UInt8, _ function: Int, _ params: [UInt8] = []) throws -> UInt8 {
        let functionByte = UInt8((function & 0x0F) << 4) | softwareID
        var message = [reportLong, index, featureIndex, functionByte] + params
        message += [UInt8](repeating: 0, count: max(0, longLength - message.count))
        try handle.write(message)
        return functionByte
    }

    /// Send one long HID++ 2.0 request, return the 16 reply parameter bytes.
    func request(_ featureIndex: UInt8, _ function: Int, _ params: [UInt8] = [],
                 timeout: Double = 2.0) throws -> [UInt8] {
        let functionByte = try send(featureIndex, function, params)
        let deadline = monotonic() + timeout
        while true {
            let left = deadline - monotonic()
            if left <= 0 { break }
            let r = try handle.read(timeout: max(0.001, left))
            if r.count < 6 || (r[0] != reportShort && r[0] != reportLong) || r[1] != index {
                continue
            }
            if r[2] == featureIndex && r[3] == functionByte {
                return Array(r[4...])
            }
            if (r[2] == 0xFF || r[2] == 0x8F) && r[3] == featureIndex && r[4] == functionByte {
                throw HIDError.hidpp(code: r[5], proto: r[2] == 0xFF ? 2 : 1)
            }
        }
        throw HIDError.timeout
    }

    /// True if a HID++ 2.0 device answers at this index.
    func ping(timeout: Double) throws -> Bool {
        do {
            return try request(rootIndex, 1, [0, 0, 0xA5], timeout: timeout)[2] == 0xA5
        } catch HIDError.hidpp {
            return false
        } catch HIDError.timeout {
            return false
        }
    }

    /// Root.getFeature -> the feature's index, or nil if the device doesn't have it.
    func feature(_ id: Int) throws -> UInt8? {
        if id == 0 { return 0 }
        if features[id] == nil {
            let r = try request(rootIndex, 0, [UInt8(id >> 8), UInt8(id & 0xFF)])
            if r[0] == 0 { return nil }
            features[id] = r[0]
        }
        return features[id]
    }

    func call(_ id: Int, _ function: Int, _ params: [UInt8] = []) throws -> [UInt8] {
        if firmwareUpdateFeatures.contains(id) {
            throw HIDError.missing(String(format: "0x%04X is a firmware-update feature; refusing to call it", id))
        }
        guard let index = try feature(id) else {
            throw HIDError.missing(String(format: "feature 0x%04X is not present on this device", id))
        }
        return try request(index, function, params)
    }

    func readName() throws -> String {
        do {
            let length = Int(try call(featureDeviceName, 0)[0])
            var out: [UInt8] = []
            while out.count < length {
                out += try call(featureDeviceName, 1, [UInt8(out.count)]).prefix(length - out.count)
            }
            return String(decoding: out, as: UTF8.self)
        } catch HIDError.hidpp {
            return name
        } catch HIDError.timeout {
            return name
        } catch HIDError.missing {
            return name
        }
    }
}
