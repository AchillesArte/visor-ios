import SwiftUI
import AVFoundation
import CoreImage
import VisorCore

@MainActor
final class GlassesLivePreview: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var message = "Stopped"
    @Published private(set) var receivedFormat = ""
    @Published private(set) var attached = false
    @Published var quality: MediaStreamQuality.Quality = .high
    @Published var bitrate = 2_000_000
    @Published var frameRate = 30
    @Published var autoQuality = false

    @Published var route = PreviewRoute(rawValue: UserDefaults.standard.string(forKey: "previewRoute") ?? "") ?? .bluetooth {
        didSet { UserDefaults.standard.set(route.rawValue, forKey: "previewRoute") }
    }
    @Published var network = PersonalNetwork.saved() ?? PersonalNetwork()
    @Published private(set) var joining: MediaWifi.Credentials?
    @Published private(set) var hotspotAddress: String?
    @Published private(set) var settingsMessage = ""
    /// Every step of the current start, with seconds since Start. Shown under the preview and written to the capture log.
    @Published private(set) var trail: [String] = []
    var diagnostics: ((String) -> Void)?
    private var startedAt = Date()
    private var manual: ManualHotspot?

    init() {
        if let dropped = PersonalNetwork.importDropped() {
            network = dropped
            route = .personal
            UserDefaults.standard.set(PreviewRoute.personal.rawValue, forKey: "previewRoute")
            settingsMessage = "Imported “\(dropped.name)” from the PC. Live view now uses this iPhone’s hotspot."
        } else if UserDefaults.standard.string(forKey: "previewRoute") == nil, network.valid {
            route = .personal
        }
    }

    func joined() { manual?.confirmed = true }

    @discardableResult func saveNetwork() -> Bool {
        guard network.valid else {
            settingsMessage = "Enter a hotspot name (1–32 bytes) and an 8–63 character ASCII password."
            return false
        }
        do { try network.save(); settingsMessage = "Saved on this iPhone."; return true }
        catch { settingsMessage = "Could not save the hotspot in Keychain."; return false }
    }

    fileprivate let display = PreviewDecoder()
    var framesShown: Int { display.enqueued }
    var decoderFailures: Int { display.decoderFailures }
    var firstFrameAt: Date? { display.firstFrameAt }
    var sessionStartedAt: Date? { startedAt }
    func snapshot() -> (jpeg: Data, size: String, luma: Double)? { display.snapshot() }
    lazy var receiver = MediaStreamReceiver(onEvent: { [weak self] event in
        switch event {
        case .video: break
        case let .control(message) where message.info.messageType == MediaStreamProto.MessageType.codecConfigurationUpdateRequest.rawValue: break
        default: return
        }
        // DataX emits complete access units in order. Preserve that order on the display thread.
        DispatchQueue.main.async {
            guard let self, self.active, !self.stopping else { return }
            self.display.consume(event)
        }
    })

    private var platform: VisorMediaLivePlatform?
    private var session: MediaLiveStream?
    private var stopping = false

    func attach(_ conn: GlassesConnection, store: any IdentityStore, hosts: any SessionHostFactory) {
        let adapter = ManualHotspot(hosts: hosts) { [weak self] in self?.joining = $0 }
        manual = adapter
        platform = VisorMediaLivePlatform(connection: conn, receiver: receiver, store: store, hosts: hosts,
                                          softAP: adapter, wifiOn: { true }, wifiDirectAllowed: { true },
                                          makeGroup: { [weak self] in
            let network = self?.network ?? PersonalNetwork()
            let credentials = MediaWifi.Credentials(ssid: network.name, passphrase: network.password)
            return MediaWifiGroup(platform: ExistingNetworkGroup(credentials), delay: { _ in })
        })
        attached = true
    }

    func detach() {
        platform = nil
        attached = false
    }

    /// The route of the running session. A Wi-Fi failure falls back to Bluetooth without changing the saved route.
    private(set) var current: PreviewRoute = .bluetooth

    func start(fallback: Bool = false) {
        guard session == nil, let platform else { return }
        guard platform.bluetoothReady else { message = "Connect the glasses first."; return }
        current = fallback ? .bluetooth : route
        if current == .personal {
            guard saveNetwork() else { message = settingsMessage; return }
            hotspotAddress = PersonalNetwork.localAddress
            LocalLinkProbe.primePermission { [weak self] t in DispatchQueue.main.async { self?.diagnostics?(t) } }
        }
        display.reset()
        let stream = MediaLiveStream(platform: platform, receiver: receiver, now: {
            Int64(Date().timeIntervalSince1970 * 1_000)
        })
        session = stream
        active = true
        trail = []
        startedAt = Date()
        message = current == .personal ? "Asking the glasses to join “\(network.name)”…" : "Starting the glasses camera…"
        note("Start: route \(current.rawValue), \(quality), \(bitrate / 1000) kbps, \(frameRate) fps"
             + (hotspotAddress.map { ", this iPhone's hotspot address \($0)" } ?? ", no hotspot address found on this iPhone"))
        _ = stream.notes.observe { [weak self, weak stream] text in
            Task { @MainActor in
                guard let self, let stream, self.session === stream else { return }
                self.note(text)
                if self.current != .bluetooth, text.hasPrefix("The glasses could not join") {
                    await self.fallBack("The glasses could not join the hotspot")
                    return
                }
                if text.hasPrefix("Join reply"), self.current == .personal, let mine = self.hotspotAddress,
                   let theirs = text.components(separatedBy: "address ").last?.components(separatedBy: ",").first,
                   !Self.sameSubnet(mine, theirs) {
                    self.note("Warning: the glasses reported \(theirs), which is not on this iPhone's hotspot (\(mine)). They may still be on another Wi-Fi network.")
                }
            }
        }
        display.needKeyframe = { [weak stream] in stream?.requestKeyframe() }
        receivedFormat = ""
        display.reportFormat = { [weak self] info in self?.receivedFormat = info }
        display.problem = { [weak self] problem in self?.message = problem }
        _ = stream.statuses.observe { [weak self, weak stream] status in
            Task { @MainActor in
                guard let self, let stream, self.session === stream, !self.stopping else { return }
                self.note("Phase: \(status.phase)" + (status.problem.map { " (\($0.rawValue))" } ?? ""))
                switch status.phase {
                case .glasses: self.message = "The glasses joined. Opening the video link…"
                case .camera: self.message = "Starting the glasses camera…"
                case .failed:
                    let problem = status.problem == .notServed && self.current == .bluetooth
                        ? "The glasses refused Bluetooth video. Start Live AI on the glasses, then try again."
                        : Self.explain(status.problem, trail: self.trail)
                    if self.current != .bluetooth, status.problem != .inCase, status.problem != .notConnected {
                        await self.fallBack(problem)
                        return
                    }
                    await self.stop()
                    self.message = problem
                case .running: self.message = "Receiving video"
                case .restarting: self.message = "Reconnecting to the camera…"
                default: break
                }
            }
        }
        stream.start(.init(mode: .camera, route: current.streamRoute, quality: quality, bitrate: bitrate,
                           frameRate: frameRate, autoQuality: autoQuality))
    }

    /// Wi-Fi failed: keep the user's route setting, but show video over Bluetooth now.
    private func fallBack(_ why: String) async {
        guard session != nil, !stopping else { return }
        note("Falling back to Bluetooth: \(why)")
        let kept = trail
        await stop()
        // Stopping the Wi-Fi session starts the Bluetooth reconnect; it is not instant. Wait for it.
        message = "Wi-Fi failed. Reconnecting Bluetooth…"
        for _ in 0..<40 where platform?.bluetoothReady != true {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        note("Bluetooth " + (platform?.bluetoothReady == true ? "back" : "still not ready after 20 s"))
        start(fallback: true)
        trail = kept + trail
        message = "Wi-Fi unavailable, so using Bluetooth. " + message
    }

    private func note(_ text: String) {
        let line = String(format: "%5.1fs ", Date().timeIntervalSince(startedAt)) + text
        trail.append(line)
        if trail.count > 60 { trail.removeFirst(trail.count - 60) }
        diagnostics?("live: " + text)
    }

    static func sameSubnet(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: "."), y = b.split(separator: ".")
        return x.count == 4 && y.count == 4 && Array(x.prefix(3)) == Array(y.prefix(3))
    }

    static func explain(_ problem: MediaLiveProblem?, trail: [String]) -> String {
        switch problem {
        case .joinFailed?: return "The glasses could not join the hotspot. Keep Settings › Personal Hotspot open with Allow Others to Join on, then try again."
        case .sessionFailed?:
            if trail.contains(where: { $0.contains("not on this iPhone's hotspot") }) {
                return "The glasses are on a different Wi-Fi network from this iPhone's hotspot, so the video link could not open."
            }
            return "The glasses joined, but the video link did not open. Check Settings › Privacy › Local Network › Visor is on, then try again."
        case .noVideo?: return "The camera started but sent no video."
        default: return "Stream failed: " + (problem?.rawValue ?? "unknown reason")
        }
    }

    func stop() async {
        guard let stream = session else { return }
        stopping = true
        stream.stop()
        await stream.waitForStop()
        guard self.session === stream else { return }
        session = nil
        active = false
        stopping = false
        message = "Stopped"
        receivedFormat = ""
        display.reset()
    }
}

@MainActor
fileprivate final class PreviewDecoder {
    let layer = AVSampleBufferDisplayLayer()
    var needKeyframe: (() -> Void)?
    var problem: ((String) -> Void)?
    var reportFormat: ((String) -> Void)?
    private var codec: MediaVideoCodec?
    private var parameterSets = [Int: [UInt8]]()
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    /// Proof that pictures reach the screen: samples handed to the display layer, and when the first one arrived.
    private(set) var enqueued = 0
    private(set) var decoderFailures = 0
    private(set) var firstFrameAt: Date?

    init() { layer.videoGravity = .resizeAspect }

    /// The frame the layer is showing now, as JPEG, with its size and mean brightness (0-255).
    func snapshot() -> (jpeg: Data, size: String, luma: Double)? {
        guard #available(iOS 18.0, *), let buffer = layer.sampleBufferRenderer.copyDisplayedPixelBuffer() else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        let context = CIContext()
        let mean = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(mean, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let luma = 0.299 * Double(pixel[0]) + 0.587 * Double(pixel[1]) + 0.114 * Double(pixel[2])
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = context.jpegRepresentation(of: image, colorSpace: space, options: [:]) else { return nil }
        return (jpeg, "\(Int(image.extent.width))x\(Int(image.extent.height))", luma)
    }

    func reset() {
        enqueued = 0
        decoderFailures = 0
        firstFrameAt = nil
        layer.flushAndRemoveImage()
        codec = nil
        format = nil
        parameterSets.removeAll()
        waitingForKeyframe = true
    }

    func consume(_ event: MediaReceiveEvent) {
        switch event {
        case let .control(message):
            guard message.info.messageType == MediaStreamProto.MessageType.codecConfigurationUpdateRequest.rawValue,
                  let fields = try? Wire.parse(message.payload), fields.varint(2) != 1 else { return }
            let config = fields.bytes(3)
            if let next = MediaVideoCodec.detect(config) { _ = updateFormat(mediaAnnexBUnits(config), next) }
        case let .video(_, pts, bytes, _, detected):
            let units = mediaAnnexBUnits(bytes)
            let next = codec ?? detected
            guard let format = updateFormat(units, next) else {
                needKeyframe?()
                return
            }
            if layer.status == .failed {
                decoderFailures += 1
                problem?("The video decoder lost the frame sequence. Waiting for a keyframe.")
                layer.flush()
                waitingForKeyframe = true
            }
            guard layer.isReadyForMoreMediaData else { waitingForKeyframe = true; return }
            if waitingForKeyframe && !next.isKeyFrame(bytes) { needKeyframe?(); return }
            // avc1/hvc1 carry parameter sets in the format description. The sample
            // contains the remaining access-unit NALs with four-byte length prefixes.
            var payload = [UInt8]()
            payload.reserveCapacity(bytes.count)
            for unit in units where !next.isParameterSet(unit) {
                var length = UInt32(unit.count).bigEndian
                withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }
                payload.append(contentsOf: unit)
            }
            guard let sample = Self.sample(payload, pts: pts, format: format) else { return }
            layer.enqueue(sample)
            enqueued += 1
            if firstFrameAt == nil { firstFrameAt = Date() }
            waitingForKeyframe = false
        default: break
        }
    }

    private func updateFormat(_ units: [[UInt8]], _ next: MediaVideoCodec) -> CMVideoFormatDescription? {
        if codec != next { reset(); codec = next }
        for unit in units where next.isParameterSet(unit) {
            let key = Int(next == .hevc ? (unit[0] >> 1) & 63 : unit[0] & 31)
            if parameterSets[key] != unit {
                parameterSets[key] = unit
                format = nil
                waitingForKeyframe = true
            }
        }
        if let format { return format }
        let required = next == .hevc ? [32, 33, 34] : [7, 8]
        let buffers = required.compactMap { parameterSets[$0].map { Data($0) as NSData } }
        guard buffers.count == required.count else { return nil }
        let status = withExtendedLifetime(buffers) {
            let pointers = buffers.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            let lengths = buffers.map { $0.length }
            if next == .hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                    parameterSetSizes: lengths, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: lengths, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else {
            problem?("The camera sent a video format the decoder could not open (code " + String(status) + ").")
            return nil
        }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        reportFormat?("\(size.width) ? \(size.height) ? " + (next == .hevc ? "HEVC" : "H.264"))
        return format
    }

    private static func sample(_ bytes: [UInt8], pts: Int64, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard !bytes.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
            flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: raw.count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: pts, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = bytes.count
        var output: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                sampleBufferOut: &output) == noErr, let output,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(output, createIfNecessary: true) else { return nil }
        let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return output
    }
}

private final class VideoSurface: UIView {
    var display: AVSampleBufferDisplayLayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let display { layer.addSublayer(display); setNeedsLayout() }
        }
    }
    override func layoutSubviews() { super.layoutSubviews(); display?.frame = bounds }
}

private struct LiveSurface: UIViewRepresentable {
    let display: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> VideoSurface {
        let view = VideoSurface()
        view.backgroundColor = .black
        view.display = display
        return view
    }
    func updateUIView(_ view: VideoSurface, context: Context) {}
}

@MainActor
struct LiveView: View {
    @ObservedObject var preview: GlassesLivePreview
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        Form {
            Section {
                LiveSurface(display: preview.display.layer)
                    .aspectRatio(9 / 16, contentMode: .fit)
                    .frame(maxHeight: 340, alignment: .center)
                    .accessibilityLabel("Glasses camera preview")
                Text(preview.message).font(.footnote)
                if !preview.trail.isEmpty {
                    DisclosureGroup("Steps (\(preview.trail.count))") {
                        ForEach(Array(preview.trail.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                if !preview.receivedFormat.isEmpty { LabeledContent("Received format", value: preview.receivedFormat) }
                if preview.active {
                    Button("Stop live view") { Task { await preview.stop() } }
                } else {
                    Button("Start live view") { preview.start() }.disabled(!preview.attached)
                }
            }
            HotspotFields(preview: preview)
            Section("Stream quality") {
                Toggle("Auto quality", isOn: $preview.autoQuality)
                Group {
                    Picker("Resolution", selection: $preview.quality) {
                        Text("Full HD · 1080 × 1920").tag(MediaStreamQuality.Quality.fullHD)
                        Text("High · 720 × 1280").tag(MediaStreamQuality.Quality.high)
                        Text("Medium · 504 × 896").tag(MediaStreamQuality.Quality.medium)
                        Text("Low · 432 × 768").tag(MediaStreamQuality.Quality.low)
                        Text("Very low · 360 × 640").tag(MediaStreamQuality.Quality.veryLow)
                    }
                    Stepper("Bitrate: " + String(format: "%.1f Mbps", Double(preview.bitrate) / 1_000_000),
                            value: $preview.bitrate, in: 500_000...6_000_000, step: 500_000)
                    Picker("Frame rate", selection: $preview.frameRate) {
                        ForEach([15, 24, 30], id: \.self) { rate in Text("\(rate) fps").tag(rate) }
                    }
                }
                .disabled(preview.autoQuality)
            }
            .disabled(preview.active)
        }
        .navigationTitle("Live view")
        .onDisappear { Task { await preview.stop() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && preview.joining == nil { Task { await preview.stop() } }
        }
    }
}
