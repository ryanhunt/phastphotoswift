/// What the probe was asked to do. The whole command line has to match: anything unexpected is refused, so that a mistake
/// can't end in a mode that reaches the scanner.
enum Mode: Equatable {
    case explain
    case simulate
    case device(scan: Bool, start: Bool)
    case hold(seconds: Int)
    /// The scanner through IOUSBLib instead of IOUSBHost. Feeds no paper.
    case iousblib

    /// Every other mode stays away from USB.
    var touchesScanner: Bool {
        switch self {
        case .explain, .simulate: false
        case .device, .hold, .iousblib: true
        }
    }

    init?(_ arguments: [String]) {
        switch arguments {
        case []: self = .explain
        case ["--simulate"]: self = .simulate
        case ["--iousblib"]: self = .iousblib
        case ["--device"]: self = .device(scan: false, start: false)
        case ["--device", "--scan"]: self = .device(scan: true, start: false)
        case ["--device", "--start"]: self = .device(scan: false, start: true)
        case ["--device", "--scan", "--start"]: self = .device(scan: true, start: true)
        default:
            guard arguments.count == 3, arguments[0] == "--device", arguments[1] == "--hold",
                  let seconds = Int(arguments[2]), (1 ... 600).contains(seconds) else { return nil }
            self = .hold(seconds: seconds)
        }
    }
}
