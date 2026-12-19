import Foundation

/// A failed FF-680W maintenance change. Read the current settings again after a lost reply.
public enum ScannerMaintenanceError: Error, Equatable, Sendable, LocalizedError {
    case unsupported
    case invalidTimer
    case rollerCountChanged
    case rejected
    case unverified

    public var errorDescription: String? {
        switch self {
        case .unsupported: "The scanner did not report the required setting and its limits."
        case .invalidTimer: "Choose a timer value offered by the scanner."
        case .rollerCountChanged: "Roller usage has changed. Check the count again before resetting it."
        case .rejected: "The scanner rejected the maintenance change."
        case .unverified: "Could not verify the change. Read the scanner's settings again before retrying."
        }
    }
}

/// Only one maintenance field can be written per transaction. There is no general counter setter.
package enum MaintenanceChange: Sendable {
    case sleep(Int)
    case powerOff(Int)
    case resetRoller(expectedCount: Int)

    /// Validate against a fresh maintenance report. Return nil when no write is necessary.
    package func parameters(for report: ScannerHealth) throws -> Data? {
        guard let maintenance = report.maintenance else { throw ScannerMaintenanceError.unsupported }
        var block = ESCI2Parameters()
        switch self {
        case .sleep(let minutes):
            guard let range = report.power?.sleepRange, let current = report.power?.sleepMinutes else {
                throw ScannerMaintenanceError.unsupported
            }
            guard range.contains(minutes) else { throw ScannerMaintenanceError.invalidTimer }
            guard current != minutes else { return nil }
            block.append("SAV", .decimal(minutes))
        case .powerOff(let minutes):
            guard let power = report.power, let current = power.powerOffMinutes, !power.powerOffChoices.isEmpty else {
                throw ScannerMaintenanceError.unsupported
            }
            guard power.powerOffChoices.contains(minutes) else { throw ScannerMaintenanceError.invalidTimer }
            guard current != minutes else { return nil }
            block.append("POF", .decimal(minutes))
        case .resetRoller(let expected):
            let limits = maintenance.capabilities["ADF"].filter { $0.first == .word("RKIT") }
            guard limits.count == 1, limits[0].count == 3, limits[0][1] == .integer(0),
                  let maximum = limits[0][2].integerValue, maximum > 0,
                  let used = report.rollerKit?.used, used <= maximum else {
                throw ScannerMaintenanceError.unsupported
            }
            guard used == expected else { throw ScannerMaintenanceError.rollerCountChanged }
            guard used != 0 else { return nil }
            block.append("ADF", .word("RKIT"), .hex(0))
        }
        return block.data
    }

    package func verify(_ updated: ScannerHealth, after original: ScannerHealth) throws {
        var timers = original.power
        var roller = original.rollerKit
        switch self {
        case .sleep(let minutes): timers?.sleepMinutes = minutes
        case .powerOff(let minutes): timers?.powerOffMinutes = minutes
        case .resetRoller: roller?.used = 0
        }
        guard updated.power == timers, updated.rollerKit == roller, updated.counts == original.counts else {
            throw ScannerMaintenanceError.unverified
        }
    }
}
