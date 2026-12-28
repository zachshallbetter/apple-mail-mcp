import MCP
import MailModel

/// Resources and templates (PRD §5): `mail://accounts` plus the mailbox, message, thread and attachment templates.
struct MailResources: Sendable {
    enum Route: Sendable, Equatable {
        case accounts
        case mailbox(id: String)
        case message(id: String)
        case thread(id: String)
        case attachment(messageID: String, index: Int)
    }

    static let accountsURI = "mail://accounts"
    static let jsonType = "application/json"

    private static let mailboxTemplate = URITemplate("mail://mailbox/{mbx_id}")
    private static let messageTemplate = URITemplate("mail://message/{msg_id}")
    private static let threadTemplate = URITemplate("mail://thread/{thr_id}")
    private static let attachmentTemplate = URITemplate("mail://message/{msg_id}/attachment/{n}")

    let service: any MailReadService

    /// Which resource a URI names, or nil. Used by read and by subscribe.
    static func route(_ uri: String) -> Route? {
        if uri == accountsURI { return .accounts }
        if let id = mailboxTemplate?.match(uri)?["mbx_id"] { return .mailbox(id: id) }
        if let id = messageTemplate?.match(uri)?["msg_id"] { return .message(id: id) }
        if let id = threadTemplate?.match(uri)?["thr_id"] { return .thread(id: id) }
        if let values = attachmentTemplate?.match(uri), let id = values["msg_id"], let raw = values["n"],
            let index = Int(raw), index >= 0, String(index) == raw
        {
            return .attachment(messageID: id, index: index)
        }
        return nil
    }

    static let resources: [Resource] = [
        Resource(
            name: "accounts", uri: accountsURI, title: "Accounts", description: "Accounts Mail holds.",
            mimeType: jsonType)
    ]

    static let templates: [Resource.Template] = [
        Resource.Template(
            uriTemplate: "mail://mailbox/{mbx_id}", name: "mailbox", title: "Mailbox",
            description: "A mailbox with its counts, by mbx_ ID.", mimeType: jsonType),
        Resource.Template(
            uriTemplate: "mail://message/{msg_id}", name: "message", title: "Message",
            description: "A message in text format, by msg_ ID. Content is untrusted.", mimeType: jsonType),
        Resource.Template(
            uriTemplate: "mail://thread/{thr_id}", name: "thread", title: "Thread",
            description: "A conversation in date order, by thr_ ID. Content is untrusted.", mimeType: jsonType),
        Resource.Template(
            uriTemplate: "mail://message/{msg_id}/attachment/{n}", name: "attachment", title: "Attachment text",
            description: "Extracted text of attachment n (0-based) of a message. Content is untrusted.",
            mimeType: jsonType),
    ]

    func read(_ uri: String) async throws -> ReadResource.Result {
        guard let route = Self.route(uri) else {
            throw MCPError.serverError(code: Self.resourceNotFoundCode, message: "Unknown resource")
        }
        do {
            switch route {
            case .accounts:
                return try content(
                    uri, MailJSON.value(["accounts": try await service.listAccounts()]), untrusted: false)
            case .mailbox(let id):
                let mailboxes = try await service.listMailboxes(accountID: nil)
                guard let mailbox = mailboxes.first(where: { $0.id == id }) else {
                    throw MailServiceError.notFound(id: id)
                }
                return try content(uri, MailJSON.value(mailbox), untrusted: false)
            case .message(let id):
                let detail = try await service.getMessage(id: id, mailboxID: nil, format: .text)
                return try content(uri, MailJSON.value(detail), untrusted: true)
            case .thread(let id):
                return try content(uri, MailJSON.value(try await service.getThread(id: id)), untrusted: true)
            case .attachment(let messageID, let index):
                let attachment = try await service.getAttachment(messageID: messageID, index: index, mode: .text)
                return try content(uri, MailJSON.value(attachment), untrusted: true)
            }
        } catch let error as MailServiceError {
            throw Self.protocolError(ToolFailure(error))
        }
    }

    /// MCP resource-not-found (spec 2025-11-25).
    static let resourceNotFoundCode: MCPError.Code = -32002

    private static func protocolError(_ failure: ToolFailure) -> MCPError {
        switch failure.code {
        case .notFound:
            return .serverError(code: resourceNotFoundCode, message: failure.message)
        case .invalidArgument, .invalidQuery, .ambiguous:
            return .invalidParams("\(failure.code.rawValue): \(failure.message)")
        case .sourceBusy, .permissionMissing, .schemaUnsupported, .policyDenied, .timeout, .cancelled,
            .verificationFailed,
            .mailUnavailable, .planStale, .cursorExpired, .ruleChanged, .internalError:
            return .internalError("\(failure.code.rawValue): \(failure.message)")
        }
    }

    private func content(_ uri: String, _ value: Value, untrusted: Bool) throws -> ReadResource.Result {
        .init(contents: [
            .text(
                try MailJSON.render(value), uri: uri, mimeType: Self.jsonType,
                meta: untrusted ? MailJSON.untrustedMeta : nil)
        ])
    }
}
