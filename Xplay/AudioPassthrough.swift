import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// Plays the capture dongle's audio out of whatever output device the Mac is
/// currently using.
///
/// This runs in its own `AVCaptureSession`, deliberately separate from the one
/// carrying video. Two reasons:
///
/// - Every resolution or frame-rate change reconfigures the video session, and
///   `AVCaptureSession.commitConfiguration()` resets the device's format and
///   frame-duration lock. Audio living in that session meant attaching a
///   microphone could silently drop capture from 144 fps to 30.
/// - Conversely, audio must not stop while the video session is rebuilt for a
///   mode switch, a replug or a runtime-error recovery.
///
/// So picture quality and frame rate are unaffected by anything in here, and
/// the sound keeps playing across every video change.
final class AudioPassthrough {

    private let session = AVCaptureSession()
    private let preview = AVCaptureAudioPreviewOutput()
    private let levelOutput = AVCaptureAudioDataOutput()
    private let levelQueue = DispatchQueue(label: "streamview.audio.level")
    private let queue = DispatchQueue(label: "streamview.audio")

    private var input: AVCaptureDeviceInput?
    private let meter = Meter()

    /// Name of the device currently feeding the passthrough, `nil` when muted.
    private(set) var sourceName: String?

    init() {
        levelOutput.setSampleBufferDelegate(meter, queue: levelQueue)
    }

    // MARK: - Source selection

    /// The dongle's own audio interface, paired with its video interface by USB
    /// location ID.
    ///
    /// Matching on name alone is not safe. A dongle that re-enumerates leaves
    /// the old CoreAudio registration behind for a while, so two devices called
    /// "Elgato 4K X" exist at once — one live, one a corpse that fails to open
    /// (`isRunningSomewhere = 0`, and starting it returns `'what'`). Taking
    /// "the first device with a matching name" is then a coin flip between
    /// working audio and none at all.
    ///
    /// The location ID is the reliable link: video `uniqueID`
    /// `0x12000000fd9009c` is location `0x01200000` followed by vendor `0fd9`
    /// and product `009c`, and the live audio device's `uniqueID` is
    /// `AppleUSBAudioEngine:Elgato:Elgato 4K X:1200000:3`. Name matching stays
    /// as a fallback for dongles that do not embed it.
    static func pairedDevice(for video: AVCaptureDevice) -> AVCaptureDevice? {
        pairedDevices(for: video).first
    }

    /// Candidates in preference order. More than one can match: a dongle that
    /// re-enumerates leaves its previous registration behind, and that corpse
    /// still reports `isConnected`. Only trying to open it tells them apart,
    /// so `attach` walks this list until one actually starts.
    static func pairedDevices(for video: AVCaptureDevice) -> [AVCaptureDevice] {
        let candidates = audioDevices().filter {
            $0.uniqueID != "BuiltInMicrophoneDevice" && $0.isConnected
        }
        guard !candidates.isEmpty else { return [] }

        let location = usbLocation(ofVideoUniqueID: video.uniqueID)
        func rank(_ device: AVCaptureDevice) -> Int {
            if let location, device.uniqueID.contains(location) { return 0 }
            if device.localizedName == video.localizedName { return 1 }
            if device.localizedName.localizedCaseInsensitiveContains(video.localizedName)
                || video.localizedName.localizedCaseInsensitiveContains(device.localizedName) {
                return 2
            }
            return 3
        }
        return candidates
            .map { (device: $0, rank: rank($0)) }
            .filter { $0.rank < 3 }
            .sorted { $0.rank < $1.rank }
            .map(\.device)
    }

    /// `"0x12000000fd9009c"` -> `"1200000"`: everything above the trailing
    /// vendor/product pair, which is what the USB audio driver puts in its UID.
    private static func usbLocation(ofVideoUniqueID uniqueID: String) -> String? {
        var hex = uniqueID.lowercased()
        if hex.hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count > 8, hex.allSatisfy(\.isHexDigit) else { return nil }
        let location = String(hex.dropLast(8)).drop { $0 == "0" }
        return location.isEmpty ? nil : String(location)
    }

    private static func audioDevices() -> [AVCaptureDevice] {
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

    // MARK: - Lifecycle

    /// Starts (or re-points) the passthrough at the device paired with `video`.
    /// Returns the chosen device's name, or `nil` when the dongle has no audio
    /// interface or macOS has not granted microphone access.
    @discardableResult
    func start(pairedWith video: AVCaptureDevice) -> String? {
        let candidates = Self.pairedDevices(for: video)
        guard let first = candidates.first else {
            NSLog("Xplay: no audio interface paired with %@ — passthrough muted",
                  video.localizedName)
            stop()
            return nil
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            NSLog("Xplay: microphone access not granted — %@ audio muted",
                  first.localizedName)
            stop()
            return nil
        }
        sourceName = first.localizedName
        queue.async { [weak self] in self?.attach(firstWorkingOf: candidates) }
        return first.localizedName
    }

    func stop() {
        sourceName = nil
        meter.reset()
        queue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
            self.session.beginConfiguration()
            if let input = self.input, self.session.inputs.contains(where: { $0 === input }) {
                self.session.removeInput(input)
            }
            self.input = nil
            self.session.commitConfiguration()
        }
    }

    /// A device arrived or vanished: re-point at the paired interface if the one
    /// in use is gone, so replugging restores sound without touching video.
    func deviceListChanged(activeVideo: AVCaptureDevice?) {
        queue.async { [weak self] in
            guard let self else { return }
            let current = self.input?.device
            let stillThere = current.map { device in
                Self.audioDevices().contains { $0.uniqueID == device.uniqueID && $0.isConnected }
            } ?? false
            guard !stillThere, let video = activeVideo else { return }
            DispatchQueue.main.async { self.start(pairedWith: video) }
        }
    }

    /// Peak level of the last second, so "is there actually sound on the wire"
    /// is answerable without instrumenting anything.
    var isSilent: Bool { meter.peak() < 0.002 }

    // MARK: - Session

    /// `queue`. Tries each candidate in turn: a stale registration accepts
    /// `AVCaptureDeviceInput` but its stream never runs, so "did the session
    /// actually start" is the only reliable test of a live interface.
    private func attach(firstWorkingOf candidates: [AVCaptureDevice]) {
        if let existing = input, session.isRunning,
           candidates.first?.uniqueID == existing.device.uniqueID {
            return
        }
        for device in candidates {
            if attach(device) {
                DispatchQueue.main.async { self.sourceName = device.localizedName }
                return
            }
            NSLog("Xplay: %@ would not stream — trying the next interface",
                  device.uniqueID)
        }
        NSLog("Xplay: no audio interface could be opened — passthrough muted")
        DispatchQueue.main.async { self.sourceName = nil }
    }

    private func attach(_ device: AVCaptureDevice) -> Bool {
        session.beginConfiguration()
        if let existing = input, session.inputs.contains(where: { $0 === existing }) {
            session.removeInput(existing)
        }
        input = nil

        guard let deviceInput = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(deviceInput) else {
            session.commitConfiguration()
            NSLog("Xplay: could not open audio device %@", device.localizedName)
            return false
        }
        session.addInput(deviceInput)
        input = deviceInput

        if !session.outputs.contains(preview), session.canAddOutput(preview) {
            session.addOutput(preview)
        }
        if !session.outputs.contains(levelOutput), session.canAddOutput(levelOutput) {
            session.addOutput(levelOutput)
        }
        session.commitConfiguration()

        // nil output device means "follow the system's current output", so
        // switching to headphones or the monitor needs no work from us.
        preview.outputDeviceUniqueID = nil
        preview.volume = 1.0

        if !session.isRunning { session.startRunning() }
        guard session.isRunning else {
            NSLog("Xplay: audio session refused to start on %@", device.uniqueID)
            return false
        }
        NSLog("Xplay: audio passthrough from %@ [%@]",
              device.localizedName, device.uniqueID)
        return true
    }

    /// Tracks the peak sample of a rolling one-second window.
    private final class Meter: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        private struct State {
            var peak: Float = 0
            var previous: Float = 0
            var windowStart: CFAbsoluteTime = 0
        }
        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        func reset() { state.withLock { $0 = State() } }

        func peak() -> Float {
            state.withLock { max($0.peak, $0.previous) }
        }

        func captureOutput(_ output: AVCaptureOutput,
                           didOutput sampleBuffer: CMSampleBuffer,
                           from connection: AVCaptureConnection) {
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer),
                  CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                              totalLengthOut: &length,
                                              dataPointerOut: &pointer) == noErr,
                  let pointer, length >= 2 else { return }

            let peak: Float = pointer.withMemoryRebound(to: Int16.self,
                                                        capacity: length / 2) { samples in
                var high: Float = 0
                for i in 0..<(length / 2) {
                    let magnitude = abs(Float(samples[i])) / 32768
                    if magnitude > high { high = magnitude }
                }
                return high
            }

            let now = CFAbsoluteTimeGetCurrent()
            state.withLock { s in
                if now - s.windowStart >= 1 {
                    s.previous = s.peak
                    s.peak = 0
                    s.windowStart = now
                }
                if peak > s.peak { s.peak = peak }
            }
        }
    }
}
