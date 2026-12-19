import Foundation
import Testing
import PhastPhotoProtocol

@Suite struct MaintenanceReportTests {
    private func report(info: String = "", capabilities: String = "#POFLISTd000d030d060", results: String) -> ScannerHealth {
        var metadata = ESCI2Parameters()
        metadata.append("PRV", .string(Data("18.60.SP14P2".utf8)))
        metadata.append("S/N", .string(Data("SYNTHETIC".utf8)))
        return ScannerHealth(control: ScannerInfo(fields: ESCI2Fields(parsing: metadata.data)),
                             maintenanceInfo: ESCI2Fields(parsing: Data(info.utf8)),
                             capabilities: ESCI2Fields(parsing: Data(capabilities.utf8)),
                             results: ESCI2Fields(parsing: Data(results.utf8)))
    }

    @Test func missingOrAmbiguousFieldsCannotAuthoriseWrites() {
        let values = "#SAVd010#POFd000#ADFRKITx0000005"
        let limits = "#SAVRANGd001d120#POFLISTd000d030#ADFRKITx0000000xFFFFFFF"
        let reports = [
            report(capabilities: "", results: values),
            report(capabilities: limits, results: ""),
            report(capabilities: limits + limits, results: values),
            report(capabilities: limits, results: values + values),
            report(capabilities: "#SAVRANGd120d001#POFLISTd030BAD #ADFRKITx0000001xFFFFFFF", results: values),
            report(capabilities: "#SAVRANGd001i0001000#POFLISTd030i0001000#ADFRKITx0000000", results: values)
        ]
        for current in reports {
            for change in [MaintenanceChange.sleep(11), .powerOff(30), .resetRoller(expectedCount: 5)] {
                #expect(throws: ScannerMaintenanceError.unsupported) { try change.parameters(for: current) }
            }
        }
    }

    @Test func verificationRejectsChangesToOtherSettingsOrLifetimeCounts() {
        let current = report(results: "#SAVd010#POFd000#ADFRKITx0000005#ADFSCNTx000000A")
        let rolled = report(results: "#SAVd011#POFd000#ADFRKITx0000000#ADFSCNTx000000A")
        let lost = report(results: "#SAVd010#POFd000#ADFRKITx0000000#ADFSCNTx0000000")
        #expect(throws: ScannerMaintenanceError.unverified) { try MaintenanceChange.sleep(11).verify(rolled, after: current) }
        let reset = MaintenanceChange.resetRoller(expectedCount: 5)
        #expect(throws: ScannerMaintenanceError.unverified) { try reset.verify(rolled, after: current) }
        #expect(throws: ScannerMaintenanceError.unverified) { try reset.verify(lost, after: current) }
    }

    @Test func totalsAreIndependentOfReplacementRollers() throws {
        let health = report(info: "#ADFRKITi0200000#ADFrkiti0198000",
                            results: "#ADFSCNTi0000021#ADFDCNTi0000034#ADFRKITi0000008#ADFJAM i0000002"
                                + "#ADFDFUSi0000003#ADFDFLNi0000000#SAVd010#POFd000#ADFNEW i0000123")
        #expect(health.counts?.singleSided == 21)
        #expect(health.counts?.doubleSided == 34)
        #expect(health.counts?.feederSheets == 55)
        #expect(health.counts?.paperJams == 2 && health.counts?.doubleFeeds == 3)
        let kit = try #require(health.rollerKit)
        #expect(kit.used == 8 && kit.life == 200000 && kit.warningAt == 198000)
        #expect(kit.remainingFraction == 1 - 8.0 / 200000)
        #expect(health.firmware?.device == "18.60.SP14P2")
        #expect(health.firmware?.package == nil && health.network == nil)
        #expect(health.power?.sleepMinutes == 10 && health.power?.powerOffMinutes == 0)
        #expect(health.power?.powerOffChoices == [0, 30, 60])
        #expect(health.unlabelled["ADF NEW "] == 123)
        #expect(health.maintenance?.results.values("ADF", named: "NEW ") == [.integer(123)])
        #expect(!health.displayFields().contains { $0.value == "SYNTHETIC" })
        #expect(health.displayFields(showIdentifiers: true).contains { $0.value == "SYNTHETIC" })
    }

    @Test func missingCountersAreNotZeroOrRollerUsage() {
        let kit = report(results: "#ADFRKITi0000123")
        #expect(kit.counts == nil && kit.rollerKit?.used == 123)
        #expect(kit.rollerKit?.remainingFraction == nil)
        let partial = report(results: "#ADFSCNTi-000001#ADFDCNTi0000005#ADFDFUSi0000007#ADFDFLNi0000003")
        #expect(partial.counts?.singleSided == nil && partial.counts?.doubleSided == 5)
        #expect(partial.counts?.feederSheets == nil && partial.counts?.doubleFeeds == nil)
        #expect(partial.unlabelled["ADF DFUS"] == 7 && partial.unlabelled["ADF DFLN"] == 3)
    }
}
