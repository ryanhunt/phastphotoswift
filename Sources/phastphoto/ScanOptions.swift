import PhastPhotoProtocol

/// Extract the hardware settings before discovering or claiming a scanner.
func scanSettings(from args: inout [String]) throws -> ScanSettings {
    func value(_ key: String) throws -> String? {
        guard let i = args.firstIndex(of: key) else { return nil }
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
            throw UsageError(description: "\(key) needs a value")
        }
        defer { args.removeSubrange(i ... i + 1) }
        return args[i + 1]
    }

    func flag(_ key: String) -> Bool {
        guard let i = args.firstIndex(of: key) else { return false }
        args.remove(at: i)
        return true
    }

    let shortcuts: [String: ScanSettings] = [
        "-photo": .photo, "--photo": .photo, "-document": .document, "--document": .document, "--glass": .glass
    ]
    let selectors = args.indices.filter { args[$0] == "--preset" || shortcuts[args[$0]] != nil }
    guard selectors.count <= 1 else {
        throw UsageError(description: "choose only one of -photo, -document, --preset or --glass")
    }
    var settings = ScanSettings()
    if let index = selectors.first, let template = shortcuts[args[index]] {
        settings = template
        args.remove(at: index)
    } else if let name = try value("--preset") {
        guard let profile = ScanSettings.Profile(rawValue: name) else {
            throw UsageError(description: "--preset takes photos, documents or long-documents")
        }
        settings = ScanSettings(profile: profile)
    }
    if let dpi = try value("--dpi") { settings.resolution = Int(dpi) ?? -1 }
    if let quality = try value("--quality") { settings.jpegQuality = Int(quality) ?? -1 }
    if let width = try value("--width") {
        guard let inches = Double(width), inches.isFinite else { throw UsageError(description: "--width needs a number of inches") }
        settings.widthInches = inches
    }
    if let length = try value("--length") {
        guard let inches = Double(length) else { throw UsageError(description: "--length needs a number of inches") }
        settings.maximumLengthInches = inches
    }
    if let feed = try value("--double-feed") {
        switch feed {
        case "off", "0": settings.doubleFeedDetection = .off
        case "1": settings.doubleFeedDetection = .level1
        case "3": settings.doubleFeedDetection = .level3
        default: throw UsageError(description: "--double-feed takes off, 1 or 3")
        }
    }
    if let margin = try value("--crop-margin") {
        guard let adjustment = Int(margin) else { throw UsageError(description: "--crop-margin takes an integer from -20 to 20") }
        settings.cropMargin = adjustment
    }
    let color = try value("--color")
    let colour = try value("--colour")
    let gray = flag("--gray")
    guard [color, colour, gray ? "gray" : nil].compactMap({ $0 }).count <= 1 else {
        throw UsageError(description: "choose only one of --color, --colour or --gray")
    }
    if let mode = color ?? colour ?? (gray ? "gray" : nil) {
        switch mode {
        case "rgb", "color", "colour": settings.colorMode = .color
        case "gray", "grey": settings.colorMode = .gray
        case "red": settings.colorMode = .red
        case "green": settings.colorMode = .green
        case "blue": settings.colorMode = .blue
        default: throw UsageError(description: "--color takes rgb, gray, red, green or blue")
        }
    }
    settings.fastFotoColor = flag("--fastfoto-color")
    if let gamma = try value("--gamma") {
        switch gamma {
        case "1", "1.0": settings.gamma = .linear
        case "1.8": settings.gamma = .standard
        default: throw UsageError(description: "--gamma takes 1.0 or 1.8")
        }
    }
    let deskew = flag("--deskew"), noDeskew = flag("--no-deskew")
    guard !(deskew && noDeskew) else { throw UsageError(description: "choose --deskew or --no-deskew") }
    if deskew || noDeskew { settings.hardwareDeskew = deskew }
    if flag("--no-hardware-crop") { settings.hardwareCrop = false }
    // Named presets describe the FF-680W. Custom requests use the connected feeder's limits.
    if settings.profile != nil { try settings.validate() }
    else { try settings.validateWireValues() }
    return settings
}
