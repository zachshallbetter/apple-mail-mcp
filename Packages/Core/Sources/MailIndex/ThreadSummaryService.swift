import Foundation
import GRDB
import MailModel

extension MailIndexService {
    /// Messages of one thread read for a summary; older messages are left out (and reported as such).
    static let maxSummarizedMessages = 100

    public func getThreadSummary(id: String) async throws(MailServiceError) -> ThreadSummary {
        guard let summarizer else {
            throw .invalidArgument(field: "summarizer", reason: "on-device summarization is not enabled on this server")
        }
        let accounts = scope
        let (threadID, count, details): (String, Int, [MessageDetail]) = try await mapServiceErrors {
            try await pool.read { db in
                let scope = try Self.threadScope(id, accounts: accounts, in: db)
                let count =
                    try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM messages m WHERE \(scope.condition)",
                        arguments: StatementArguments(scope.arguments)) ?? 0
                guard count > 0 else { throw MailServiceError.notFound(id: id) }
                let ids = try String.fetchAll(
                    db,
                    sql: """
                        SELECT m.id FROM messages m WHERE \(scope.condition) \
                        ORDER BY m.date_received DESC, m.rid DESC LIMIT ?\(scope.arguments.count + 1)
                        """,
                    arguments: StatementArguments(scope.arguments + [Self.maxSummarizedMessages.databaseValue]))
                return (
                    scope.threadID, count,
                    try ids.reversed().map { try Self.detail(id: $0, mailboxID: nil, scope: accounts, in: db) }
                )
            }
        }
        if let reason = await summarizer.unavailableReason() {
            throw .invalidArgument(field: "summarizer", reason: reason)
        }
        let turns = details.map { detail in
            ThreadTurn(
                from: Self.sender(detail.summary.from), date: detail.summary.dateReceived,
                text: Self.readableText(detail.body?.text ?? detail.summary.snippet?.text ?? ""))
        }
        let transcript = ThreadTranscript(subject: details[0].summary.subject.text, messages: turns)
        let result = try await summarizer.summarize(transcript)
        guard (1...turns.count).contains(result.includedMessages), !result.text.isEmpty else {
            throw .internalError(reason: "the summarizer returned an unusable result")
        }
        return ThreadSummary(
            threadID: threadID, summary: UntrustedText(result.text), messageCount: count,
            includedMessages: result.includedMessages,
            truncated: result.includedMessages < count || result.textCut, model: result.model)
    }

    static func sender(_ address: Address?) -> String {
        guard let address else { return "unknown" }
        guard let name = address.name, !name.isEmpty else { return address.email }
        return "\(name) <\(address.email)>"
    }

    /// Text with runs of blank lines and spaces collapsed.
    static func readableText(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
            .reduce(into: [String]()) { lines, line in
                if line.isEmpty, lines.last?.isEmpty ?? true { return }
                lines.append(line)
            }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
