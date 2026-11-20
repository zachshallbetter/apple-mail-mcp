import Testing

@testable import MailPolicy

private let illegal: SendPhase? = nil

/// Expected result for every (phase, event) with the deadline not passed; nil means illegal.
private let table: [SendPhase: [SendEvent: SendPhase?]] = [
    .pending: [
        .confirmDigestMatch: .confirmed, .confirmDigestMismatch: .declined, .decline: .declined,
        .expire: illegal, .sendSucceeded: illegal, .sendFailed: illegal, .autoConfirmTrusted: .confirmed,
    ],
    .confirmed: [
        .confirmDigestMatch: illegal, .confirmDigestMismatch: illegal, .decline: illegal, .expire: illegal,
        .sendSucceeded: .sent, .sendFailed: .failed, .autoConfirmTrusted: illegal,
    ],
    .sent: Dictionary(uniqueKeysWithValues: SendEvent.allCases.map { ($0, illegal) }),
    .declined: Dictionary(uniqueKeysWithValues: SendEvent.allCases.map { ($0, illegal) }),
    .expired: Dictionary(uniqueKeysWithValues: SendEvent.allCases.map { ($0, illegal) }),
    .failed: Dictionary(uniqueKeysWithValues: SendEvent.allCases.map { ($0, illegal) }),
]

@Suite struct StateMachineTests {
    @Test func tableCoversEveryPairAndMatches() throws {
        for phase in SendPhase.allCases {
            for event in SendEvent.allCases {
                let expected = try #require(table[phase]?[event], "table missing \(phase)/\(event)")
                if let next = expected {
                    #expect(try SendStateMachine.next(from: phase, on: event, deadlinePassed: false) == next)
                } else {
                    #expect(throws: PolicyError.illegalTransition(phase: phase, event: event)) {
                        try SendStateMachine.next(from: phase, on: event, deadlinePassed: false)
                    }
                }
            }
        }
    }

    @Test func deadlinePassedExpiresPendingConfirms() throws {
        #expect(try SendStateMachine.next(from: .pending, on: .confirmDigestMatch, deadlinePassed: true) == .expired)
        #expect(try SendStateMachine.next(from: .pending, on: .confirmDigestMismatch, deadlinePassed: true) == .expired)
        #expect(try SendStateMachine.next(from: .pending, on: .expire, deadlinePassed: true) == .expired)
        #expect(try SendStateMachine.next(from: .pending, on: .decline, deadlinePassed: true) == .declined)
        #expect(try SendStateMachine.next(from: .pending, on: .autoConfirmTrusted, deadlinePassed: true) == .expired)
    }

    @Test func deadlineDoesNotAffectOtherPhases() throws {
        for phase in SendPhase.allCases where phase != .pending {
            for event in SendEvent.allCases {
                let expected = try #require(table[phase]?[event])
                if let next = expected {
                    #expect(try SendStateMachine.next(from: phase, on: event, deadlinePassed: true) == next)
                } else {
                    #expect(throws: PolicyError.illegalTransition(phase: phase, event: event)) {
                        try SendStateMachine.next(from: phase, on: event, deadlinePassed: true)
                    }
                }
            }
        }
    }

    @Test func publicStateMapping() {
        #expect(SendPhase.pending.publicState == .pendingConfirmation)
        #expect(SendPhase.confirmed.publicState == .pendingConfirmation)
        #expect(SendPhase.sent.publicState == .sent)
        #expect(SendPhase.declined.publicState == .declined)
        #expect(SendPhase.expired.publicState == .expired)
        #expect(SendPhase.failed.publicState == .failed)
        #expect(SendPhase.allCases.filter(\.isTerminal).count == 4)
    }
}
