import Foundation

// Ported from core/identity/Diagnosis.kt and the parts of Bundle.kt core/connection uses.

/// What one trust check says about the key.
public enum Diagnosis: String, Equatable {
    /// Trust completed and the canary answered. Nothing is wrong.
    case healthy = "HEALTHY"
    /// The glasses answered, the canary or their own credential, and did not accept ours. They no longer know this key.
    case evicted = "EVICTED"
    /// Nothing answered. This says nothing about the key, because nothing was asked.
    case linkDown = "LINK_DOWN"
    /// Trust reported success and the canary said nothing.
    case unknown = "UNKNOWN"
}

/// The verdict from trust, the canary and the glasses' own credential.
public func diagnose(trustOk: Bool, canaryAnswered: Bool, credentialReceived: Bool) -> Diagnosis {
    if !canaryAnswered {
        // Glasses that refuse the key also withhold their EndLinkSetup, so the canary is never asked. Their own
        // credential arriving is the answer then: identity is working, and ours is what it turned down.
        if !trustOk && credentialReceived { return .evicted }
        // Nothing below identity is working, so nothing can be concluded about the key.
        return !trustOk ? .linkDown : .unknown
    }
    return trustOk ? .healthy : .evicted
}

/// The recorded state of a bundle, explicit rather than inferred.
public enum BundleState {
    public static let UNVERIFIED = "unverified"
    public static let VERIFIED = "verified"
    public static let EVICTED = "evicted"
}

/// The bundle's recorded state after a check.
public func stateAfter(_ previousState: String, _ diagnosis: Diagnosis) -> String {
    switch diagnosis {
    case .healthy: return BundleState.VERIFIED
    case .evicted: return BundleState.EVICTED
    default: return previousState
    }
}

/// What the app knows about one identity.
public struct IdentityBundle: Equatable, CustomStringConvertible {
    /// The owner key, PEM encoded.
    public var privateKeyPem: [UInt8]
    public var glassesAddress: String
    public var serial: String
    public var createdAt: String
    /// How this pair was set up: `change-owner` or `band`.
    public var provenance: String
    public var state: String
    /// The glasses' key as Meta's final receipt names it, 64 raw bytes; nil for pairs set up before Visor kept it.
    public var devicePublicKey: [UInt8]?

    public init(privateKeyPem: [UInt8], glassesAddress: String, serial: String, createdAt: String,
                provenance: String, state: String, devicePublicKey: [UInt8]? = nil) {
        self.privateKeyPem = privateKeyPem; self.glassesAddress = glassesAddress; self.serial = serial
        self.createdAt = createdAt; self.provenance = provenance; self.state = state; self.devicePublicKey = devicePublicKey
    }

    /// Deliberately says nothing about the key.
    public var description: String {
        "IdentityBundle(serial=\(serial), address=\(glassesAddress), state=\(state), provenance=\(provenance), key=\(privateKeyPem.count)B)"
    }
}

/// Where bundles live: the calls core/connection makes. The sealed file store is core/identity's, ported later.
public protocol IdentityStore: AnyObject {
    func load(_ serial: String) throws -> IdentityBundle?
    /// The pair last chosen, else the newest set up.
    func chosen() throws -> IdentityBundle?
    /// The serial last chosen.
    func currentSerial() throws -> String?
    func choose(_ serial: String) throws
    /// Change the bundle for [serial] in place; false when it is gone or unchanged.
    @discardableResult func update(_ serial: String, _ change: (IdentityBundle) -> IdentityBundle) throws -> Bool
}
