import Foundation

extension ScannerHealth {
    /// Original parsed fields, including the error history and settings that have no
    /// SNMP equivalent. These can contain device identifiers. Keep them out of logs.
    public struct Maintenance: Hashable, Sendable {
        public let control: ScannerInfo
        public let info: ESCI2Fields
        public let capabilities: ESCI2Fields
        public let results: ESCI2Fields
    }

    /// Read-only FF-680W maintenance replies. INFO gives roller limits, RESA gives current
    /// counts, and control INFO supplies the device revision and serial number.
    public init(control: ScannerInfo, maintenanceInfo info: ESCI2Fields,
                capabilities: ESCI2Fields, results: ESCI2Fields) {
        self.init()
        maintenance = Maintenance(control: control, info: info, capabilities: capabilities, results: results)
        if let version = control.firmwareVersion { firmware = Firmware(device: version) }
        serialNumber = control.serialNumber

        func nonnegative(_ values: [ESCI2Value]?) -> Int? {
            guard let values, values.count == 1, let value = values[0].integerValue, value >= 0 else { return nil }
            return value
        }
        func count(_ word: String) -> Int? {
            let rows = results["ADF"].filter { $0.first == .word(word) }
            guard rows.count == 1 else { return nil }
            return nonnegative(Array(rows[0].dropFirst()))
        }

        var totals = ScanCounts()
        totals.singleSided = count("SCNT")
        totals.doubleSided = count("DCNT")
        // Each duplex sheet contributes once. The roller count can be reset independently.
        if let single = totals.singleSided, let duplex = totals.doubleSided, single <= Int.max - duplex {
            totals.feederSheets = single + duplex
        }
        totals.paperJams = count("JAM ")
        // DFUS matched the SNMP double-feed count with DFLN zero. Keep the length
        // counter separate until its relationship to the total has been verified.
        if count("DFLN") == 0 { totals.doubleFeeds = count("DFUS") }
        if totals != ScanCounts() { counts = totals }

        let used = count("RKIT")
        let life = nonnegative(info.values("ADF", named: "RKIT"))
        let warning = nonnegative(info.values("ADF", named: "rkit"))
        if used != nil || life != nil || warning != nil {
            consumables = [Consumable(kind: .rollerKit, name: "Roller assembly kit", used: used,
                                      life: life, warningAt: warning)]
        }

        var timers = PowerTimers()
        if results["SAV"].count == 1 { timers.sleepMinutes = nonnegative(results.first("SAV")) }
        if results["POF"].count == 1 { timers.powerOffMinutes = nonnegative(results.first("POF")) }
        if capabilities["SAV"].count == 1, let range = capabilities.first("SAV"),
           range.count == 3, range[0] == .word("RANG"),
           let low = range[1].integerValue, let high = range[2].integerValue,
           low > 0, low <= high, high <= 999 {
            timers.sleepRange = low...high
        }
        if capabilities["POF"].count == 1, let options = capabilities.first("POF"), options.first == .word("LIST") {
            let minutes = options.dropFirst().compactMap(\.integerValue)
            if minutes.count == options.count - 1, minutes.allSatisfy({ (0...999).contains($0) }) {
                timers.powerOffChoices = minutes
            }
        }
        if timers != PowerTimers() { power = timers }

        for row in results["ADF"] {
            guard let key = row.first?.wordValue, row.count == 2, let value = row.last?.integerValue,
                  !["SCNT", "DCNT", "JAM ", "RKIT"].contains(key) else { continue }
            if totals.doubleFeeds != nil && (key == "DFUS" || key == "DFLN") { continue }
            unlabelled["ADF " + key] = value
        }
    }
}
