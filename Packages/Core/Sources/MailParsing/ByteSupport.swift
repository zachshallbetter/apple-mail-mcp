let carriageReturn: UInt8 = 0x0D
let lineFeed: UInt8 = 0x0A
let space: UInt8 = 0x20
let tab: UInt8 = 0x09

/// The value of an ASCII hexadecimal digit, or nil.
func hexValue(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: byte - 0x30
    case 0x41...0x46: byte - 0x41 + 10
    case 0x61...0x66: byte - 0x61 + 10
    default: nil
    }
}

func isLinearWhitespace(_ byte: UInt8) -> Bool { byte == space || byte == tab }

/// The bytes without leading and trailing space or tab.
func trimmed(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
    var lower = bytes.startIndex
    var upper = bytes.endIndex
    while lower < upper, isLinearWhitespace(bytes[lower]) { lower += 1 }
    while upper > lower, isLinearWhitespace(bytes[upper - 1]) { upper -= 1 }
    return bytes[lower..<upper]
}

func asciiLowercased(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte }

/// Whether `bytes` contains `pattern` starting at `index`.
func hasPrefix(_ pattern: [UInt8], in bytes: [UInt8], at index: Int) -> Bool {
    guard index >= 0, index + pattern.count <= bytes.count else { return false }
    var offset = 0
    while offset < pattern.count {
        if bytes[index + offset] != pattern[offset] { return false }
        offset += 1
    }
    return true
}
