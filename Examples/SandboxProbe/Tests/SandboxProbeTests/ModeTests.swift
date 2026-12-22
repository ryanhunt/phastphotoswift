import Testing
@testable import SandboxProbe

/// Only the command line: these run nothing and touch no USB.
@Suite struct ModeTests {
    @Test(arguments: [([], .explain), (["--simulate"], .simulate), (["--device"], .device(scan: false, start: false)),
                      (["--device", "--scan"], .device(scan: true, start: false)),
                      (["--device", "--start"], .device(scan: false, start: true)),
                      (["--device", "--scan", "--start"], .device(scan: true, start: true)),
                      (["--device", "--hold", "30"], .hold(seconds: 30)),
                      (["--iousblib"], .iousblib)] as [([String], Mode)])
    func accepts(arguments: [String], mode: Mode) {
        #expect(Mode(arguments) == mode)
        #expect(mode.touchesScanner == (arguments.contains("--device") || arguments.contains("--iousblib")))
    }

    /// The first version took `--simulate --device` for `--device` and would have opened the scanner.
    @Test(arguments: [["--simulate", "--device"], ["--device", "--simulate"], ["--scan"], ["--start"], ["--hold", "5"],
                      ["--device", "--hold"], ["--device", "--hold", "0"], ["--device", "--hold", "x"],
                      ["--device", "--hold", "5", "--scan"], ["--device", "--device"], ["--help"], [""],
                      ["--iousblib", "--device"], ["--device", "--iousblib"], ["--iousblib", "--simulate"],
                      ["--simulate", "--iousblib"], ["--iousblib", "--scan"], ["--iousblib", "--start"],
                      ["--iousblib", "--hold", "5"], ["--iousblib", "--iousblib"], ["--IOUSBLib"], ["iousblib"]])
    func refusesAnythingElse(arguments: [String]) {
        #expect(Mode(arguments) == nil)
    }
}
