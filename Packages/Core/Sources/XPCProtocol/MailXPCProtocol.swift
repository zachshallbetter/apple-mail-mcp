import Foundation

/// The only surface exported over XPC: opaque envelopes in, opaque envelope out.
///
/// Everything meaningful (version, method, deadline) lives inside the `Data`, so the Objective-C
/// interface never changes when the message format does.
@objc public protocol MailXPCProtocol: Sendable {
    /// Sends one `XPCRequestEnvelope`; `reply` receives exactly one `XPCResponseEnvelope`.
    @objc(callWithRequest:reply:)
    func call(_ request: Data, reply: @escaping @Sendable (Data) -> Void)

    /// Cancels the in-flight request with this id on this connection. No reply; unknown ids are ignored.
    @objc(cancelRequestWithID:)
    func cancel(requestID: String)
}

public enum MailXPCInterface {
    public static func make() -> NSXPCInterface {
        NSXPCInterface(with: MailXPCProtocol.self)
    }
}
