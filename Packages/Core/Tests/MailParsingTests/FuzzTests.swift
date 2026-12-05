import Foundation
import MailParsing
import Testing

/// SplitMix64: a small, fixed algorithm so the mutations are identical on every run.
private struct SplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
}

@Suite("Fuzz")
struct FuzzTests {
    static let seed: UInt64 = 8
    static let truncationsPerFile = 6
    static let overwritesPerFile = 6
    /// Catches super-linear blowups, which take minutes on these inputs; the margin is for a loaded CI runner.
    static let timeBound = Duration.seconds(30)

    /// Runs everything a client would call, so a crash or hang anywhere in the API shows up.
    private func exercise(_ bytes: [UInt8], isEmlx: Bool) throws {
        let message: MIMEMessage
        do {
            message = isEmlx ? try EmlxFile(parsing: bytes).parseMessage() : try MIMEMessage.parse(bytes)
        } catch let error as MailParsingError {
            #expect(error == .emptyInput)
            return
        }
        _ = message.subject
        _ = message.from
        _ = message.to
        _ = message.cc
        _ = message.isPartial
        _ = message.textBody
        for attachment in message.attachments { _ = message.root.part(at: attachment.path)?.tnefArchive }
        for field in message.headers.all { _ = field.decodedValue }
    }

    @Test func mutatedCorpusNeverCrashesOrHangs() throws {
        var random = SplitMix64(state: Self.seed)
        var inputs = 0
        var slowest = Duration.zero
        let clock = ContinuousClock()
        for corpusCase in CorpusCase.all {
            let original = try corpusCase.sourceBytes()
            var mutations: [[UInt8]] = []
            for _ in 0..<Self.truncationsPerFile {
                mutations.append(Array(original.prefix(random.below(original.count + 1))))
            }
            for _ in 0..<Self.overwritesPerFile {
                var copy = original
                let burst = 1 + random.below(8)
                for _ in 0..<burst where !copy.isEmpty {
                    copy[random.below(copy.count)] = UInt8(truncatingIfNeeded: random.next())
                }
                mutations.append(copy)
            }
            for bytes in mutations {
                let elapsed = try clock.measure { try exercise(bytes, isEmlx: corpusCase.isEmlx) }
                slowest = max(slowest, elapsed)
                #expect(elapsed < Self.timeBound, "\(corpusCase.name): \(elapsed)")
                inputs += 1
            }
        }
        #expect(inputs >= 740)
        #expect(inputs == CorpusCase.all.count * (Self.truncationsPerFile + Self.overwritesPerFile))
        print("fuzz: \(inputs) inputs, slowest \(slowest)")
    }
}
