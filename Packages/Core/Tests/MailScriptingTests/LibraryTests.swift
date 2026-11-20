import AppKit
import Foundation
import Testing

@testable import MailScripting

@Suite struct LibraryTests {
    /// Compile only: NSAppleScript.compileAndReturnError resolves Mail's dictionary from disk and sends no Apple
    /// events. The running state of Mail must be identical before and after, which would change if compiling launched it.
    @Test func libraryCompilesWithoutExecuting() {
        let before = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").map(
            \.processIdentifier)
        let result = AppleScriptExecutor.compileOnly()
        let after = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").map(
            \.processIdentifier)
        switch result {
        case .success: break
        case .failure(let error): Issue.record("library failed to compile: \(error)")
        }
        #expect(before == after)
    }

    @Test func compileOnlyReportsSyntaxErrors() {
        let result = AppleScriptExecutor.compileOnly(source: "on broken(\nend broken")
        guard case .failure(.compile) = result else {
            Issue.record("expected compile failure, got \(result)")
            return
        }
    }

    /// Shows the compile check is meaningful: a term Mail's dictionary does not define is rejected, a defined one is not.
    @Test func compileResolvesMailTerminology() {
        func source(_ property: String) -> String {
            "on probe(m)\n tell application id \"com.apple.mail\"\n set x to \(property) of m\n end tell\nend probe"
        }
        guard case .success = AppleScriptExecutor.compileOnly(source: source("flagged status")) else {
            Issue.record("a defined Mail property should compile")
            return
        }
        guard case .failure(.compile) = AppleScriptExecutor.compileOnly(source: source("flurb status")) else {
            Issue.record("an undefined term should not compile")
            return
        }
    }

    /// The preflight is where a `from` is checked against the account's own addresses; the old pass-through of any
    /// `from` text must be gone.
    @Test func senderIsCheckedAgainstTheAccountsAddresses() {
        let source = MailScriptLibrary.source
        #expect(source.contains("from_requires_account") && source.contains("from_not_allowed"))
        #expect(source.contains("email addresses of acct"))
        #expect(!source.contains("if fromText is not \"\" then return {true, fromText}\n"))
        #expect(source.contains("if chosen is missing value then return {false, \"from_not_allowed\"}"))
        let handler =
            source.components(separatedBy: "on senderFor(").dropFirst().first?
            .components(separatedBy: "end senderFor").first ?? ""
        let firstReturn = handler.range(of: "set chosen to fromText")
        let membership = handler.range(of: "email addresses of acct")
        #expect(firstReturn != nil && membership != nil)
        if let firstReturn, let membership { #expect(membership.lowerBound < firstReturn.lowerBound) }
    }

    @Test func everyHandlerIsDefinedWithTimeoutFirst() {
        for handler in ScriptHandler.allCases {
            #expect(
                MailScriptLibrary.source.contains("on \(handler.rawValue)(timeoutSeconds"),
                "missing handler \(handler.rawValue)")
        }
    }

    @Test func everyPublicScriptHandlerHasACase() {
        let publicNames = Set(ScriptHandler.allCases.map(\.rawValue))
        let defined = MailScriptLibrary.source.split(separator: "\n").compactMap { line -> String? in
            guard line.hasPrefix("on "), line.contains("(timeoutSeconds") else { return nil }
            return String(line.dropFirst(3).prefix { $0 != "(" })
        }
        #expect(Set(defined) == publicNames)
        #expect(defined.count == publicNames.count)
    }

    @Test func sourceNeverUsesPermanentDelete() {
        // Messages are only ever moved; `delete` appears only for an emptied mailbox.
        let deletes = MailScriptLibrary.source.split(separator: "\n").filter {
            $0.contains("delete ") && !$0.contains("--")
        }
        #expect(deletes.map { $0.trimmingCharacters(in: .whitespaces) }.contains("delete mbx"))
        #expect(!MailScriptLibrary.source.contains("delete msg"))
        #expect(!MailScriptLibrary.source.contains("delete replacedMsg"))
    }
}
