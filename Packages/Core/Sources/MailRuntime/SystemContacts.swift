import Contacts
import Foundation
import MailModel

/// Contacts through the Contacts framework (decision 0021): name, email addresses, organization and job title, and
/// nothing else. Under the hardened runtime the agent's access is attributed to the app, which carries the Contacts
/// entitlement and usage text.
struct SystemContactsDirectory: ContactsDirectory {
    /// How long a first-use prompt may wait for the user before the call answers from mail alone.
    static let promptWait: Duration = .seconds(60)

    /// Built per call: key descriptors aren't `Sendable`.
    private static var keys: [any CNKeyDescriptor] {
        [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactOrganizationNameKey as CNKeyDescriptor, CNContactJobTitleKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
        ]
    }

    func access() -> ContactsAccess {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: .granted
        case .denied, .restricted: .denied
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    func requestAccess() async -> ContactsAccess {
        let asked = Task.detached { _ = try? await CNContactStore().requestAccess(for: .contacts) }
        let waited = Task.detached {
            try? await Task.sleep(for: Self.promptWait)
            asked.cancel()
        }
        _ = await asked.value
        waited.cancel()
        return access()
    }

    func search(_ query: String, limit: Int) async throws(MailServiceError) -> [ContactCard] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, limit > 0 else { return [] }
        var found: [ContactCard] = []
        do {
            let request = CNContactFetchRequest(keysToFetch: Self.keys)
            request.unifyResults = true
            try CNContactStore().enumerateContacts(with: request) { contact, stop in
                let card = Self.card(contact)
                let haystack = ([card.name, card.organization ?? ""] + card.emails).joined(separator: " ")
                if words.allSatisfy({
                    haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }),
                    !card.emails.isEmpty
                {
                    found.append(card)
                    if found.count >= limit { stop.pointee = true }
                }
            }
        } catch {
            throw Self.mapped(error)
        }
        return found
    }

    func card(email: String) async throws(MailServiceError) -> ContactCard? {
        do {
            let contacts = try CNContactStore().unifiedContacts(
                matching: CNContact.predicateForContacts(matchingEmailAddress: email), keysToFetch: Self.keys)
            return contacts.first.map(Self.card)
        } catch {
            throw Self.mapped(error)
        }
    }

    private static func card(_ contact: CNContact) -> ContactCard {
        let name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
        var emails: [String] = []
        for labeled in contact.emailAddresses {
            let email = (labeled.value as String).trimmingCharacters(in: .whitespaces).lowercased()
            if !email.isEmpty, !emails.contains(email) { emails.append(email) }
        }
        return ContactCard(
            name: name, emails: emails, organization: contact.organizationName.isEmpty ? nil : contact.organizationName,
            jobTitle: contact.jobTitle.isEmpty ? nil : contact.jobTitle)
    }

    private static func mapped(_ error: any Error) -> MailServiceError {
        if let error = error as? CNError, error.code == .authorizationDenied {
            return .permissionMissing(.contacts)
        }
        return .internalError(reason: "contacts: \((error as NSError).domain) \((error as NSError).code)")
    }
}
