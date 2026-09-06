import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// One selectable capture mode: a device format plus one of its frame rates.
struct CaptureMode: Identifiable, Hashable {
    let width: Int32
    let height: Int32
    let fps: Double
    let pixelFormat: OSType

    fileprivate let format: AVCaptureDevice.Format
    fileprivate let frameDuration: CMTime

    var id: String { "\(width)x\(height)@\(Int((fps * 1000).rounded()))" }
    var resolutionLabel: String { "\(width) × \(height)" }
    var rateLabel: String {
        fps == fps.rounded() ? "\(Int(fps)) fps" : String(format: "%.2f fps", fps)
    }
    var label: String { "\(resolutionLabel) @ \(rateLabel)" }

    /// 4:2:0 biplanar buffers reach the Metal shader untouched. Anything else
    /// (packed 4:2:2, say) has to be converted on the way out of the session,
    /// which measures ~10% of a CPU core at 2160p144 versus ~6% for native.
    var isBiplanar: Bool {
        pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    static func == (lhs: CaptureMode, rhs: CaptureMode) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Modes of one resolution, for a submenu.
struct CaptureModeGroup: Identifiable {
    let id: String
    let label: String
    let modes: [CaptureMode]
}

final class CaptureController: NSObject, ObservableObject {
    @Published private(set) var availableDevices: [AVCaptureDevice] = []
    @Published private(set) var currentDeviceID: String?
    @Published private(set) var isRunning = false
    @Published private(set) var permissionDenied = false

    /// Every resolution/rate the selected device offers, best first.
    @Published private(set) var availableModes: [CaptureMode] = []
    @Published private(set) var activeMode: CaptureMode?
    /// True while the mode is whatever the device offers as best, rather than
    /// a resolution/rate the user picked by hand.
    @Published private(set) var isAutoMode = true
    /// Name of the audio device currently feeding the passthrough, if any.
    @Published private(set) var audioSourceName: String?
    @Published private(set) var audioBlockedByPermission = false

    let session = AVCaptureSession()
    let frameQueue = FrameQueue()

    private let videoQueue = DispatchQueue(label: "streamview.video", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "streamview.session")
    /// Device enumeration only: it can block for a minute on wedged hardware.
    private let discoveryQueue = DispatchQueue(label: "streamview.discovery")
    private let videoOutput = AVCaptureVideoDataOutput()
    /// Audio runs in its own session so video quality and frame rate are never
    /// disturbed by attaching, detaching or re-pointing the sound.
    private let audio = AudioPassthrough()
    private var currentVideoInput: AVCaptureDeviceInput?

    /// Last device we ran successfully — restored automatically when it comes
    /// back after a replug. Main-thread only, like the `@Published` state.
    private var preferredDeviceID: String?
    /// Device handed to `select` whose session rebuild has not published yet.
    private var pendingSelectionID: String?
    /// `sessionQueue`: mode currently locked onto the device.
    private var appliedMode: CaptureMode?
    /// Main thread: one runtime-error rebuild in flight.
    private var recoveryScheduled = false

    private var didLogFirstFrame = false

    override init() {
        super.init()
        session.sessionPreset = .high
        installObservers()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Lifecycle

    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            configure()
        case .notDetermined:
            // macOS files every video-capture-class device — UVC HDMI dongles
            // included — under Camera, so this prompt is unavoidable.
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.configure() }
                    else { self?.permissionDenied = true }
                }
            }
        default:
            permissionDenied = true
        }
    }

    private func configure() {
        refreshDevices { [weak self] in self?.autoSelectIfIdle() }
    }

    // MARK: - Device discovery

    /// Enumeration runs off the main thread: a capture dongle whose USB video
    /// function has wedged makes `AVCaptureDevice.DiscoverySession` block
    /// indefinitely, and on the main thread that is a frozen window instead of
    /// the "waiting for capture device" state.
    ///
    /// Only external capture hardware is ever listed: the built-in camera is
    /// not something this app should be able to show, by accident or by menu.
    func refreshDevices(then completion: (() -> Void)? = nil) {
        discoveryQueue.async { [weak self] in
            let devices = Self.captureDevices()
            DispatchQueue.main.async {
                self?.availableDevices = devices
                completion?()
            }
        }
    }

    private static func captureDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = []
        if #available(macOS 14.0, *) {
            types.append(.external)
        } else {
            types.append(.externalUnknown)
        }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        ).devices
    }

    private func isExternal(_ device: AVCaptureDevice) -> Bool {
        if #available(macOS 14.0, *) {
            return device.deviceType == .external
        } else {
            return device.deviceType == .externalUnknown
        }
    }

    private func pickPreferredDevice() -> AVCaptureDevice? {
        if let preferredDeviceID,
           let remembered = availableDevices.first(where: { $0.uniqueID == preferredDeviceID }) {
            return remembered
        }
        let named = availableDevices.first { d in
            let n = d.localizedName
            return n.localizedCaseInsensitiveContains("UGREEN")
                || n.localizedCaseInsensitiveContains("capture")
                || n.localizedCaseInsensitiveContains("hdmi")
                || n.localizedCaseInsensitiveContains("ms2109")
                || n.localizedCaseInsensitiveContains("ms2130")
        }
        if let named { return named }
        return availableDevices.first
    }

    private func audioDevices() -> [AVCaptureDevice] {
        if #available(macOS 14.0, *) {
            return AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone, .external],
                mediaType: .audio,
                position: .unspecified
            ).devices
        } else {
            return AVCaptureDevice.DiscoverySession(
                deviceTypes: [.externalUnknown],
                mediaType: .audio,
                position: .unspecified
            ).devices
        }
    }

    // MARK: - Selection

    /// Main thread only: `pendingSelectionID` and the published state are
    /// main-confined, the session rebuild itself runs on `sessionQueue`.
    func select(device: AVCaptureDevice) {
        assert(Thread.isMainThread, "select(device:) must be called on the main thread")
        pendingSelectionID = device.uniqueID
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.frameQueue.flush()
            self.videoQueue.async { self.didLogFirstFrame = false }

            self.session.beginConfiguration()

            if let existing = self.currentVideoInput {
                self.remove(input: existing)
                self.currentVideoInput = nil
            }


            if !self.session.outputs.contains(self.videoOutput) {
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                self.videoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)
                if self.session.canAddOutput(self.videoOutput) {
                    self.session.addOutput(self.videoOutput)
                }
            }


            do {
                let vInput = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(vInput) {
                    self.session.addInput(vInput)
                    self.currentVideoInput = vInput
                }
            } catch {
                NSLog("StreamView: video input error %@", error.localizedDescription)
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.pendingSelectionID = nil }
                return
            }



            self.session.commitConfiguration()

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let mode = self.applyPreferredMode(on: device)

            let attached = self.currentVideoInput != nil
            DispatchQueue.main.async {
                self.pendingSelectionID = nil
                self.isRunning = attached
                self.currentDeviceID = attached ? device.uniqueID : nil
                if attached { self.preferredDeviceID = device.uniqueID }
                self.availableModes = mode.available
                self.activeMode = mode.active
                self.isAutoMode = mode.isAuto
                // Audio lives in its own session, so starting it cannot disturb
                // the format or frame-duration lock just applied above.
                if attached { self.startAudio(pairedWith: device) }
            }
        }
    }

    // MARK: - Resolution / frame rate

    /// Modes of one resolution, highest rate first, for the Quality submenus.
    var modeGroups: [CaptureModeGroup] {
        var order: [String] = []
        var byResolution: [String: [CaptureMode]] = [:]
        for mode in availableModes {
            let key = mode.resolutionLabel
            if byResolution[key] == nil { order.append(key) }
            byResolution[key, default: []].append(mode)
        }
        return order.map { key in
            CaptureModeGroup(id: key, label: key,
                             modes: (byResolution[key] ?? []).sorted { $0.fps > $1.fps })
        }
    }

    /// Picks the mode the user chose for this device, or the device's best.
    /// Runs on `sessionQueue`; returns what the published state should become.
    private func applyPreferredMode(on device: AVCaptureDevice)
        -> (available: [CaptureMode], active: CaptureMode?, isAuto: Bool) {
        let modes = Self.modes(for: device)
        let storedID = Self.storedModeID(for: device.uniqueID)
        let stored = storedID.flatMap { id in modes.first { $0.id == id } }
        guard let chosen = stored ?? modes.first else { return (modes, nil, true) }
        apply(chosen, to: device)
        return (modes, chosen, stored == nil)
    }

    /// Main thread. Persists the choice so a replug or relaunch keeps it.
    func select(mode: CaptureMode) {
        assert(Thread.isMainThread, "select(mode:) must be called on the main thread")
        guard let deviceID = currentDeviceID else { return }
        Self.storeModeID(mode.id, for: deviceID)
        activeMode = mode
        isAutoMode = false
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoInput?.device else { return }
            self.apply(mode, to: device)
        }
    }

    /// Main thread. Back to "whatever this device does best".
    func selectAutoMode() {
        assert(Thread.isMainThread, "selectAutoMode() must be called on the main thread")
        guard let deviceID = currentDeviceID else { return }
        Self.storeModeID(nil, for: deviceID)
        isAutoMode = true
        guard let best = availableModes.first else { return }
        activeMode = best
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoInput?.device else { return }
            self.apply(best, to: device)
        }
    }

    /// Every (resolution, rate) pair the device offers, largest and fastest
    /// first — that ordering is also the "auto" policy.
    private static func modes(for device: AVCaptureDevice) -> [CaptureMode] {
        var best: [String: CaptureMode] = [:]
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            for range in format.videoSupportedFrameRateRanges {
                let mode = CaptureMode(width: dims.width,
                                       height: dims.height,
                                       fps: range.maxFrameRate,
                                       pixelFormat: subtype,
                                       format: format,
                                       frameDuration: range.minFrameDuration)
                // Same resolution and rate offered twice: keep the 4:2:0 one so
                // the frames reach the shader without a pixel conversion.
                if let existing = best[mode.id], existing.isBiplanar, !mode.isBiplanar {
                    continue
                }
                best[mode.id] = mode
            }
        }
        return best.values.sorted { a, b in
            let areaA = Int(a.width) * Int(a.height)
            let areaB = Int(b.width) * Int(b.height)
            return areaA == areaB ? a.fps > b.fps : areaA > areaB
        }
    }

    /// `sessionQueue`. Switching format on a live session is what OBS does too;
    /// the session re-negotiates within a frame or two. Note the ordering: the
    /// output's pixel format is committed *before* the device lock, because
    /// `commitConfiguration()` throws the frame-duration lock away.
    private func apply(_ mode: CaptureMode, to device: AVCaptureDevice) {
        // Ask the session for the device's own layout when it is already 4:2:0.
        let delivered: OSType = mode.isBiplanar
            ? mode.pixelFormat
            : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        session.beginConfiguration()
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: delivered]
        session.commitConfiguration()

        appliedMode = mode
        guard lockFrameRate(mode, on: device) else { return }

        frameQueue.flush()
        videoQueue.async { self.didLogFirstFrame = false }
        NSLog("StreamView: mode %d×%d @ %.3f fps", mode.width, mode.height, mode.fps)
    }

    /// `sessionQueue`. `AVCaptureSession.commitConfiguration()` resets the
    /// device's format and frame duration to its defaults — 30 fps on the
    /// Elgato — so every reconfiguration after the mode was applied (attaching
    /// the dongle's audio late, for instance) has to put the lock back.
    private func relockFrameRate() {
        guard let mode = appliedMode, let device = currentVideoInput?.device else { return }
        _ = lockFrameRate(mode, on: device)
    }

    private func lockFrameRate(_ mode: CaptureMode, on device: AVCaptureDevice) -> Bool {
        do {
            try device.lockForConfiguration()
        } catch {
            NSLog("StreamView: mode lock error %@", error.localizedDescription)
            return false
        }
        defer { device.unlockForConfiguration() }

        if device.activeFormat != mode.format { device.activeFormat = mode.format }

        // `setActiveVideoMinFrameDuration:` raises NSInvalidArgumentException —
        // an ObjC exception, not a Swift error, so it cannot be caught — when
        // the duration falls outside the *active* format's ranges. Check first.
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        let supported = ranges.contains {
            $0.minFrameDuration <= mode.frameDuration && mode.frameDuration <= $0.maxFrameDuration
        }
        guard let duration = supported
            ? mode.frameDuration
            : ranges.max(by: { $0.maxFrameRate < $1.maxFrameRate })?.minFrameDuration
        else { return false }
        if !supported {
            NSLog("StreamView: %.3f fps unavailable on the active format, using %.3f",
                  mode.fps, 1.0 / CMTimeGetSeconds(duration))
        }
        // The device's own CMTime, never a hand-built CMTime(1, 60) — the
        // MS2109 rejects that, its clock is really 60.00024 Hz.
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        return true
    }

    private static let modeDefaultsKey = "XplayCaptureMode"

    private static func storedModeID(for deviceID: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: modeDefaultsKey) as? [String: String])?[deviceID]
    }

    private static func storeModeID(_ id: String?, for deviceID: String) {
        var map = (UserDefaults.standard.dictionary(forKey: modeDefaultsKey) as? [String: String]) ?? [:]
        if let id { map[deviceID] = id } else { map.removeValue(forKey: deviceID) }
        UserDefaults.standard.set(map, forKey: modeDefaultsKey)
    }

    // MARK: - Audio

    /// Main thread. Starts the passthrough for the dongle paired with `device`,
    /// asking for microphone access only once we know there is an audio
    /// interface to play — asking at launch is what made the prompt look
    /// gratuitous.
    private func startAudio(pairedWith device: AVCaptureDevice) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        audioBlockedByPermission = (status == .denied || status == .restricted)

        if status == .notDetermined, AudioPassthrough.pairedDevice(for: device) != nil {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.audioBlockedByPermission = !granted
                    guard granted, let active = self.currentVideoInput?.device else { return }
                    self.audioSourceName = self.audio.start(pairedWith: active)
                }
            }
            return
        }
        audioSourceName = audio.start(pairedWith: device)
    }

    /// One line for the Quality menu: which device is playing, and whether
    /// anything is actually arriving on it.
    var audioStatusText: String {
        if audioBlockedByPermission {
            return "Audio: blocked — allow Microphone in System Settings"
        }
        guard let name = audioSourceName else {
            return "Audio: no interface on this capture device"
        }
        return audio.isSilent ? "Audio: \(name) — receiving silence" : "Audio: \(name)"
    }

    // MARK: - Hot-plug / recovery

    private func installObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(deviceWasConnected(_:)),
                       name: AVCaptureDevice.wasConnectedNotification, object: nil)
        nc.addObserver(self, selector: #selector(deviceWasDisconnected(_:)),
                       name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        nc.addObserver(self, selector: #selector(sessionRuntimeError(_:)),
                       name: .AVCaptureSessionRuntimeError, object: session)
    }

    @objc private func deviceWasConnected(_ note: Notification) {
        guard let device = note.object as? AVCaptureDevice else { return }
        NSLog("StreamView: connected %@", device.localizedName)
        onMain {
            if device.hasMediaType(.audio) {
                // The audio interface can enumerate after the video one, and a
                // replug leaves the previous registration behind for a while.
                self.audio.deviceListChanged(activeVideo: self.currentVideoInput?.device)
                self.audioSourceName = self.audio.sourceName
            }
            self.refreshDevices { self.autoSelectIfIdle() }
        }
    }

    @objc private func deviceWasDisconnected(_ note: Notification) {
        guard let device = note.object as? AVCaptureDevice else { return }
        NSLog("StreamView: disconnected %@", device.localizedName)
        let goneID = device.uniqueID
        onMain {
            guard goneID == self.currentDeviceID else {
                self.audio.deviceListChanged(activeVideo: self.currentVideoInput?.device)
                self.audioSourceName = self.audio.sourceName
                self.refreshDevices()
                return
            }
            // Frames have stopped for good: drop to the waiting/picker UI
            // instead of freezing on the last delivered frame forever.
            self.teardown(reason: "active device unplugged") {
                self.refreshDevices { self.autoSelectIfIdle() }
            }
        }
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        NSLog("StreamView: session runtime error %@",
              error?.localizedDescription ?? "unknown")
        onMain {
            guard !self.recoveryScheduled else { return }
            self.recoveryScheduled = true
            self.teardown(reason: "runtime error") {
                // One deferred retry: both a mediaserverd reset and a dongle
                // re-enumeration need a moment before inputs can be rebuilt.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.recoveryScheduled = false
                    self.refreshDevices { self.autoSelectIfIdle() }
                }
            }
        }
    }

    /// Starts the remembered/auto-detected device when nothing is playing.
    /// Never steals a session the user picked explicitly.
    private func autoSelectIfIdle() {
        guard currentDeviceID == nil, pendingSelectionID == nil,
              let device = pickPreferredDevice() else { return }
        select(device: device)
    }

    private func teardown(reason: String, then completion: (() -> Void)? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            NSLog("StreamView: teardown — %@", reason)
            self.session.beginConfiguration()
            if let video = self.currentVideoInput { self.remove(input: video) }
            self.currentVideoInput = nil
            self.session.commitConfiguration()
            if self.session.isRunning { self.session.stopRunning() }
            self.frameQueue.flush()
            DispatchQueue.main.async {
                self.pendingSelectionID = nil
                self.isRunning = false
                self.currentDeviceID = nil
                self.audio.stop()
                self.audioSourceName = nil
                self.activeMode = nil
                completion?()
            }
        }
    }

    /// AVFoundation drops inputs itself when their device vanishes, so an input
    /// we still reference may already be gone from `session.inputs`.
    private func remove(input: AVCaptureInput) {
        if session.inputs.contains(where: { $0 === input }) {
            session.removeInput(input)
        }
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension CaptureController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsHostUnits = CMClockConvertHostTimeToSystemUnits(pts)

        if !didLogFirstFrame {
            didLogFirstFrame = true
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let pf = CVPixelBufferGetPixelFormatType(pb)
            // The shader decodes BT.709 only. Anything else (a console switched
            // to HDR sends BT.2020 with a PQ curve) would render with the wrong
            // matrix, so name what actually arrived instead of guessing later.
            func tag(_ key: CFString) -> String {
                (CVBufferCopyAttachment(pb, key, nil) as? String) ?? "unset"
            }
            let primaries = tag(kCVImageBufferColorPrimariesKey)
            let matrix = tag(kCVImageBufferYCbCrMatrixKey)
            let transfer = tag(kCVImageBufferTransferFunctionKey)
            NSLog("StreamView: first frame %dx%d fmt=%@ primaries=%@ matrix=%@ transfer=%@",
                  w, h, Self.fourCCName(pf), primaries, matrix, transfer)
        }

        frameQueue.push(QueuedFrame(pixelBuffer: pb, ptsHostTime: ptsHostUnits))
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        NSLog("StreamView: captureOutput dropped a frame")
    }

    private static func fourCCName(_ code: OSType) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xff),
            UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff),
            UInt8(code & 0xff)
        ]
        if let s = String(bytes: bytes, encoding: .ascii), s.allSatisfy({ $0.isASCII && !$0.isNewline }) {
            return s
        }
        return String(format: "0x%08x", code)
    }
}
