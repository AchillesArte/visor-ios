#if canImport(CoreBluetooth) && !os(Windows)
import Foundation
import CoreBluetooth

/// The fallback iOS link: an LE L2CAP connection-oriented channel, as the Android app's BluetoothLeTransport opens it
/// (LeFirstTransport tries it before RFCOMM, "as the Meta app"). CoreBluetooth opens L2CAP channels to any LE
/// peripheral with no MFi or entitlement. The glasses advertise GATT service FD5F; their PSM is usually 0x80 and is
/// named by characteristic 05ACBE9F-... when it is not.
///
/// Order, as Kotlin: wait for the radio, find the glasses (already connected to iOS, else scan for FD5F), connect,
/// open the default PSM; if refused, read the PSM characteristic and open that one.
public final class L2capLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "visor.l2cap")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var step: CheckedContinuation<Void, Error>?
    /// Which armed step a timer belongs to, so a stale timer never ends a later step.
    private var stepId = 0
    private var channelWait: CheckedContinuation<CBL2CAPChannel, Error>?
    private var psmWait: CheckedContinuation<Int?, Never>?
    private let notes: (String) -> Void
    private let service = CBUUID(string: MetaLe.SERVICE_UUID)
    private let psmCharacteristic = CBUUID(string: MetaLe.PSM_CHARACTERISTIC_UUID)

    public init(notes: @escaping (String) -> Void = { _ in }) {
        self.notes = notes
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    /// A Transport for GlassesConnection over LE L2CAP.
    public static func transport(wireLog: WireLog? = nil, tap: RawByteTap? = nil,
                                 notes: @escaping (String) -> Void = { _ in }) -> OpenedStreamTransport {
        let link = L2capLink(notes: notes)
        return OpenedStreamTransport(name: "LE L2CAP", wireLog: wireLog, tap: tap) { try await link.open() }
    }

    public func open() async throws -> ClosableByteStream {
        try await waitPoweredOn()
        let p = try await findAndConnect()
        do {
            return try await openChannel(p, psm: MetaLe.DEFAULT_PSM)
        } catch let refused as TransportConnectError {
            notes("L2CAP psm \(MetaLe.DEFAULT_PSM) refused (\(refused.message)); reading the PSM over GATT")
            guard let psm = await readPsm(p), psm != MetaLe.DEFAULT_PSM else { throw refused }
            notes("opening L2CAP psm \(psm), as the glasses name it")
            return try await openChannel(p, psm: psm)
        }
    }

    // MARK: steps

    private func waitPoweredOn() async throws {
        switch central.state {
        case .poweredOn: return
        case .unauthorized: throw TransportConnectError(.permissionRefused, "Visor is not allowed to use Bluetooth yet")
        case .unsupported: throw TransportConnectError(.bluetoothUnsupported, "this phone has no Bluetooth LE")
        case .poweredOff: throw TransportConnectError(.bluetoothOff, "Bluetooth is off")
        default: break
        }
        // Armed on the delegate queue; if the state settled before arming, finish at once.
        try await withTimeout(5, "Bluetooth did not come on") { c in
            self.step = c
            if self.central.state != .unknown && self.central.state != .resetting { self.finishStep() }
        }
        try await waitPoweredOn()
    }

    private func findAndConnect() async throws -> CBPeripheral {
        // Bonded glasses held by iOS (the Meta AI app keeps them) are found without a scan; they do not advertise
        // openly once bonded.
        let held = central.retrieveConnectedPeripherals(withServices: [service])
        let p: CBPeripheral
        if let first = held.first {
            notes("glasses already connected to iOS: \(first.name ?? first.identifier.uuidString)")
            p = first
        } else {
            notes("scanning for service FD5F")
            p = try await scanOnce(seconds: 10)
        }
        peripheral = p
        p.delegate = self
        if p.state != .connected {
            central.connect(p, options: nil)
            try await withTimeout(10, "the glasses did not accept an LE connection in 10 s") { c in self.step = c }
        }
        return p
    }

    private var scanWait: CheckedContinuation<CBPeripheral, Error>?
    private func scanOnce(seconds: Double) async throws -> CBPeripheral {
        try await withCheckedThrowingContinuation { c in
            queue.async {
                self.scanWait = c
                self.central.scanForPeripherals(withServices: [self.service], options: nil)
                self.queue.asyncAfter(deadline: .now() + seconds) {
                    guard let w = self.scanWait else { return }
                    self.scanWait = nil
                    self.central.stopScan()
                    w.resume(throwing: TransportConnectError(.noAnswer, "no glasses advertising FD5F in \(Int(seconds)) s"))
                }
            }
        }
    }

    private func openChannel(_ p: CBPeripheral, psm: Int) async throws -> ClosableByteStream {
        notes("opening L2CAP psm \(psm)")
        let channel: CBL2CAPChannel = try await withCheckedThrowingContinuation { c in
            queue.async {
                self.channelWait = c
                self.stepId += 1
                let id = self.stepId
                p.openL2CAPChannel(CBL2CAPPSM(psm))
                self.queue.asyncAfter(deadline: .now() + 8) {
                    if id == self.stepId, let w = self.channelWait { self.channelWait = nil
                        w.resume(throwing: TransportConnectError(.noAnswer, "the glasses did not open L2CAP psm \(psm) in 8 s")) }
                }
            }
        }
        guard let input = channel.inputStream, let output = channel.outputStream else {
            throw TransportConnectError(.noAnswer, "L2CAP psm \(psm) opened without streams")
        }
        // The pair holds the channel, the peripheral and this link (and so the central manager) while it is open.
        return AppleStreamPair(input: input, output: output, owner: [channel, p, self] as NSArray)
    }

    private func readPsm(_ p: CBPeripheral) async -> Int? {
        await withCheckedContinuation { c in
            queue.async {
                self.psmWait = c
                p.discoverServices([self.service])
                self.queue.asyncAfter(deadline: .now() + 6) { if let w = self.psmWait { self.psmWait = nil; w.resume(returning: nil) } }
            }
        }
    }

    private func withTimeout(_ secs: Double, _ why: String, _ arm: @escaping (CheckedContinuation<Void, Error>) -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                arm(c)
                self.stepId += 1
                let id = self.stepId
                self.queue.asyncAfter(deadline: .now() + secs) {
                    if id == self.stepId, let w = self.step { self.step = nil; w.resume(throwing: TransportConnectError(.noAnswer, why)) }
                }
            }
        }
    }

    private func finishStep(_ error: Error? = nil) {
        guard let w = step else { return }
        step = nil
        if let error { w.resume(throwing: error) } else { w.resume() }
    }

    // MARK: CBCentralManagerDelegate (on `queue`)

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .unknown && central.state != .resetting { finishStep() }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if let w = scanWait { scanWait = nil; central.stopScan(); w.resume(returning: peripheral) }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) { finishStep() }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finishStep(TransportConnectError(.noAnswer, "LE connect failed: \(error.map { "\($0)" } ?? "unknown")"))
    }

    // MARK: CBPeripheralDelegate (on `queue`)

    public func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let w = channelWait else { return }
        channelWait = nil
        if let channel, error == nil { w.resume(returning: channel) }
        else { w.resume(throwing: TransportConnectError(.noAnswer, "L2CAP refused: \(error.map { "\($0)" } ?? "no channel")")) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = peripheral.services?.first(where: { $0.uuid == service }) else { return psmDone(nil) }
        peripheral.discoverCharacteristics([psmCharacteristic], for: s)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let ch = service.characteristics?.first(where: { $0.uuid == psmCharacteristic }) else { return psmDone(nil) }
        peripheral.readValue(for: ch)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == psmCharacteristic else { return }
        psmDone(error == nil ? characteristic.value.flatMap { MetaLe.parsePsm([UInt8]($0)) } : nil)
    }

    private func psmDone(_ psm: Int?) {
        if let w = psmWait { psmWait = nil; w.resume(returning: psm) }
    }
}
#endif
