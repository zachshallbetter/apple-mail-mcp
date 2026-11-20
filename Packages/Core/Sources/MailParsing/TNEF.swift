/// The attachments inside a TNEF container (`winmail.dat`, MS-OXTNEF).
///
/// Reads only the attachment title and data attributes; message properties, RTF and MAPI blobs are
/// ignored. A container that ends inside an attribute yields the attachments completed before that
/// point and sets ``isTruncated``.
public struct TNEFArchive: Sendable, Equatable {
    /// One embedded file.
    public struct Member: Sendable, Equatable {
        public let name: String
        public let data: [UInt8]
    }

    public let members: [Member]
    public let isTruncated: Bool

    private static let signature: [UInt8] = [0x78, 0x9F, 0x3E, 0x22]
    private static let attachRenderData: UInt32 = 0x0006_9002
    private static let attachTitle: UInt32 = 0x0001_8010
    private static let attachData: UInt32 = 0x0006_800F

    /// Parses a container, or returns nil if the bytes do not start with the TNEF signature.
    public init?(parsing bytes: [UInt8]) {
        guard bytes.count >= 6, hasPrefix(Self.signature, in: bytes, at: 0) else { return nil }
        func word(_ offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3])
                << 24
        }
        var members: [Member] = []
        var name: String?
        var data: [UInt8]?
        func commit() {
            if let name, let data { members.append(Member(name: name, data: data)) }
            name = nil
            data = nil
        }
        var truncated = false
        var index = 6
        while index < bytes.count {
            // level (1), attribute id (4), length (4), payload, checksum (2)
            guard index + 9 <= bytes.count else {
                truncated = true
                break
            }
            let identifier = UInt32(word(index + 1))
            let length = word(index + 5)
            let payloadStart = index + 9
            guard payloadStart + length + 2 <= bytes.count else {
                truncated = true
                break
            }
            let payload = Array(bytes[payloadStart..<(payloadStart + length)])
            switch identifier {
            case Self.attachRenderData: commit()
            case Self.attachTitle:
                name = CharsetDecoder.decode(Array(payload.prefix { $0 != 0 }), charset: nil).text
            case Self.attachData: data = payload
            default: break
            }
            index = payloadStart + length + 2
        }
        commit()
        self.members = members
        isTruncated = truncated
    }
}
