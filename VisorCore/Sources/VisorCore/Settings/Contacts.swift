import Foundation

/// The glasses' contact store: RLDrive namespaces contacts_native, contacts_whats_app, contacts_messenger and
/// contacts_instagram, objects of type "contact" keyed by the provider's contact id, data a FlexBuffers map as the
/// Meta app writes it. The assistant resolves the senders it announces against it.
public struct GlassesContact: Equatable {
    public let id: String
    public let name: String
    /// Each number as the Meta app writes it: type, country code, number, an empty field, label.
    public let numbers: [Number]
    public let favorite: Bool
    public let nicknames: [String]

    /// type: 0 work, 1 home, 2 mobile, 3 other.
    public struct Number: Equatable {
        public let type: Int
        public let countryCode: String
        public let label: String
        public let number: String
        public init(type: Int, countryCode: String, label: String, number: String) {
            self.type = type; self.countryCode = countryCode; self.label = label; self.number = number
        }
    }

    public init(id: String, name: String, numbers: [Number] = [], favorite: Bool = false, nicknames: [String] = []) {
        self.id = id; self.name = name; self.numbers = numbers; self.favorite = favorite; self.nicknames = nicknames
    }
}

public let TYPE_CONTACT = "contact"

public func contactsNamespace(_ provider: String) -> String { "contacts_\(provider)" }

/// One contact as a FlexBuffers map: name, phoneNumbers ("type,cc,number,,label" joined by ";"), ...
public func encodeContact(_ c: GlassesContact) -> [UInt8] {
    let b = FlexBuffersBuilder(flags: FlexBuffersBuilder.BUILDER_FLAG_SHARE_KEYS)
    let start = b.startMap()
    b.putString("name", c.name)
    b.putString("nicknames", c.nicknames.map(csv).joined(separator: ";"))
    b.putString("relationship", "")
    b.putString("phoneNumbers", c.numbers.map { [typeName($0.type), $0.countryCode, $0.number, "", csv($0.label)].joined(separator: ",") }.joined(separator: ";"))
    b.putInt("contactType", 0)
    b.putBoolean("isFavorite", c.favorite)
    b.putString("profilePictureUri", "")
    b.putString("shareableEncryptedChatID", "")
    b.putInt("scoreSharedAt", 0)
    b.putBoolean("isE2EE", false)
    b.putString("groupParticipants", "")
    b.endMap(nil, start)
    return b.finish()
}

// The Meta app writes the type by name: CUSTOM for anything other than work, home and mobile.
private func typeName(_ type: Int) -> String {
    switch type { case 0: return "WORK"; case 1: return "HOME"; case 2: return "CELL"; default: return "CUSTOM" }
}

private func csv(_ s: String) -> String {
    s.utf16.contains { $0 == 0x2C || $0 == 0x3B || $0 == 0x22 } ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
}

/// A contact object for readNamespace's push.
public func contactObject(_ c: GlassesContact) -> PushObject { PushObject(c.id, TYPE_CONTACT, encodeContact(c)) }

/// The glasses' grants to phone apps, as the Meta app keeps them in RLDrive: namespace PERMISSIONS_NAMESPACE, type
/// `permission_manifest`, uri `<package>_<permission>`, a FlexBuffers map of `app_package`, `permission` and
/// `user_consent` (`ALWAYS`, `ONCE` or `NEVER`). The Display's permission bridge answers toolkit apps from them.
public let PERMISSIONS_NAMESPACE = "ecosystem_permissions"

/// A grant of `permission`, such as `android.permission.DEV_MODE`, to `app`, for readNamespace's push.
public func permissionObject(_ app: String, _ permission: String, _ consent: String) -> PushObject {
    let b = FlexBuffersBuilder(flags: FlexBuffersBuilder.BUILDER_FLAG_SHARE_KEYS)
    let start = b.startMap()
    b.putString("app_package", app)
    b.putString("permission", permission)
    b.putString("user_consent", consent)
    b.endMap(nil, start)
    return PushObject("\(app)_\(permission)", "permission_manifest", b.finish())
}
