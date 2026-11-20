import CryptoKit
import Foundation
import MailModel

extension AppleMailWriteService {
    /// Stable per workflow/action/message key: splitting or reordering a batch cannot silently create another attempt.
    static func workflowKey(_ context: String, messageID: String) -> String {
        let bytes = Array(
            SHA256.hash(data: Data(("organize-workflow-v1\n" + context + "\n" + messageID).utf8)).prefix(16))
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9],
                bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            )
        ).uuidString.lowercased()
    }

    /// Compatibility adapter, not a bypass. The cleanup projection commits in the same transaction as each receipt.
    func performWorkflow(
        _ action: BatchAction, ids: [String], hints: [String: String], context: String,
        cleanupRunID: String? = nil, restoringCleanup: Bool = false, admissionDeadline: ContinuousClock.Instant? = nil
    ) async throws(MailServiceError) -> [WriteOutcome] {
        // Old behavior is available only to existing test fixtures, never production.
        if allowsUnjournaledOrganize { return try await perform(action, ids: ids, hints: hints) }
        let deadline = admissionDeadline ?? organizeNow().advanced(by: organizeWindow)
        if Task.isCancelled || organizeNow() >= deadline {
            return ids.map { WriteOutcome(id: $0, status: .failed, error: .cancelled) }
        }
        let kind: OrganizeRequest.Action
        var destination: String?
        switch action {
        case .archive: kind = .archive
        case .trash: kind = .trash
        case .move(let target):
            kind = .move
            destination = target
        case .copy, .setState: return try await perform(action, ids: ids, hints: hints)
        }
        var outcomes: [WriteOutcome] = []
        var stopped = false
        for id in ids {
            let key = Self.workflowKey(context, messageID: id)
            if stopped || Task.isCancelled || organizeNow() >= deadline {
                outcomes.append(WriteOutcome(id: id, status: .failed, error: .cancelled))
                continue
            }
            do throws(MailServiceError) {
                let receipt = try await prepareAndExecuteOrganize(
                    OrganizeRequest(key: key, action: kind, ids: [id], destinationID: destination), hints: hints,
                    cleanupRunID: cleanupRunID, restoringCleanup: restoringCleanup)
                guard let item = receipt.items.first else {
                    outcomes.append(
                        WriteOutcome(
                            id: id, status: .failed, error: .policyDenied(reason: "workflow receipt expired"),
                            operationKey: key))
                    stopped = true
                    continue
                }
                let status: WriteOutcome.Status
                let error: MailServiceError?
                switch item.state {
                case .verified, .reconciled:
                    status = .verified
                    error = nil
                case .unchanged:
                    status = .unchanged
                    error = nil
                case .uncertain, .dispatching:
                    status = .unverified
                    error = .sourceBusy
                    stopped = true
                case .prepared:
                    status = .failed
                    error = .cancelled
                    stopped = true
                case .rejected:
                    status = .failed
                    error = .policyDenied(reason: "workflow item rejected")
                }
                outcomes.append(WriteOutcome(id: id, status: status, error: error, operationKey: key))
            } catch {
                // A committed intent may exist even when its checkpoint/reply failed. Preserve its stable key.
                var status: WriteOutcome.Status = .unverified
                var receiptKey: String? = key
                if let store = timedActions {
                    do throws(MailServiceError) {
                        if try await store.organizeLookup(scope: journalScope, key: key) == nil {
                            status = .failed
                            receiptKey = nil
                        }
                    } catch {
                        // Storage failure preserves uncertainty.
                    }
                }
                outcomes.append(WriteOutcome(id: id, status: status, error: error, operationKey: receiptKey))
                stopped = true
            }
        }
        return outcomes
    }
}
