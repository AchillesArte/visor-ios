import Foundation
#if os(Windows)
import WinSDK
import CVisorBluetooth
#endif

/// The service class UUID the glasses publish in SDP, SDP attribute 0x0001. SDP maps it to RFCOMM channel 7.
public let META_RFCOMM_SERVICE_UUID = Foundation.UUID(uuidString: "8b0d2687-42a4-44cb-9436-fba3b9b96de2")!

/// A byte stream that can be shut, ending any read waiting on it (Kotlin BluetoothSocket).
public protocol ClosableByteStream: ByteStream {
    func close()
}

/// What the RFCOMM transport needs from the platform's Bluetooth stack. Windows: WindowsBluetoothRadio.
/// Kotlin calls these on the Android BluetoothAdapter / BluetoothDevice / BluetoothSocket.
public protocol BluetoothRadio: AnyObject {
    /// Kotlin: getSystemService(BluetoothManager)?.adapter != null.
    func hasAdapter() -> Bool
    /// Kotlin: adapter.isEnabled.
    func isEnabled() -> Bool
    /// Kotlin: device.bondState == BOND_BONDED. Throws RadioRefused for a refused permission.
    func isBonded(_ address: String) throws -> Bool
    /// Kotlin: adapter.cancelDiscovery(), errors ignored.
    func cancelDiscovery()
    /// Kotlin: createRfcommSocketToServiceRecord(uuid).connect(). Throws RadioRefused, or any other error for
    /// "did not answer" (Kotlin IOException).
    func openRfcomm(_ address: String, service: Foundation.UUID) throws -> ClosableByteStream
}

/// The platform refused a Bluetooth permission (Kotlin SecurityException).
public struct RadioRefused: Error { public init() {} }

/// The byte pipe under AirShield, over Bluetooth Classic RFCOMM. Ported from BluetoothRfcommTransport.kt.
public final class BluetoothRfcommTransport: Transport, @unchecked Sendable {
    private let address: String
    private let wireLog: WireLog?
    private let radio: BluetoothRadio
    private let lock = NSLock()
    private var socket: ClosableByteStream?
    private var stream: SduStream?
    /// Counts closes, so a connect that was in flight when one happened does not undo it.
    private var closes = 0

    public init(address: String, wireLog: WireLog? = nil, radio: BluetoothRadio) {
        self.address = address; self.wireLog = wireLog; self.radio = radio
    }

    #if os(Windows)
    public convenience init(address: String, wireLog: WireLog? = nil) {
        self.init(address: address, wireLog: wireLog, radio: WindowsBluetoothRadio())
    }
    #endif

    public func connect() async throws {
        let before = lock.withLock { closes }
        let (radio, address) = (self.radio, self.address)
        let opening: ClosableByteStream = try await withCheckedThrowingContinuation { c in
            Thread.detachNewThread { [self] in
                // Never leave the last socket open.
                shutSocket()
                do {
                    try resolve()
                    // Discovery and a connect attempt compete for the radio, and discovery wins.
                    radio.cancelDiscovery()
                    do {
                        c.resume(returning: try radio.openRfcomm(address, service: META_RFCOMM_SERVICE_UUID))
                    } catch is RadioRefused {
                        throw Self.permissionRefused()
                    } catch {
                        throw TransportConnectError(.noAnswer, "the glasses did not answer")
                    }
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
        let stale = lock.withLock { () -> Bool in
            if closes != before { return true }
            socket = opening
            stream = SduStream(opening, wireLog: wireLog)
            return false
        }
        if stale {
            opening.close()
            throw TransportClosedError("the link was closed while it was opening")
        }
    }

    public func send(_ frame: [UInt8]) async throws { try await open().send(frame) }
    public func receive() async throws -> [UInt8] { try await open().receive() }
    public func handshakeDone() { lock.withLock { stream?.encrypted = true } }

    public func close() {
        lock.withLock { closes += 1 }
        shutSocket()
    }

    private func shutSocket() {
        let s: ClosableByteStream? = lock.withLock { stream = nil; let s = socket; socket = nil; return s }
        s?.close()
    }

    private func open() throws -> SduStream {
        guard let s = lock.withLock({ stream }) else { throw TransportClosedError("not connected") }
        return s
    }

    /// Address, permission, radio and bond, checked before any radio call.
    private func resolve() throws {
        if !Self.checkBluetoothAddress(address) {
            throw TransportConnectError(.badAddress, "\(address) is not a Bluetooth address")
        }
        // Windows has no runtime Bluetooth permission; a refusal can only come back from the radio calls.
        if !radio.hasAdapter() {
            throw TransportConnectError(.bluetoothUnsupported, "this phone has no Bluetooth")
        }
        if !radio.isEnabled() {
            throw TransportConnectError(.bluetoothOff, "Bluetooth is off")
        }
        let bonded: Bool
        do { bonded = try radio.isBonded(address) } catch { throw Self.permissionRefused() }
        if !bonded {
            throw TransportConnectError(.notPaired, "these glasses are not paired with this phone yet")
        }
    }

    private static func permissionRefused() -> TransportConnectError {
        TransportConnectError(.permissionRefused, "Visor is not allowed to use Bluetooth yet")
    }

    /// Android's BluetoothAdapter.checkBluetoothAddress: "00:11:22:AA:BB:CC", upper-case hex only.
    public static func checkBluetoothAddress(_ address: String) -> Bool {
        let u = Array(address.utf16)
        if u.count != 17 { return false }
        for (i, c) in u.enumerated() {
            switch i % 3 {
            case 0, 1:
                if (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x46) { break }
                return false
            default:
                if c != 0x3A { return false }
            }
        }
        return true
    }

    /// "00:11:22:AA:BB:CC" -> 0x001122AABBCC (Windows BTH_ADDR). Only for a checked address.
    public static func addressValue(_ address: String) -> UInt64 {
        address.split(separator: ":").reduce(UInt64(0)) { ($0 << 8) | UInt64($1, radix: 16)! }
    }
}

#if os(Windows)
extension SocketStream: ClosableByteStream {}

/// Windows Classic Bluetooth: bthprops for the radio and the pairing list, Winsock AF_BTH for RFCOMM.
/// A missing radio reads as "off": with Bluetooth turned off in Settings Windows hides the radio altogether.
public final class WindowsBluetoothRadio: BluetoothRadio {
    public init() {}
    public func hasAdapter() -> Bool { true }
    public func isEnabled() -> Bool { visor_bt_radio_present() == 1 }
    public func isBonded(_ address: String) throws -> Bool {
        let r = visor_bt_is_paired(BluetoothRfcommTransport.addressValue(address))
        if r < 0 { throw RfcommError(code: -r) }
        return r == 1
    }
    public func cancelDiscovery() {}  // Windows runs no inquiry of its own here.
    public func openRfcomm(_ address: String, service: Foundation.UUID) throws -> ClosableByteStream {
        var err: Int32 = 0
        let u = service.uuid
        let bytes: [UInt8] = [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
        let s = bytes.withUnsafeBufferPointer { visor_bt_rfcomm_connect(BluetoothRfcommTransport.addressValue(address), $0.baseAddress, &err) }
        if s == UInt.max {
            if err == WSAEACCES { throw RadioRefused() }
            throw RfcommError(code: err)
        }
        return SocketStream(SOCKET(s))
    }
}

/// The GUID the RFCOMM connect hands Windows for [uuid], as Windows prints it.
func windowsGuidText(_ uuid: Foundation.UUID) -> String {
    let u = uuid.uuid
    let bytes: [UInt8] = [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
    var out = [CChar](repeating: 0, count: 40)
    bytes.withUnsafeBufferPointer { b in out.withUnsafeMutableBufferPointer { visor_bt_guid_text(b.baseAddress, $0.baseAddress) } }
    return String(cString: out)
}

/// A Win32/WSA error from the Windows Bluetooth calls.
public struct RfcommError: Error { public let code: Int32 }
#endif
