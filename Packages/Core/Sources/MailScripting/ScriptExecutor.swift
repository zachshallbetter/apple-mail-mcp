import MailModel

/// A value that crosses the Apple event boundary. Lists nest; there are no records or object specifiers.
public enum ScriptValue: Sendable, Hashable {
    /// AppleScript `missing value`.
    case null
    case bool(Bool)
    case int(Int)
    case string(String)
    case list([ScriptValue])

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var listValue: [ScriptValue]? {
        if case .list(let l) = self { return l }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

/// Public handlers of `MailScriptLibrary`. The raw value is the handler name in the script.
public enum ScriptHandler: String, Sendable, Hashable, CaseIterable {
    case composeNew = "compose_new"
    case composeReply = "compose_reply"
    case composeForward = "compose_forward"
    case composeRedirect = "compose_redirect"
    case readMessage = "read_message"
    case inspectRelocation = "inspect_relocation"
    case moveMessage = "move_message"
    case copyMessage = "copy_message"
    case archiveMessage = "archive_message"
    case trashMessage = "trash_message"
    case discardDraft = "discard_draft"
    case setState = "set_state"
    case makeMailbox = "make_mailbox"
    case renameMailbox = "rename_mailbox"
    case deleteMailbox = "delete_mailbox"
    case accountAddresses = "account_addresses"
    case listRules = "list_rules"
    case readRule = "read_rule"
    case saveRule = "save_rule"
    case deleteRule = "delete_rule"
    case createReminder = "create_reminder"
    case deleteReminder = "delete_reminder"
    case listSignatures = "list_signatures"
}

extension ScriptHandler {
    public var isReadOnly: Bool {
        switch self {
        case .readMessage, .inspectRelocation, .accountAddresses, .listRules, .readRule, .listSignatures: true
        default: false
        }
    }
}

/// One handler call. `timeoutSeconds` is sent to the script as the first handler parameter (Mail's own event
/// timeout); `parameters` are the remaining positional parameters, exactly as the handler receives them.
public struct ScriptCall: Sendable, Hashable {
    public var handler: ScriptHandler
    public var parameters: [ScriptValue]
    public var timeoutSeconds: Int

    public init(handler: ScriptHandler, parameters: [ScriptValue], timeoutSeconds: Int) {
        self.handler = handler
        self.parameters = parameters
        self.timeoutSeconds = timeoutSeconds
    }
}

/// Failure of a script execution, before mapping to `MailServiceError`.
public enum ScriptExecutionError: Error, Sendable, Hashable {
    /// Apple event or AppleScript error with its number (for example -1743).
    case appleEvent(code: Int, message: String)
    /// The library failed to compile. Never caused by a parameter value.
    case compile(message: String)
    /// A parameter cannot be represented as an Apple event descriptor.
    case invalidParameter(String)
    /// The script returned a value this layer does not decode.
    case unsupportedResult(String)
    case timeout
    case cancelled
}

/// Runs one handler call. The production implementation is `AppleScriptExecutor`; tests use `RecordingScriptExecutor`.
public protocol ScriptExecutor: Sendable {
    func execute(_ call: ScriptCall) async throws(ScriptExecutionError) -> ScriptValue
}

/// Apple event error to `MailServiceError` (PRD §8; work item e5.mail-scripting).
public enum ScriptErrorMapping {
    public static func map(_ error: ScriptExecutionError) -> MailServiceError {
        switch error {
        case .appleEvent(let code, let message):
            switch code {
            case -1743: return .permissionMissing(.automationMail)
            case -600, -609: return .mailUnavailable(reason: "Mail is not running or not reachable (error \(code))")
            case -1712: return .timeout
            default: return .mailUnavailable(reason: "Mail scripting error \(code): \(message.prefix(200))")
            }
        case .compile(let message):
            return .internalError(reason: "script library did not compile: \(message.prefix(200))")
        case .invalidParameter(let why): return .invalidArgument(field: "script_parameter", reason: why)
        case .unsupportedResult(let why): return .internalError(reason: "unsupported script result: \(why)")
        case .timeout: return .timeout
        case .cancelled: return .cancelled
        }
    }
}
