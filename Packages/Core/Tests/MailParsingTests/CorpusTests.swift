import Foundation
import MailParsing
import Testing

@Suite("S8 corpus")
struct CorpusTests {
    @Test func corpusHasAll74Cases() {
        #expect(CorpusCase.all.count == 74)
    }

    @Test(arguments: CorpusCase.all)
    func caseMatchesExpectedOutput(_ corpusCase: CorpusCase) throws {
        let message = try? corpusCase.parse()
        let failures = try score(expectedURL: corpusCase.expected, message: message)
        #expect(failures.isEmpty, "\(corpusCase.name): \(failures.joined(separator: "; "))")
    }
}
