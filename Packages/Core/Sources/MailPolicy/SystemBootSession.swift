import Darwin
import Foundation
import MailModel

/// Kernel-owned lifetime evidence. Never infer a boot change from wall clocks, process IDs or caller input.
public enum SystemBootSession {
    public static func current() throws(MailServiceError) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        var count = buffer.count
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &count, nil, 0) == 0,
            count > 1, count <= buffer.count
        else { throw .policyDenied(reason: "system boot evidence unavailable") }
        let value = String(decoding: buffer.prefix(count - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard let uuid = UUID(uuidString: value) else {
            throw .policyDenied(reason: "invalid system boot evidence")
        }
        return uuid.uuidString.lowercased()
    }
}
