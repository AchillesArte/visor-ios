/// svc151, cam_control: rules for the Display's context awareness manager. Ported from core/protocol/CamControl.kt.
public enum CamControl {
    public static let SERVICE = 151
    public static let OVERRIDE_RULE = 1

    public static let SCOPE_DISCONNECTED = 1
    public static let SCOPE_LOW = 2
    public static let SCOPE_RELAY = 5

    public static let FAMILY_SMART_GLASSES = 1
    public static let FAMILY_AR_GLASSES = 2
    private static let FAMILY_INPUT: Int64 = 6

    /// CamOverrideRule {1 these glasses, on body; 2 the input device with key hint `peerHint`; 3 scope}.
    public static func bandRule(peerHint: [UInt8], scope: Int = SCOPE_LOW, onBody: Bool = true,
                                glassesFamily: Int = FAMILY_SMART_GLASSES) throws -> [UInt8] {
        let glasses = try family(Int64(Int32(truncatingIfNeeded: glassesFamily))) + (onBody ? try Wire.fieldVarint(6, 1) : [])
        let band = try family(FAMILY_INPUT) + Wire.fieldBytes(8, peerHint)
        return try Wire.fieldBytes(1, glasses) + Wire.fieldBytes(2, band)
            + Wire.fieldVarint(3, Int64(Int32(truncatingIfNeeded: scope)))
    }

    // DeviceMatch field 1, a packed repeated enum.
    private static func family(_ value: Int64) throws -> [UInt8] { try Wire.fieldBytes(1, Wire.encodeVarint(value)) }
}
