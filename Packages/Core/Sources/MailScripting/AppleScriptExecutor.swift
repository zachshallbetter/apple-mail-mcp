import Foundation

/// Production `ScriptExecutor`: runs one handler of `MailScriptLibrary.source` through `NSAppleScript`.
///
/// Values never touch script source. Each call builds an `ascr`/`psbr` subroutine Apple event whose direct
/// parameter is a descriptor list of typed values, and sends it to the compiled script with `executeAppleEvent`.
///
/// `NSAppleScript` runs on the main thread. Used from a background queue it ties up the main thread: in a live run
/// (macOS 27.2.1, 2026-11-17; docs/spikes/s5-live-mail-writes.md) the call never returned and nothing on the main actor
/// ran again, while other threads kept going. On the main thread the same calls return, and a stuck Mail event is
/// released by the script's `with timeout`.
///
/// Requirements on the host process (the agent, decision 0006):
/// - keep the main run loop running (an app, `dispatchMain()`, or Swift's async `main`);
/// - put no UI or other latency-sensitive work on the main thread, which is busy for the length of each script call;
/// - never await `MailScriptRunner` results on the main actor (the reply could not be delivered until the script ends).
///
/// `@unchecked Sendable` invariant: `NSAppleScript` is not thread-safe, so the only reference to it (`script`) is read
/// and written exclusively on the main thread. All other stored properties are immutable `Sendable` values. The main
/// queue is serial, so even if the caller gives up (timeout), two Apple events from this process are never in flight
/// at once.
public final class AppleScriptExecutor: ScriptExecutor, @unchecked Sendable {
    private let source: String
    // Confined to the main thread.
    private var script: NSAppleScript?

    public init(source: String = MailScriptLibrary.source) {
        self.source = source
    }

    public func execute(_ call: ScriptCall) async throws(ScriptExecutionError) -> ScriptValue {
        if Task.isCancelled { throw .cancelled }
        let result: Result<ScriptValue, ScriptExecutionError> = await withCheckedContinuation { continuation in
            DispatchQueue.main.async { [self] in
                continuation.resume(returning: run(call))
            }
        }
        return try result.get()
    }

    /// Runs on the main thread only.
    private func run(_ call: ScriptCall) -> Result<ScriptValue, ScriptExecutionError> {
        do throws(ScriptExecutionError) {
            let compiled = try compiledScript()
            let event = try Self.makeEvent(for: call)
            var errorInfo: NSDictionary?
            let reply = compiled.executeAppleEvent(event, error: &errorInfo)
            if let errorInfo {
                throw Self.error(from: errorInfo)
            }
            return .success(try ScriptValue(descriptor: reply))
        } catch {
            return .failure(error)
        }
    }

    /// Runs on the main thread only.
    private func compiledScript() throws(ScriptExecutionError) -> NSAppleScript {
        if let script { return script }
        guard let fresh = NSAppleScript(source: source) else {
            throw .compile(message: "NSAppleScript rejected the source")
        }
        var errorInfo: NSDictionary?
        guard fresh.compileAndReturnError(&errorInfo) else {
            throw .compile(message: Self.message(from: errorInfo))
        }
        script = fresh
        return fresh
    }

    // MARK: Compile-only check

    /// Compiles `source` and returns without executing anything. Compiling resolves Mail's scripting dictionary from
    /// disk; it sends no Apple events. Used by tests and by agent startup self-checks.
    public static func compileOnly(source: String = MailScriptLibrary.source) -> Result<Void, ScriptExecutionError> {
        guard let script = NSAppleScript(source: source) else {
            return .failure(.compile(message: "NSAppleScript rejected the source"))
        }
        var errorInfo: NSDictionary?
        if script.compileAndReturnError(&errorInfo) { return .success(()) }
        return .failure(.compile(message: message(from: errorInfo)))
    }

    // MARK: Event construction

    private static let scriptSuite: AEEventClass = fourCC("ascr")
    private static let subroutineEvent: AEEventID = fourCC("psbr")
    private static let subroutineName: AEKeyword = fourCC("snam")
    private static let directObject: AEKeyword = fourCC("----")

    private static func fourCC(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    /// Builds the subroutine Apple event for `call` without sending it. The handler receives the timeout first,
    /// then `call.parameters`, as positional parameters.
    public static func makeEvent(for call: ScriptCall) throws(ScriptExecutionError) -> NSAppleEventDescriptor {
        let target = NSAppleEventDescriptor(processIdentifier: ProcessInfo.processInfo.processIdentifier)
        let event = NSAppleEventDescriptor(
            eventClass: scriptSuite, eventID: subroutineEvent, targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        // AppleScript lower-cases subroutine names.
        event.setParam(NSAppleEventDescriptor(string: call.handler.rawValue.lowercased()), forKeyword: subroutineName)
        let parameters = ScriptValue.list([.int(call.timeoutSeconds)] + call.parameters)
        event.setParam(try parameters.descriptor(), forKeyword: directObject)
        return event
    }

    private static func error(from info: NSDictionary) -> ScriptExecutionError {
        let code = (info["NSAppleScriptErrorNumber"] as? NSNumber)?.intValue ?? 0
        return .appleEvent(code: code, message: message(from: info))
    }

    private static func message(from info: NSDictionary?) -> String {
        (info?["NSAppleScriptErrorMessage"] as? String) ?? "unknown error"
    }
}

extension ScriptValue {
    /// Type code of AppleScript's `missing value` ('msng').
    static let missingValue: OSType = "msng".utf8.reduce(0) { ($0 << 8) | OSType($1) }

    /// Typed Apple event descriptor for this value. Strings become Unicode text descriptors, never source.
    public func descriptor() throws(ScriptExecutionError) -> NSAppleEventDescriptor {
        switch self {
        case .null:
            // AppleScript `missing value`. A `typeNull` descriptor reaches handlers as `current application`, which
            // the library's `is not missing value` checks do not catch (live run, 2026-11-17).
            return NSAppleEventDescriptor(typeCode: Self.missingValue)
        case .bool(let b):
            return NSAppleEventDescriptor(boolean: b)
        case .int(let i):
            guard let narrow = Int32(exactly: i) else {
                throw .invalidParameter("integer \(i) does not fit in 32 bits")
            }
            return NSAppleEventDescriptor(int32: narrow)
        case .string(let s):
            return NSAppleEventDescriptor(string: s)
        case .list(let items):
            let list = NSAppleEventDescriptor.list()
            for (offset, item) in items.enumerated() {
                list.insert(try item.descriptor(), at: offset + 1)
            }
            return list
        }
    }

    /// Decodes a handler result. Anything but null, booleans, integers, text and lists is rejected.
    public init(descriptor: NSAppleEventDescriptor) throws(ScriptExecutionError) {
        switch descriptor.descriptorType {
        case DescType(typeNull):
            self = .null
        case DescType(typeType) where descriptor.typeCodeValue == Self.missingValue:
            // AppleScript `missing value`.
            self = .null
        case DescType(typeBoolean), DescType(typeTrue), DescType(typeFalse):
            self = .bool(descriptor.booleanValue)
        case DescType(typeSInt32), DescType(typeSInt16), DescType(typeSInt64):
            self = .int(Int(descriptor.int32Value))
        case DescType(typeUnicodeText), DescType(typeUTF8Text), DescType(typeChar):
            guard let s = descriptor.stringValue else { throw .unsupportedResult("text without a string value") }
            self = .string(s)
        case DescType(typeAEList):
            var items: [ScriptValue] = []
            let count = descriptor.numberOfItems
            if count > 0 {
                for index in 1...count {
                    guard let item = descriptor.atIndex(index) else {
                        throw .unsupportedResult("list item \(index) missing")
                    }
                    items.append(try ScriptValue(descriptor: item))
                }
            }
            self = .list(items)
        default:
            throw .unsupportedResult("descriptor type \(descriptor.descriptorType)")
        }
    }
}
