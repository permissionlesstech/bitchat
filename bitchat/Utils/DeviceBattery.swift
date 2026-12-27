//
// DeviceBattery.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
#if os(iOS)
import UIKit
#endif

enum DeviceBattery {
    /// The charge in percent, or `nil` where the system does not say, as on a
    /// Mac or in the Simulator.
    @MainActor
    static func percent() -> UInt8? {
        #if os(iOS)
        let device = UIDevice.current
        let wasMonitoring = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = wasMonitoring }
        guard device.batteryLevel >= 0 else { return nil }
        return UInt8(min(100, max(0, Int((device.batteryLevel * 100).rounded()))))
        #else
        return nil
        #endif
    }
}
