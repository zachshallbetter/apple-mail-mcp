import Foundation
import GRDB
import MailModel

/// Runs a throwing body and maps every failure to a typed `MailServiceError`.
///
/// Unknown errors become `internalError`; they are never dropped. Error text carries the SQLite result
/// code and message only: GRDB's own description includes statement arguments, which are message content.
func mapServiceErrors<T>(_ body: () async throws -> T) async throws(MailServiceError) -> T {
    do {
        return try await body()
    } catch let error as MailServiceError {
        throw error
    } catch let error as DatabaseError {
        throw mapDatabaseError(error)
    } catch is CancellationError {
        throw .cancelled
    } catch {
        throw .internalError(reason: String(describing: type(of: error)))
    }
}

func mapDatabaseError(_ error: DatabaseError) -> MailServiceError {
    switch error.resultCode {
    case .SQLITE_BUSY, .SQLITE_LOCKED:
        return .sourceBusy
    case .SQLITE_INTERRUPT:
        return .cancelled
    default:
        return .internalError(reason: "sqlite \(error.resultCode.rawValue): \(error.message ?? "error")")
    }
}

/// Unix seconds for a date, clamped to years 1 through 9999 so conversion cannot trap.
func epochSeconds(_ date: Date) -> Int64 {
    let seconds = date.timeIntervalSince1970
    guard seconds.isFinite else { return 0 }
    let clamped = min(max(seconds, -62_135_596_800), 253_402_300_799)
    return Int64(clamped.rounded(.down))
}
