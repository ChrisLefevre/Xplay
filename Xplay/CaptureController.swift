import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

final class CaptureController: NSObject, ObservableObject {
    @Published private(set) var availableDevices: [AVCaptureDevice] = []
    @Published private(set) var currentDeviceID: String?
    @Published private(set) var isRunning = false {
        didSet { updateSleepPrevention() }
    }
    @Published private(set) var permissionDenied = false
    @Published private(set) var micDenied = false
    @Published var volume: Float = UserDefaults.standard.object(forKey: "volume") as? Float ?? 1.0 {
        didSet { applyVolume(); UserDefaults.standard.set(volume, forKey: "volume") }
    }
    @Published var isMuted: Bool = UserDefaults.standard.bool(forKey: "isMuted") {
        didSet { applyVolume(); UserDefaults.standard.set(isMuted, forKey: "isMuted") }
    }

    let session = AVCaptureSession()
    let frameQueue = FrameQueue()

    private let videoQueue = DispatchQueue(label: "streamview.video", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "streamview.session")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioPreview = AVCaptureAudioPreviewOutput()
    private var currentVideoInput: AVCaptureDeviceInput?
    private var currentAudioInput: AVCaptureDeviceInput?

    private var didLogFirstFrame = false
    private var sleepActivity: NSObjectProtocol?

    override init() {
        super.init()
        session.sessionPreset = .high
        applyVolume()

        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] note in
            if let device = note.object as? AVCaptureDevice { self?.deviceConnected(device) }
        }
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] note in
            if let device = note.object as? AVCaptureDevice { self?.deviceDisconnected(device) }
        }
    }

    // MARK: - Hot-plug

    private func deviceConnected(_ device: AVCaptureDevice) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        refreshDevices()
        if let id = currentDeviceID {
            // A dongle's audio device can appear after its video device; attach it if we have none.
            guard device.hasMediaType(.audio),
                  let current = availableDevices.first(where: { $0.uniqueID == id }),
                  Self.audio(device, matches: current) else { return }
            sessionQueue.async { [weak self] in
                guard let self, self.currentAudioInput == nil else { return }
                self.select(device: current)
            }
        } else if let preferred = pickPreferredDevice() {
            select(device: preferred)
        }
    }

    private func deviceDisconnected(_ device: AVCaptureDevice) {
        refreshDevices()
        availableDevices.removeAll { $0.uniqueID == device.uniqueID }
        guard device.uniqueID == currentDeviceID else { return }

        isRunning = false
        currentDeviceID = nil
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            if let v = self.currentVideoInput { self.session.removeInput(v); self.currentVideoInput = nil }
            if let a = self.currentAudioInput { self.session.removeInput(a); self.currentAudioInput = nil }
            self.session.commitConfiguration()
            self.frameQueue.flush()
        }
        if let preferred = pickPreferredDevice() {
            select(device: preferred)
        }
    }

    // MARK: - Display sleep

    /// A console is driven by a controller, so the Mac sees no input and would idle-sleep the display.
    private func updateSleepPrevention() {
        if isRunning, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .userInitiated],
                reason: "Displaying capture device")
        } else if !isRunning, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    // MARK: - Volume

    private func applyVolume() {
        audioPreview.volume = isMuted ? 0 : volume
    }

    func adjustVolume(by delta: Float) {
        volume = min(max(volume + delta, 0), 1)
        isMuted = false
    }

    // MARK: - Lifecycle

    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            requestMicThenConfigure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.requestMicThenConfigure() }
                    else { self?.permissionDenied = true }
                }
            }
        default:
            permissionDenied = true
        }
    }

    private func requestMicThenConfigure() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.micDenied = !granted
                    self?.configure()
                }
            }
        default:
            micDenied = status != .authorized
            configure()
        }
    }

    private func configure() {
        refreshDevices()
        if let preferred = pickPreferredDevice() {
            select(device: preferred)
        }
    }

    // MARK: - Device discovery

    func refreshDevices() {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) {
            types.append(.external)
        } else {
            types.append(.externalUnknown)
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        )
        availableDevices = discovery.devices
    }

    private func isExternal(_ device: AVCaptureDevice) -> Bool {
        if #available(macOS 14.0, *) {
            return device.deviceType == .external
        } else {
            return device.deviceType == .externalUnknown
        }
    }

    private func pickPreferredDevice() -> AVCaptureDevice? {
        let named = availableDevices.first { d in
            let n = d.localizedName
            return n.localizedCaseInsensitiveContains("UGREEN")
                || n.localizedCaseInsensitiveContains("capture")
                || n.localizedCaseInsensitiveContains("hdmi")
                || n.localizedCaseInsensitiveContains("ms2109")
                || n.localizedCaseInsensitiveContains("ms2130")
        }
        if let named { return named }
        return availableDevices.first(where: isExternal)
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

    func select(device: AVCaptureDevice) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.frameQueue.flush()
            self.videoQueue.async { self.didLogFirstFrame = false }

            self.session.beginConfiguration()

            if let existing = self.currentVideoInput {
                self.session.removeInput(existing)
                self.currentVideoInput = nil
            }
            if let existing = self.currentAudioInput {
                self.session.removeInput(existing)
                self.currentAudioInput = nil
            }

            if !self.session.outputs.contains(self.videoOutput) {
                // Prefer 420f (biplanar full-range) for zero-copy YUV on GPU.
                self.videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String:
                        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
                self.videoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)
                if self.session.canAddOutput(self.videoOutput) {
                    self.session.addOutput(self.videoOutput)
                }
            }
            if !self.session.outputs.contains(self.audioPreview),
               self.session.canAddOutput(self.audioPreview) {
                self.session.addOutput(self.audioPreview)
            }

            do {
                let vInput = try AVCaptureDeviceInput(device: device)
                guard self.session.canAddInput(vInput) else {
                    NSLog("StreamView: cannot add video input for %@", device.localizedName)
                    self.session.commitConfiguration()
                    self.markStopped()
                    return
                }
                self.session.addInput(vInput)
                self.currentVideoInput = vInput
            } catch {
                NSLog("StreamView: video input error %@", error.localizedDescription)
                self.session.commitConfiguration()
                self.markStopped()
                return
            }

            let audioMatch = self.audioDevices().first(where: { Self.audio($0, matches: device) })

            if let audio = audioMatch,
               let aInput = try? AVCaptureDeviceInput(device: audio),
               self.session.canAddInput(aInput) {
                self.session.addInput(aInput)
                self.currentAudioInput = aInput
            }

            self.session.commitConfiguration()

            if !self.session.isRunning {
                self.session.startRunning()
            }

            self.configureHighestFrameRate(on: device)

            DispatchQueue.main.async {
                self.isRunning = true
                self.currentDeviceID = device.uniqueID
            }
        }
    }

    private func markStopped() {
        DispatchQueue.main.async {
            self.isRunning = false
            self.currentDeviceID = nil
        }
    }

    private static func audio(_ audio: AVCaptureDevice, matches video: AVCaptureDevice) -> Bool {
        audio.localizedName == video.localizedName
            || audio.localizedName.localizedCaseInsensitiveContains(video.localizedName)
    }

    // MARK: - Format / frame rate lock

    private func configureHighestFrameRate(on device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            let targetWidth: Int32 = 1920
            let targetHeight: Int32 = 1080
            let targetFPS: Double = 60.0

            func supports(_ f: AVCaptureDevice.Format, fps: Double) -> Bool {
                f.videoSupportedFrameRateRanges.contains {
                    $0.maxFrameRate >= fps - 0.1 && $0.minFrameRate <= fps + 0.1
                }
            }

            let exact = device.formats.first { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return d.width == targetWidth && d.height == targetHeight && supports(f, fps: targetFPS)
            }

            let fallback: AVCaptureDevice.Format? = {
                let sixty = device.formats.filter { supports($0, fps: targetFPS) }
                let pool = sixty.isEmpty ? device.formats : sixty
                return pool.max { a, b in
                    let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                    let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                    return (Int(da.width) * Int(da.height)) < (Int(db.width) * Int(db.height))
                }
            }()

            guard let best = exact ?? fallback else { return }
            device.activeFormat = best

            let range = best.videoSupportedFrameRateRanges.first {
                $0.maxFrameRate >= targetFPS - 0.1 && $0.minFrameRate <= targetFPS + 0.1
            } ?? best.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate })

            if let range {
                // Use the device's own CMTime, not a hand-built one — see OBSAVCapture.m:506.
                device.activeVideoMinFrameDuration = range.minFrameDuration
                device.activeVideoMaxFrameDuration = range.minFrameDuration
            }

            let dims = CMVideoFormatDescriptionGetDimensions(best.formatDescription)
            let actualFPS = range.map { $0.maxFrameRate } ?? 0
            NSLog("StreamView: locked %dx%d @ %.3f fps (exact=%@)",
                  dims.width, dims.height, actualFPS, exact != nil ? "yes" : "no")
        } catch {
            NSLog("StreamView: device lock error %@", error.localizedDescription)
        }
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
            NSLog("StreamView: first frame %dx%d fmt=%@", w, h, Self.fourCCName(pf))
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
