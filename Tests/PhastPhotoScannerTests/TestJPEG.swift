import Foundation

/// The height in a JPEG's SOF0, as `fakeScanJPEG` lays it out.
func sofHeight(_ jpeg: Data) -> Int {
    let b = [UInt8](jpeg)
    return Int(b[13]) << 8 | Int(b[14])
}
