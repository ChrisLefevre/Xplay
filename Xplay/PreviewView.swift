import SwiftUI
import AppKit
import Metal
import os.lock
import CoreVideo
import CoreMedia
import QuartzCore
import simd

/// How a 16:9 source is placed on a wider screen. Nothing can invent the
/// missing width — a 21:9 panel showing 16:9 leaves 440 px a side at 3440 —
/// so the only honest choices are to leave the gap, or crop the height away.
enum ScalingMode: String, CaseIterable {
    case fit, fill

    var label: String {
        switch self {
        case .fit: return "Fit — keeps geometry"
        case .fill: return "Fill width — crops 17%"
        }
    }
}

/// Bars filled with a blurred, dimmed extension of the picture's own edges.
/// Costs one extra set of taps on bar pixels only; the picture is untouched.
enum AmbientLevel: String, CaseIterable {
    case off, subtle, medium, strong

    var label: String {
        switch self {
        case .off: return "Off"
        case .subtle: return "Subtle"
        case .medium: return "Medium"
        case .strong: return "Strong"
        }
    }

    /// (intensity, vertical spread of the edge blur in content-uv units)
    var parameters: (intensity: Float, spread: Float) {
        switch self {
        case .off: return (0, 0)
        case .subtle: return (0.28, 0.030)
        case .medium: return (0.50, 0.045)
        case .strong: return (0.78, 0.060)
        }
    }
}

/// Purely cosmetic post-processing on the picture itself.
enum ScreenEffect: String, CaseIterable {
    case none, scanlines, crt, arcade, monochrome

    var label: String {
        switch self {
        case .none: return "None"
        case .scanlines: return "Scanlines"
        case .crt: return "CRT — curve, mask, glow"
        case .arcade: return "Arcade — aperture grille"
        case .monochrome: return "Green phosphor"
        }
    }

    /// (scanline depth, barrel curvature, vignette, shadow-mask strength,
    ///  scanline pitch in output pixels, phosphor glow, monochrome tint)
    var parameters: (scan: Float, curve: Float, vignette: Float, mask: Float,
                     pitch: Float, glow: Float, mono: Float) {
        switch self {
        case .none:       return (0, 0, 0, 0, 2, 0, 0)
        case .scanlines:  return (0.35, 0, 0.06, 0, 2, 0, 0)
        case .crt:        return (0.32, 0.10, 0.22, 0.22, 2, 0.18, 0)
        case .arcade:     return (0.45, 0.05, 0.34, 0.55, 3, 0.14, 0)
        case .monochrome: return (0.40, 0.08, 0.30, 0.15, 2, 0.22, 1)
        }
    }
}

/// Display-side preferences, persisted. Separate from `CaptureController`:
/// none of this touches the capture device, only how the frame is drawn, so
/// resolution and frame rate are unaffected by any of it.
final class DisplaySettings: ObservableObject {
    static let shared = DisplaySettings()

    @Published var scaling: ScalingMode {
        didSet { UserDefaults.standard.set(scaling.rawValue, forKey: "XplayScaling") }
    }
    @Published var ambient: AmbientLevel {
        didSet { UserDefaults.standard.set(ambient.rawValue, forKey: "XplayAmbient") }
    }
    @Published var effect: ScreenEffect {
        didSet { UserDefaults.standard.set(effect.rawValue, forKey: "XplayEffect") }
    }

    private init() {
        let defaults = UserDefaults.standard
        scaling = defaults.string(forKey: "XplayScaling")
            .flatMap(ScalingMode.init(rawValue:)) ?? .fit
        ambient = defaults.string(forKey: "XplayAmbient")
            .flatMap(AmbientLevel.init(rawValue:)) ?? .medium
        effect = defaults.string(forKey: "XplayEffect")
            .flatMap(ScreenEffect.init(rawValue:)) ?? ScreenEffect.none
    }

    /// Snapshot handed to the renderer; plain values, safe to read off-main.
    var snapshot: RenderStyle {
        RenderStyle(scaling: scaling, ambient: ambient, effect: effect,
                    brightness: PictureSettings.shared.brightness,
                    contrast: PictureSettings.shared.contrast)
    }
}

struct RenderStyle: Equatable {
    var scaling: ScalingMode = .fit
    var ambient: AmbientLevel = .medium
    var effect: ScreenEffect = .none
    var brightness: Float = 0
    var contrast: Float = 1
}

struct PreviewView: NSViewRepresentable {
    let controller: CaptureController
    @ObservedObject private var settings = DisplaySettings.shared
    @ObservedObject private var picture = PictureSettings.shared

    func makeNSView(context: Context) -> MetalPreviewNSView {
        let v = MetalPreviewNSView()
        v.attach(queue: controller.frameQueue)
        v.setStyle(settings.snapshot)
        return v
    }

    func updateNSView(_ nsView: MetalPreviewNSView, context: Context) {
        nsView.setStyle(settings.snapshot)
    }
}

final class MetalPreviewNSView: NSView {

    private var device: MTLDevice!
    private var commandQueue: MTLCommandQueue!
    private var textureCache: CVMetalTextureCache!
    private var bgraPipeline: MTLRenderPipelineState?
    private var yuvPipeline: MTLRenderPipelineState?
    private var ambientPipeline: MTLRenderPipelineState?

    /// The ambient glow is the whole frame shrunk to this, then blurred and
    /// blown back up — the same trick YouTube's ambient mode uses. Sampling
    /// the picture's edge column instead just smears its vertical detail into
    /// horizontal streaks, which reads as lines rather than glow.
    private static let ambientSize = MTLSize(width: 48, height: 27, depth: 1)
    private var ambientTexture: MTLTexture?

    private var displayLink: CVDisplayLink?
    private var currentDisplayID: CGDirectDisplayID = 0

    /// `drawableSize` and `nextDrawable()` are used on the display-link thread
    /// only — they are not safe to touch concurrently. AppKit publishes window
    /// geometry through this lock instead of writing the layer itself.
    /// `contentsScale` stays AppKit's: it maintains it for backing layers.
    private struct RenderTarget {
        let layer: CAMetalLayer
        let drawableSize: CGSize
    }
    private let pendingTarget = OSAllocatedUnfairLock<RenderTarget?>(initialState: nil)
    /// Set from the menu on the main thread, read by the render thread.
    private let style = OSAllocatedUnfairLock<RenderStyle>(initialState: RenderStyle())

    func setStyle(_ new: RenderStyle) {
        style.withLock { $0 = new }
    }

    // Display-link thread only.
    private var renderLayer: CAMetalLayer?
    private var halfFrameHostUnits: UInt64 = 0
    private var halfFramePeriod: Int64 = 0
    private var halfFrameTimeScale: Int32 = 0

    private weak var frameQueue: FrameQueue?
    private var lastStatsLog: CFAbsoluteTime = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        configureMetal()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        configureMetal()
    }

    deinit {
        if let link = displayLink {
            CVDisplayLinkStop(link)
            // The callback holds an unretained pointer to self: make sure a
            // late fire cannot reach a deallocated view.
            CVDisplayLinkSetOutputCallback(link, nil, nil)
        }
        NotificationCenter.default.removeObserver(self)
    }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.pixelFormat = .bgra8Unorm
        l.framebufferOnly = true
        l.isOpaque = true
        l.backgroundColor = CGColor.black
        l.maximumDrawableCount = 3
        // If the drawable ever lags the layer bounds by a frame (live resize),
        // scale it into place instead of smearing it out of shape.
        l.contentsGravity = .resizeAspect
        // The shader hands CoreAnimation BT.709-encoded R'G'B'. Without this,
        // CA assumes the values are already in the display's own profile and
        // passes them through unmanaged, so a wide-gamut monitor stretches
        // them: dark blues go violet and gradients band. Declaring the space
        // makes CA colour-match to the attached display instead.
        l.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
        return l
    }

    private var metalLayer: CAMetalLayer {
        layer as! CAMetalLayer
    }

    override var isOpaque: Bool { true }

    // MARK: - Setup

    private func configureMetal() {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            NSLog("StreamView: no Metal device")
            return
        }
        device = dev
        commandQueue = dev.makeCommandQueue()

        metalLayer.device = dev
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        textureCache = cache

        publishRenderTarget()
        buildPipelines()
        createDisplayLink()
    }

    private func buildPipelines() {
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            NSLog("StreamView: shader compile failed: %@", error.localizedDescription)
            return
        }

        let bgraDesc = MTLRenderPipelineDescriptor()
        bgraDesc.vertexFunction = library.makeFunction(name: "vtx_fullscreen")
        bgraDesc.fragmentFunction = library.makeFunction(name: "frag_bgra")
        bgraDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let yuvDesc = MTLRenderPipelineDescriptor()
        yuvDesc.vertexFunction = library.makeFunction(name: "vtx_fullscreen")
        yuvDesc.fragmentFunction = library.makeFunction(name: "frag_yuv_biplanar")
        yuvDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let ambientDesc = MTLRenderPipelineDescriptor()
        ambientDesc.vertexFunction = library.makeFunction(name: "vtx_fullscreen")
        ambientDesc.fragmentFunction = library.makeFunction(name: "frag_ambient_reduce")
        ambientDesc.colorAttachments[0].pixelFormat = .rgba8Unorm

        do {
            bgraPipeline = try device.makeRenderPipelineState(descriptor: bgraDesc)
            yuvPipeline = try device.makeRenderPipelineState(descriptor: yuvDesc)
            ambientPipeline = try device.makeRenderPipelineState(descriptor: ambientDesc)
        } catch {
            NSLog("StreamView: pipeline creation failed: %@", error.localizedDescription)
        }

        let ambientDescriptor = MTLTextureDescriptor()
        ambientDescriptor.pixelFormat = .rgba8Unorm
        ambientDescriptor.width = Self.ambientSize.width
        ambientDescriptor.height = Self.ambientSize.height
        ambientDescriptor.usage = [.renderTarget, .shaderRead]
        ambientDescriptor.storageMode = .private
        ambientTexture = device.makeTexture(descriptor: ambientDescriptor)
    }

    func attach(queue: FrameQueue) {
        self.frameQueue = queue
    }

    // MARK: - CVDisplayLink

    private static let displayLinkCallback: CVDisplayLinkOutputCallback = {
        _, _, outputTime, _, _, userInfo in
        guard let userInfo else { return kCVReturnSuccess }
        let view = Unmanaged<MetalPreviewNSView>.fromOpaque(userInfo).takeUnretainedValue()
        view.render(hostTime: outputTime.pointee.hostTime,
                    refreshPeriod: outputTime.pointee.videoRefreshPeriod,
                    timeScale: outputTime.pointee.videoTimeScale)
        return kCVReturnSuccess
    }

    private func createDisplayLink() {
        var link: CVDisplayLink?
        let r = CVDisplayLinkCreateWithActiveCGDisplays(&link)
        guard r == kCVReturnSuccess, let link else {
            NSLog("StreamView: failed to create CVDisplayLink (%d)", r)
            return
        }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(link, Self.displayLinkCallback, userInfo)
        displayLink = link
    }

    private func bind(to screen: NSScreen) {
        guard let link = displayLink else { return }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let id = screen.deviceDescription[key] as? CGDirectDisplayID else { return }
        if id == currentDisplayID, CVDisplayLinkIsRunning(link) {
            return
        }
        CVDisplayLinkSetCurrentCGDisplay(link, id)
        currentDisplayID = id
        NSLog("StreamView: display link bound to CGDirectDisplayID=%u", id)
        if !CVDisplayLinkIsRunning(link) {
            CVDisplayLinkStart(link)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let nc = NotificationCenter.default
        nc.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        nc.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        publishRenderTarget()
        if let window {
            nc.addObserver(
                self,
                selector: #selector(windowChangedScreen(_:)),
                name: NSWindow.didChangeScreenNotification,
                object: window
            )
            nc.addObserver(
                self,
                selector: #selector(screenParametersChanged(_:)),
                name: NSApplication.didChangeScreenParametersNotification,
                object: nil
            )
            if let screen = window.screen {
                bind(to: screen)
            }
        } else {
            if let link = displayLink, CVDisplayLinkIsRunning(link) {
                CVDisplayLinkStop(link)
            }
        }
    }

    @objc private func windowChangedScreen(_ note: Notification) {
        if let screen = window?.screen {
            bind(to: screen)
        }
    }

    /// A display was attached, removed or reconfigured: the link may now be
    /// bound to a display that is gone, so rebind unconditionally.
    @objc private func screenParametersChanged(_ note: Notification) {
        guard let screen = window?.screen else { return }
        currentDisplayID = 0
        bind(to: screen)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        publishRenderTarget()
    }

    override func layout() {
        super.layout()
        publishRenderTarget()
    }

    /// `layout()` alone is not a reliable resize hook — AppKit only runs it
    /// when the view is marked as needing layout, so entering fullscreen or
    /// zooming the window left `drawableSize` at its old value and
    /// CoreAnimation stretched that stale drawable across the new bounds
    /// (a 16:9 frame smeared over a 21:9 window). `setFrameSize` is the hook
    /// MTKView itself uses.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        publishRenderTarget()
    }

    override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        publishRenderTarget()
    }

    /// Main thread: snapshot the geometry AppKit just settled on and let the
    /// render thread apply it to the layer before its next `nextDrawable()`.
    private func publishRenderTarget() {
        let scale = window?.backingScaleFactor ?? 1.0
        let b = bounds.size
        let px = CGSize(width: max(1, b.width * scale), height: max(1, b.height * scale))
        let target = RenderTarget(layer: metalLayer, drawableSize: px)
        pendingTarget.withLock { $0 = target }
    }

    // MARK: - Render

    private func render(hostTime: UInt64, refreshPeriod: Int64, timeScale: Int32) {
        guard let queue = frameQueue else { return }

        // Recomputed whenever the link rebinds to a display with a different
        // refresh rate; the callback reports the bound display's period.
        if refreshPeriod > 0, timeScale > 0,
           refreshPeriod != halfFramePeriod || timeScale != halfFrameTimeScale {
            // Half-period in seconds -> mach_absolute_time units via CMClock.
            let halfSeconds = Double(refreshPeriod) / Double(timeScale) * 0.5
            let cmHalf = CMTime(seconds: halfSeconds, preferredTimescale: 1_000_000_000)
            halfFrameHostUnits = CMClockConvertHostTimeToSystemUnits(cmHalf)
            halfFramePeriod = refreshPeriod
            halfFrameTimeScale = timeScale
        }

        guard let frame = queue.pickForHostTime(hostTime, halfFrameUnits: halfFrameHostUnits) else {
            return
        }

        autoreleasepool {
            drawFrame(frame)
        }

        logStatsIfDue(queue: queue)
    }
    /// 0 = BT.601, 1 = BT.709, 2 = BT.2020, taken from the buffer's own tag.
    ///
    /// Capture dongles tag inconsistently — this Elgato advertises
    /// `ITU_R_709_2` in its format description while tagging delivered buffers
    /// `ITU_R_601_4` — so an HD-or-larger frame claiming 601 is treated as 709,
    /// which is the convention players use when the tag is missing or absurd.
    /// SD frames keep 601, which is what they really are.
    private static func matrixID(for buffer: CVPixelBuffer, height: Int) -> Int32 {
        let tag = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        switch tag {
        case String(kCVImageBufferYCbCrMatrix_ITU_R_2020):
            return 2
        case String(kCVImageBufferYCbCrMatrix_ITU_R_601_4):
            return height >= 720 ? 1 : 0
        default:
            return 1
        }
    }


    /// Packed as four `float4`s so the Swift and Metal layouts cannot disagree.
    private struct RenderParams {
        var geometry: SIMD4<Float>   // content scale x, y; source width, height
        var decode: SIMD4<Float>     // full range, matrix id, scaling mode, unused
        var ambient: SIMD4<Float>    // intensity, spread, unused, unused
        var effect: SIMD4<Float>     // scan depth, curvature, vignette, mask
        var effect2: SIMD4<Float>    // scan pitch, glow, monochrome, unused
        var picture: SIMD4<Float>    // brightness, contrast, unused, unused
    }

    private func drawFrame(_ frame: QueuedFrame) {
        if let target = pendingTarget.withLock({ pending -> RenderTarget? in
            defer { pending = nil }
            return pending
        }) {
            renderLayer = target.layer
            if target.layer.drawableSize != target.drawableSize {
                target.layer.drawableSize = target.drawableSize
            }
        }
        guard let layer = renderLayer, let drawable = layer.nextDrawable() else { return }
        let pb = frame.pixelBuffer
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let pf = CVPixelBufferGetPixelFormatType(pb)

        let current = style.withLock { $0 }
        let drawableSize = layer.drawableSize

        // Content size in normalised drawable units. Fit keeps the whole frame
        // and leaves a gap; Fill overshoots the short axis, which crops it.
        var scale = SIMD2<Float>(1, 1)
        if drawableSize.width > 0, drawableSize.height > 0, w > 0, h > 0 {
            let srcAspect = Double(w) / Double(h)
            let dstAspect = drawableSize.width / drawableSize.height
            let ratio = Float(srcAspect / dstAspect)
            switch current.scaling {
            case .fit:
                if ratio > 1 { scale.y = 1 / ratio } else { scale.x = ratio }
            case .fill:
                if ratio > 1 { scale.x = ratio } else { scale.y = 1 / ratio }
            }
        }

        let amb = current.ambient.parameters
        let fx = current.effect.parameters
        var params = RenderParams(
            geometry: SIMD4(scale.x, scale.y, Float(w), Float(h)),
            decode: SIMD4(
                (pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1 : 0,
                Float(Self.matrixID(for: pb, height: h)),
                current.scaling == .fill ? 1 : 0,
                0
            ),
            ambient: SIMD4(amb.intensity, amb.spread, 0, 0),
            effect: SIMD4(fx.scan, fx.curve, fx.vignette, fx.mask),
            effect2: SIMD4(fx.pitch, fx.glow, fx.mono, 0),
            picture: SIMD4(current.brightness, current.contrast, 0, 0)
        )

        let isBiplanar = (pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                       || pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        guard let cmd = commandQueue.makeCommandBuffer() else { return }

        var lumaTexture: MTLTexture?
        var chromaTexture: MTLTexture?
        var packedTexture: MTLTexture?
        if isBiplanar {
            var luma: CVMetalTexture?
            var chroma: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pb, nil,
                .r8Unorm, w, h, 0, &luma)
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pb, nil,
                .rg8Unorm, w / 2, h / 2, 1, &chroma)
            lumaTexture = luma.flatMap(CVMetalTextureGetTexture)
            chromaTexture = chroma.flatMap(CVMetalTextureGetTexture)
        } else {
            var packed: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pb, nil,
                .bgra8Unorm, w, h, 0, &packed)
            packedTexture = packed.flatMap(CVMetalTextureGetTexture)
        }

        // Pass one, only when the glow is on and there is a gap to fill: the
        // whole frame reduced to 48×27, which the main pass then blurs and
        // blows up. Doing it at this size is what makes it read as glow.
        if amb.intensity > 0, current.scaling == .fit,
           let ambientTarget = ambientTexture, let pipeline = ambientPipeline,
           let yT = lumaTexture, let cT = chromaTexture {
            let reduce = MTLRenderPassDescriptor()
            reduce.colorAttachments[0].texture = ambientTarget
            reduce.colorAttachments[0].loadAction = .dontCare
            reduce.colorAttachments[0].storeAction = .store
            if let renc = cmd.makeRenderCommandEncoder(descriptor: reduce) {
                renc.setRenderPipelineState(pipeline)
                renc.setFragmentTexture(yT, index: 0)
                renc.setFragmentTexture(cT, index: 1)
                renc.setFragmentBytes(&params, length: MemoryLayout<RenderParams>.stride, index: 0)
                renc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                renc.endEncoding()
            }
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        if isBiplanar, let pipeline = yuvPipeline,
           let yT = lumaTexture, let cT = chromaTexture {
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(yT, index: 0)
            enc.setFragmentTexture(cT, index: 1)
            enc.setFragmentTexture(ambientTexture, index: 2)
            enc.setFragmentBytes(&params, length: MemoryLayout<RenderParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        } else if let pipeline = bgraPipeline, let t = packedTexture {
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(t, index: 0)
            enc.setFragmentBytes(&params, length: MemoryLayout<RenderParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    private func logStatsIfDue(queue: FrameQueue) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastStatsLog < 30 { return }
        lastStatsLog = now
        let s = queue.snapshotStats()
        NSLog("StreamView: stats pushed=%llu picked=%llu doubled=%llu dropped=%llu",
              s.pushed, s.picked, s.doubled, s.droppedUnused)
        queue.resetStats()
    }

    // MARK: - Shader source

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VSOut {
        float4 position [[position]];
        float2 uv;
    };

    struct Params {
        float4 geometry;   // content scale x, y; source width, height
        float4 decode;     // full range, matrix id, fills width, unused
        float4 ambient;    // intensity, spread, unused, unused
        float4 effect;     // scan depth, curvature, vignette, mask
        float4 effect2;    // scan pitch, glow, monochrome, unused
        float4 picture;    // brightness, contrast, unused, unused
    };

    // The quad always covers the whole drawable; placement happens in the
    // fragment stage so the gap either side of a 16:9 frame is a shadeable
    // area rather than nothing at all.
    vertex VSOut vtx_fullscreen(uint vid [[vertex_id]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0), float2( 1.0, -1.0),
            float2(-1.0,  1.0), float2( 1.0,  1.0)
        };
        const float2 uvs[4] = {
            float2(0.0, 1.0), float2(1.0, 1.0),
            float2(0.0, 0.0), float2(1.0, 0.0)
        };
        VSOut out;
        out.position = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    constexpr sampler videoSampler(mag_filter::linear,
                                   min_filter::linear,
                                   address::clamp_to_edge);

    static inline float3 decodeYUV(texture2d<float> yTex, texture2d<float> cTex,
                                   float2 uv, constant Params &p) {
        float Y = yTex.sample(videoSampler, uv).r;
        float2 CbCr = cTex.sample(videoSampler, uv).rg;
        float Cb = CbCr.x - 0.5;
        float Cr = CbCr.y - 0.5;

        if (p.decode.x < 0.5) {   // limited range: expand 16-235 / 16-240
            Y  = (Y - 16.0/255.0) * (255.0/219.0);
            Cb = Cb * (255.0/224.0);
            Cr = Cr * (255.0/224.0);
        }

        // Coefficients per YCbCr matrix: (Cr->R, Cb->G, Cr->G, Cb->B).
        //   0 = BT.601, 1 = BT.709, 2 = BT.2020
        int matrixID = int(p.decode.y);
        float4 k;
        if (matrixID == 0)      k = float4(1.4020, -0.34414, -0.71414, 1.7720);
        else if (matrixID == 2) k = float4(1.4746, -0.16455, -0.57135, 1.8814);
        else                    k = float4(1.5748, -0.18732, -0.46812, 1.8556);

        float3 rgb = saturate(float3(Y + k.x * Cr,
                                     Y + k.y * Cb + k.z * Cr,
                                     Y + k.w * Cb));
        // Brightness and contrast live here, before the effects and before the
        // ambient reduce pass, so every path shows the same adjusted picture.
        return saturate((rgb - 0.5) * p.picture.y + 0.5 + p.picture.x);
    }

    /// Content coordinates for a drawable coordinate, with optional barrel
    /// curvature so a CRT bulges the picture rather than the whole screen.
    static inline float2 contentUV(float2 uv, constant Params &p) {
        float2 c = (uv - 0.5) / p.geometry.xy + 0.5;
        float curve = p.effect.y;
        if (curve > 0.0) {
            float2 d = c - 0.5;
            c = 0.5 + d * (1.0 + curve * dot(d, d) * 2.0);
        }
        return c;
    }

    /// Pass one: the whole frame reduced to a thumbnail. A handful of taps
    /// per output texel keeps the reduction from aliasing into sparkle.
    fragment float4 frag_ambient_reduce(VSOut in [[stage_in]],
                                        texture2d<float> yTex [[texture(0)]],
                                        texture2d<float> cTex [[texture(1)]],
                                        constant Params &p [[buffer(0)]]) {
        float2 spanTexel = 1.0 / max(p.geometry.zw, float2(1.0));
        float3 acc = float3(0.0);
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                float2 offset = float2(dx, dy) * spanTexel * 12.0;
                acc += decodeYUV(yTex, cTex, clamp(in.uv + offset, 0.0, 1.0), p);
            }
        }
        return float4(acc / 9.0, 1.0);
    }

    /// The glow: that thumbnail, blurred hard and stretched across the whole
    /// drawable, so the gap either side carries the frame's broad colour
    /// rather than a smear of its edge detail. This is the YouTube ambient
    /// trick — the picture's structure has to be gone, not merely softened.
    static inline float3 ambientGlow(texture2d<float> ambTex, float2 uv,
                                     constant Params &p) {
        float intensity = p.ambient.x;
        if (intensity <= 0.0) return float3(0.0);

        // Zoom the thumbnail slightly so its own edges never land on screen.
        float2 g = 0.5 + (uv - 0.5) / 1.08;
        float2 texel = 1.0 / float2(ambTex.get_width(), ambTex.get_height());

        float3 acc = float3(0.0);
        float weight = 0.0;
        for (int dy = -2; dy <= 2; ++dy) {
            for (int dx = -2; dx <= 2; ++dx) {
                float2 d = float2(dx, dy);
                float wgt = exp(-dot(d, d) * 0.35);
                acc += ambTex.sample(videoSampler, clamp(g + d * texel * 1.6, 0.0, 1.0)).rgb * wgt;
                weight += wgt;
            }
        }
        acc /= weight;

        // Ease off towards the outer border so it fades into the bezel.
        float edge = max(abs(uv.x - 0.5), abs(uv.y - 0.5)) * 2.0;
        float fade = mix(1.0, 0.45, saturate((edge - 0.55) / 0.45));
        return acc * intensity * fade;
    }

    /// Scanlines, shadow mask, vignette, phosphor glow, monochrome tint.
    static inline float3 applyEffect(float3 rgb, float2 c, float2 pixel,
                                     texture2d<float> yTex, texture2d<float> cTex,
                                     constant Params &p) {
        float scan = p.effect.x;
        float vignette = p.effect.z;
        float mask = p.effect.w;
        float pitch = max(p.effect2.x, 1.0);
        float glow = p.effect2.y;
        float mono = p.effect2.z;

        if (glow > 0.0) {
            // Cheap phosphor bleed: four taps of the source, no extra pass.
            float2 texel = 1.5 / p.geometry.zw;
            float3 bleed = decodeYUV(yTex, cTex, c + float2( texel.x, 0), p)
                         + decodeYUV(yTex, cTex, c + float2(-texel.x, 0), p)
                         + decodeYUV(yTex, cTex, c + float2(0,  texel.y), p)
                         + decodeYUV(yTex, cTex, c + float2(0, -texel.y), p);
            rgb = max(rgb, bleed * 0.25 * glow + rgb * (1.0 - glow));
        }

        if (mono > 0.0) {
            float luma = dot(rgb, float3(0.299, 0.587, 0.114));
            rgb = mix(rgb, float3(0.10, 1.0, 0.35) * luma, mono);
        }

        if (scan > 0.0) {
            // One dark row every `pitch` output rows. Phase comes from the
            // integer row: [[position]] reports pixel centres (y + 0.5), so a
            // fract()/smoothstep() pair lands on the same value for every row
            // and produces no lines at all.
            float phase = fmod(floor(pixel.y), pitch);
            rgb *= 1.0 - scan * (phase < 1.0 ? 1.0 : 0.0);
        }

        if (mask > 0.0) {
            // Aperture grille: successive output columns favour R, G, then B.
            int column = int(pixel.x) % 3;
            float3 triad = column == 0 ? float3(1.0, 1.0 - mask, 1.0 - mask)
                         : column == 1 ? float3(1.0 - mask, 1.0, 1.0 - mask)
                                       : float3(1.0 - mask, 1.0 - mask, 1.0);
            rgb *= triad;
        }

        if (vignette > 0.0) {
            float2 d = c - 0.5;
            rgb *= 1.0 - vignette * saturate(dot(d, d) * 1.6);
        }

        return rgb;
    }

    fragment float4 frag_yuv_biplanar(VSOut in [[stage_in]],
                                      texture2d<float> yTex [[texture(0)]],
                                      texture2d<float> cTex [[texture(1)]],
                                      texture2d<float> ambTex [[texture(2)]],
                                      constant Params &p [[buffer(0)]]) {
        float2 c = contentUV(in.uv, p);
        bool inside = all(c >= float2(0.0)) && all(c <= float2(1.0));
        if (inside) {
            float3 rgb = decodeYUV(yTex, cTex, c, p);
            rgb = applyEffect(rgb, c, in.position.xy, yTex, cTex, p);
            return float4(rgb, 1.0);
        }
        return float4(ambientGlow(ambTex, in.uv, p), 1.0);
    }

    // Fallback for devices that hand over packed BGRA: placement and scaling
    // only, no ambient or effects (every UVC dongle tested delivers 4:2:0).
    fragment float4 frag_bgra(VSOut in [[stage_in]],
                              texture2d<float> tex [[texture(0)]],
                              constant Params &p [[buffer(0)]]) {
        float2 c = contentUV(in.uv, p);
        bool inside = all(c >= float2(0.0)) && all(c <= float2(1.0));
        if (!inside) return float4(0.0, 0.0, 0.0, 1.0);
        float3 rgb = tex.sample(videoSampler, c).rgb;
        return float4(saturate((rgb - 0.5) * p.picture.y + 0.5 + p.picture.x), 1.0);
    }
    """
}
