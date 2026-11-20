import Foundation
import MailModel
import Testing

@testable import MailScripting

@Suite struct InjectionTests {
    @Test func hostileStringsArriveAsParametersUnchanged() async throws {
        let (bridge, executor) = makeBridge { _ in savedResult(snapshotValue()) }
        let hostile = hostileStrings
        let input = DraftInput(
            accountID: hostile[0], from: hostile[1], to: [Address(name: hostile[2], email: hostile[3])],
            cc: [Address(name: hostile[4], email: hostile[5])], bcc: [Address(name: nil, email: hostile[6])],
            subject: hostile[2], body: hostile[3] + hostile[4], attachmentPaths: [hostile[5]])
        _ = try await bridge.composeNew(
            input, disposition: .save,
            replacing: MessageRef(
                messageIDHeader: hostile[6], mailbox: MailboxRef(accountID: hostile[0], path: [hostile[1], hostile[2]])),
            trash: MailboxRef(accountID: hostile[3], path: [hostile[4]]))

        let call = try #require(executor.calls.first)
        #expect(call.handler == .composeNew)
        let p = call.parameters
        #expect(p[0] == .string(hostile[0]))
        #expect(p[1] == .string(hostile[1]))
        #expect(p[2] == .list([.list([.string(hostile[2]), .string(hostile[3])])]))
        #expect(p[3] == .list([.list([.string(hostile[4]), .string(hostile[5])])]))
        #expect(p[4] == .list([.list([.string(""), .string(hostile[6])])]))
        #expect(p[5] == .string(hostile[2]))
        #expect(p[6] == .string(hostile[3] + hostile[4]))
        #expect(p[7] == .list([.string(hostile[5])]))
        #expect(p[8] == .string("save"))
        // The bare header strips only a single bracket pair, never touching other characters.
        #expect(
            p[9]
                == .list([.string(hostile[0]), .list([.string(hostile[1]), .string(hostile[2])]), .string(hostile[6])]))
        #expect(p[10] == .list([.string(hostile[3]), .list([.string(hostile[4])])]))
    }

    @Test func hostileMessageIDsAndMailboxPathsAreParametersForEveryOperation() async throws {
        let (bridge, executor) = makeBridge { call in
            switch call.handler {
            case .setState:
                return .list([
                    .string("ok"), flagsValue(read: false, flagged: false, index: -1, junk: false),
                    flagsValue(read: true, flagged: false, index: -1, junk: false),
                ])
            case .readMessage: return .list([.string("ok"), snapshotValue()])
            default: return relocationResult(before: 0, after: 1, remaining: 0)
            }
        }
        for text in hostileStrings {
            let ref = MessageRef(messageIDHeader: "<\(text)>", mailbox: MailboxRef(accountID: text, path: [text, "x"]))
            let dest = MailboxRef(accountID: text, path: [text])
            _ = try await bridge.moveMessage(ref, to: dest)
            _ = try await bridge.copyMessage(ref, to: dest)
            _ = try await bridge.archiveMessage(ref, archive: dest)
            _ = try await bridge.trashMessage(ref, trash: dest)
            _ = try await bridge.discardDraft(ref, trash: dest)
            _ = try await bridge.setState(ref, change: MessageStateChange(read: true))
            _ = try await bridge.readMessage(ref)
            let expectedRef: ScriptValue = .list([.string(text), .list([.string(text), .string("x")]), .string(text)])
            for call in executor.calls.suffix(7) { #expect(call.parameters[0] == expectedRef) }
        }
    }

    @Test func descriptorsCarryHostileStringsAsTypedText() throws {
        for text in hostileStrings {
            let value = ScriptValue.list([.string(text), .list([.string(text)]), .int(3), .bool(true), .null])
            let descriptor = try value.descriptor()
            #expect(descriptor.descriptorType == DescType(typeAEList))
            #expect(descriptor.atIndex(1)?.descriptorType == DescType(typeUnicodeText))
            #expect(descriptor.atIndex(1)?.stringValue == text)
            #expect(try ScriptValue(descriptor: descriptor) == value)
        }
    }

    @Test func subroutineEventCarriesHandlerNameTimeoutAndParameters() throws {
        let text = hostileStrings[2]
        let call = ScriptCall(
            handler: .moveMessage, parameters: [.string(text), .list([.string(text)])], timeoutSeconds: 30)
        let event = try AppleScriptExecutor.makeEvent(for: call)
        #expect(event.eventClass == 0x6173_6372)  // 'ascr'
        #expect(event.eventID == 0x7073_6272)  // 'psbr'
        #expect(event.paramDescriptor(forKeyword: 0x736E_616D)?.stringValue == "move_message")
        let direct = try #require(event.paramDescriptor(forKeyword: 0x2D2D_2D2D))
        #expect(direct.numberOfItems == 3)
        #expect(direct.atIndex(1)?.int32Value == 30)
        #expect(direct.atIndex(2)?.stringValue == text)
        #expect(direct.atIndex(3)?.atIndex(1)?.stringValue == text)
    }

    @Test func oversizedIntegerIsRejectedNotTruncated() {
        #expect(throws: ScriptExecutionError.self) { try ScriptValue.int(Int(Int32.max) + 1).descriptor() }
    }

    @Test func unsupportedResultTypesAreRejected() throws {
        let record = NSAppleEventDescriptor.record()
        #expect(throws: ScriptExecutionError.self) { try ScriptValue(descriptor: record) }
    }
}
