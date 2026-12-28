import Contacts
import Foundation

/// Maps iMessage handles (phone numbers, emails) to names from your Contacts, so reminders can say
/// "Confirm meeting with Maya". Loaded once into memory, refreshed hourly; nothing leaves the Mac.
@MainActor
final class ContactBook {
    private let store = CNContactStore()
    private var byPhone: [String: String] = [:]   // last 10 digits → name
    private var byEmail: [String: String] = [:]   // lowercased email → name
    private var loadedAt: Date?

    var isAuthorized: Bool {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        return status == .authorized
    }

    func requestAccess() async -> Bool {
        let granted = (try? await store.requestAccess(for: .contacts)) ?? false
        if granted { reload() }
        return granted
    }

    func name(for handle: String) -> String? {
        guard isAuthorized else { return nil }
        if loadedAt == nil || Date().timeIntervalSince(loadedAt!) > 3600 { reload() }
        let h = handle.trimmingCharacters(in: .whitespaces)
        if h.contains("@") { return byEmail[h.lowercased()] }
        let key = Self.phoneKey(h)
        return key.isEmpty ? nil : byPhone[key]
    }

    /// Whether anyone in your contacts goes by this name.
    func knows(_ name: String) -> Bool {
        guard isAuthorized else { return false }
        if loadedAt == nil { reload() }
        return (Array(byPhone.values) + Array(byEmail.values)).contains { MemoryGate.samePerson($0, name) }
    }

    private func reload() {
        guard isAuthorized else { return }
        var phones: [String: String] = [:]
        var emails: [String: String] = [:]
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey,
                    CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        let request = CNContactFetchRequest(keysToFetch: keys)
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                let name = Self.shortName(contact)
                guard !name.isEmpty else { return }
                for p in contact.phoneNumbers {
                    let key = Self.phoneKey(p.value.stringValue)
                    if !key.isEmpty, phones[key] == nil { phones[key] = name }
                }
                for e in contact.emailAddresses {
                    let key = (e.value as String).lowercased()
                    if emails[key] == nil { emails[key] = name }
                }
            }
            byPhone = phones
            byEmail = emails
            loadedAt = Date()
            Log.info("[contacts] loaded \(phones.count) numbers, \(emails.count) emails")
        } catch {
            Log.error("[contacts] load failed: \(error.localizedDescription)")
        }
    }

    /// "Maya Example" → "Maya Example"; nickname wins; company only if there's no person name.
    private nonisolated static func shortName(_ c: CNContact) -> String {
        if !c.nickname.isEmpty { return c.nickname }
        let full = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        return full.isEmpty ? c.organizationName : full
    }

    /// Compare phone numbers by their last 10 digits, so +1 (415) 555-0123 matches 4155550123.
    nonisolated static func phoneKey(_ raw: String) -> String {
        let digits = raw.filter(\.isNumber)
        return digits.count >= 7 ? String(digits.suffix(10)) : ""
    }
}
