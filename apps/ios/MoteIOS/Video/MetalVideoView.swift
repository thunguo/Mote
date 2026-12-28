import CoreVideo
import Metal
import MetalKit
import SwiftUI

#if os(iOS)
import UIKit

private struct VideoTransform: Equatable, Sendable {
    var visible: SIMD4<Float>
    var region = SIMD4<Float>(0, 0, 1, 1)
    var revision: UInt64 = 0

    init(visible: SIMD4<Float>) { self.visible = visible }

    init(_ rect: CGRect, region: VideoRegion, revision: UInt64) {
        func vector(_ r: CGRect) -> SIMD4<Float> {
            SIMD4(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height))
        }
        visible = vector(rect)
        self.region = vector(region.rect)
        self.revision = revision
    }
}

/// Zero-copy GPU renderer presenting decoded NV12 `CVPixelBuffer` directly onto `CAMetalLayer`.
/// Supports GPU-accelerated visible sub-rect cropping for Pane Mode snapping, Pinch-to-Zoom,
/// keyboard auto-lift, and 2x Magnifier Loupe without extra frame buffering.
public final class MetalVideoRenderer: @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?

    private let lock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestTimestampUs: UInt64 = 0
    private var presentation = VideoPresentation()
    private var submittedPixels = CGSize.zero
    private var displayedPixels = CGSize.zero
    private var submittedTransform: VideoTransform?
    private var drawRevision: UInt64 = 0
    private var lastReportedSize: CGSize = .zero
    private var displayedView: (capture: UInt64, time: TimeInterval, transform: VideoTransform)?

    /// A pan, pinch or fit can redraw a static buffer without a new video
    /// timestamp. Only accept the transform that has reached the main drawable.
    func shows(_ rect: CGRect, stream: UInt64, region: VideoRegion, revision: UInt64,
               pixels: CGSize) -> Bool {
        let expected = VideoTransform(rect, region: region, revision: revision)
        return lock.withLock {
            guard let view = displayedView, presentation.minimumCapture == stream,
                  view.capture >= stream else { return false }
            return view.transform == expected && displayedPixels == pixels
        }
    }
    private var sizeHandler: (@Sendable (CGSize) -> Void)?
    private var presentedHandler: (@Sendable (UInt64, UInt64, UInt64, Bool) -> Void)?
    private var idleCanvases: [ObjectIdentifier: @MainActor @Sendable () -> Void] = [:]

    public var onVideoSizeChange: (@Sendable (CGSize) -> Void)? {
        get { lock.withLock { sizeHandler } }
        set { lock.withLock { sizeHandler = newValue } }
    }

    /// Remote capture time and local Core Animation presentation time, both in microseconds.
    /// Also reports the local view revision, and whether this is a new video frame.
    public var onPresented: (@Sendable (UInt64, UInt64, UInt64, Bool) -> Void)? {
        get { lock.withLock { presentedHandler } }
        set { lock.withLock { presentedHandler = newValue } }
    }

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct ViewportUniforms {
        float4 visibleRect;
    };

    vertex VertexOut moteVideoVertex(
        uint vertexID [[vertex_id]],
        constant ViewportUniforms &uniforms [[buffer(0)]]
    ) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uvs[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vertexID], 0.0, 1.0);
        out.texCoord = uniforms.visibleRect.xy + uvs[vertexID] * uniforms.visibleRect.zw;
        return out;
    }

    fragment float4 moteNV12Fragment(
        VertexOut in [[stage_in]],
        constant float4 &region [[buffer(0)]],
        texture2d<float, access::sample> yTexture [[texture(0)]],
        texture2d<float, access::sample> cbcrTexture [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        if (in.texCoord.x < 0.0 || in.texCoord.x > 1.0 || in.texCoord.y < 0.0 || in.texCoord.y > 1.0) {
            return float4(0.0, 0.0, 0.0, 0.0);
        }
        // Clip in pane space before sampling the full window. Clamp the
        // filtering footprint at the cut, including the half-size chroma plane.
        float2 uv = region.xy + in.texCoord * region.zw;
        float2 inset = min(region.zw * 0.5, 0.5 / float2(yTexture.get_width(), yTexture.get_height()));
        float2 chroma = min(region.zw * 0.5, inset * 2.0);
        float2 edge = region.xy + region.zw;
        float y = yTexture.sample(s, clamp(uv, region.xy + inset, edge - inset)).r;
        float2 cbcr = cbcrTexture.sample(s, clamp(uv, region.xy + chroma, edge - chroma)).rg;
        float yScaled = (y - (16.0 / 255.0)) * 1.16438356;
        float cb = cbcr.x - 0.5;
        float cr = cbcr.y - 0.5;
        float r = yScaled + 1.79274107 * cr;
        float g = yScaled - 0.21324861 * cb - 0.53290933 * cr;
        float b = yScaled + 2.11240179 * cb;
        return float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0);
    }
    """

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = (try? device.makeLibrary(source: Self.metalShaderSource, options: nil)) ?? device.makeDefaultLibrary(),
              let vertexFn = library.makeFunction(name: "moteVideoVertex"),
              let fragmentFn = library.makeFunction(name: "moteNV12Fragment") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.pipelineState = pipeline
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &self.textureCache)
    }

    public func submit(pixelBuffer: CVPixelBuffer, captureTimestampUs: UInt64 = 0) {
        lock.lock()
        latestPixelBuffer = pixelBuffer
        latestTimestampUs = captureTimestampUs
        presentation.submit()
        publishAndUnlock()
    }

    /// Keep the drawable, never an extra image. An early decoded frame may be
    /// waiting already, so also wake idle canvases on the metadata path.
    func setCaptureFloor(_ minimum: UInt64?) {
        lock.lock()
        presentation.minimumCapture = minimum
        publishAndUnlock()
    }

    /// A superseded pane must not resize the drawable, even briefly.
    private func publishAndUnlock() {
        guard let buffer = latestPixelBuffer, presentation.canDraw(latestTimestampUs) else {
            lock.unlock()
            return
        }
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let changed = size.width > 0 && size.height > 0 && size != lastReportedSize
        if changed { lastReportedSize = size }
        let cb = sizeHandler
        let waiting = idleCanvases
        idleCanvases.removeAll()
        lock.unlock()
        if changed { cb?(size) }
        if !waiting.isEmpty {
            DispatchQueue.main.async { for wake in waiting.values { wake() } }
        }
    }

    public func reset() {
        lock.withLock {
            presentation.reset()
            displayedView = nil
            latestPixelBuffer = nil
            lastReportedSize = .zero
        }
        flushTextureCache()
    }

    fileprivate func stopWaiting(_ canvas: ObjectIdentifier) {
        lock.withLock { idleCanvases[canvas] = nil }
    }

    public func flushTextureCache() {
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    // Retain only. Neither texture is accessed from the completion queue.
    private struct FrameTextures: @unchecked Sendable {
        let luma: CVMetalTexture
        let chroma: CVMetalTexture
    }

    fileprivate enum DrawResult {
        case idle, retry, drawn(UInt64)
    }

    public func render(to layer: CAMetalLayer, visibleRect: SIMD4<Float>) {
        _ = render(to: layer, transform: VideoTransform(visible: visibleRect), after: nil, reportsPresentation: true, canvas: nil) {}
    }

    fileprivate func render(
        to layer: CAMetalLayer, transform: VideoTransform, after drawn: UInt64?,
        reportsPresentation: Bool, canvas: ObjectIdentifier?,
        retry: (@MainActor @Sendable (UInt64) -> Void)? = nil,
        wake: @escaping @MainActor @Sendable () -> Void
    ) -> DrawResult {
        let pixels = layer.drawableSize
        lock.lock()
        let version = presentation.version
        guard let pb = latestPixelBuffer, version != drawn, presentation.canDraw(latestTimestampUs) else {
            // Subscribe under the same lock as submit so no wakeup can be lost.
            if let canvas { idleCanvases[canvas] = wake }
            lock.unlock()
            return .idle
        }
        let timestampUs = latestTimestampUs
        // A pinch can discard several intermediate drawables on the same
        // static frame. Preserve a separate redraw budget for its final pose.
        if reportsPresentation, submittedTransform != transform || submittedPixels != pixels {
            submittedPixels = pixels
            submittedTransform = transform
            drawRevision &+= 1
        }
        let drawing = drawRevision
        lock.unlock()
        var uniforms = transform.visible
        var region = transform.region

        guard let cache = textureCache,
              let drawable = layer.nextDrawable(),
              CGFloat(drawable.texture.width) == pixels.width,
              CGFloat(drawable.texture.height) == pixels.height,
              let cmdBuffer = commandQueue.makeCommandBuffer() else {
            return .retry
        }

        let widthY = CVPixelBufferGetWidthOfPlane(pb, 0)
        let heightY = CVPixelBufferGetHeightOfPlane(pb, 0)
        let widthUV = CVPixelBufferGetWidthOfPlane(pb, 1)
        let heightUV = CVPixelBufferGetHeightOfPlane(pb, 1)

        var yTexRef: CVMetalTexture?
        var uvTexRef: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, nil, .r8Unorm, widthY, heightY, 0, &yTexRef
        ) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(
                  kCFAllocatorDefault, cache, pb, nil, .rg8Unorm, widthUV, heightUV, 1, &uvTexRef
              ) == kCVReturnSuccess,
              let yRef = yTexRef, let uvRef = uvTexRef,
              let yTex = CVMetalTextureGetTexture(yRef),
              let uvTex = CVMetalTextureGetTexture(uvRef) else {
            return .retry
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        rpd.colorAttachments[0].storeAction = .store

        guard let enc = cmdBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return .retry }
        enc.setRenderPipelineState(pipelineState)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        enc.setFragmentBytes(&region, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        enc.setFragmentTexture(yTex, index: 0)
        enc.setFragmentTexture(uvTex, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        // CVMetalTexture wrappers must outlive GPU sampling, even after the
        // next decoded image replaces the renderer's latest pixel buffer.
        let textures = FrameTextures(luma: yRef, chroma: uvRef)
        cmdBuffer.addCompletedHandler { _ in withExtendedLifetime(textures) {} }
        if reportsPresentation && timestampUs > 0 {
            drawable.addPresentedHandler { [weak self] displayed in
                guard let self else { return }
                let time = displayed.presentedTime
                if time == 0, let retry,
                   let delay = self.lock.withLock({
                       drawing == self.drawRevision
                           ? self.presentation.retryDelay(version, capture: timestampUs, view: drawing) : nil
                   }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { retry(version) }
                    return
                }
                self.lock.lock()
                guard time > (self.displayedView?.time ?? 0), self.presentation.canDraw(timestampUs) else {
                    self.lock.unlock()
                    return
                }
                let changed = self.displayedView?.transform.revision != transform.revision
                self.displayedView = (timestampUs, time, transform)
                self.displayedPixels = pixels
                let fresh = self.presentation.didPresent(version, time: time)
                let handler = fresh || changed ? self.presentedHandler : nil
                self.lock.unlock()
                handler?(timestampUs, UInt64(time * 1_000_000), transform.revision, fresh)
            }
        }
        cmdBuffer.present(drawable)
        cmdBuffer.commit()
        return .drawn(version)
    }
}

/// UIView backed directly by `CAMetalLayer` synced to `CADisplayLink` (up to 120Hz ProMotion).
public final class MetalVideoUIView: UIView {
    // The canvas and loupe sample the same decoded frame through independent viewports.
    fileprivate var viewport = VideoTransform(visible: SIMD4<Float>(0, 0, 1, 1)) {
        didSet { if oldValue != viewport { invalidateFrame() } }
    }
    fileprivate var requestedSize: CGSize? {
        didSet { if requestedSize != oldValue { invalidateFrame() } }
    }
    fileprivate var reportsPresentation = true
    private var drawnVersion: UInt64?
    private var canvasSize = CGSize.zero
    public override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var displayLink: CADisplayLink?
    fileprivate weak var renderer: MetalVideoRenderer? {
        didSet {
            if oldValue !== renderer {
                oldValue?.stopWaiting(ObjectIdentifier(self))
                invalidateFrame()
            }
        }
    }
    private var isBackgrounded: Bool = false

    public init(renderer: MetalVideoRenderer?) {
        self.renderer = renderer
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        metalLayer.isOpaque = false
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = UIScreen.main.scale
        metalLayer.maximumDrawableCount = 2 // Minimal swapchain depth for lowest display latency
        isBackgrounded = UIApplication.shared.applicationState == .background

        NotificationCenter.default.addObserver(
            self, selector: #selector(enteredBackground(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(becameActive(_:)), name: UIApplication.didBecomeActiveNotification, object: nil
        )
    }

    @objc private func enteredBackground(_ notification: Notification) {
        isBackgrounded = true
        displayLink?.isPaused = true
    }

    @objc private func becameActive(_ notification: Notification) {
        isBackgrounded = false
        renderer?.flushTextureCache()
        invalidateFrame()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let size = CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
        if canvasSize != size || metalLayer.contentsScale != scale || metalLayer.drawableSize != size {
            canvasSize = size
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = size
            invalidateFrame()
            // A resize can arrive after this refresh's display-link callback.
            // Draw once in layout so a newly exposed area need not wait an
            // extra refresh. The presentation callback still gates all taps.
            if reportsPresentation, window != nil, size.width > 1, size.height > 1 {
                onTick()
            }
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        renderer?.stopWaiting(ObjectIdentifier(self))
        drawnVersion = nil
        if window != nil {
            let link = CADisplayLink(target: self, selector: #selector(onTick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.isPaused = isBackgrounded
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    private func invalidateFrame() {
        drawnVersion = nil
        if !isBackgrounded { displayLink?.isPaused = false }
    }

    @objc private func onTick() {
        guard !isBackgrounded, let renderer else {
            displayLink?.isPaused = true
            return
        }
        // SwiftUI may update the crop before layoutSubviews (or the other
        // way around). Never acknowledge a new pane rendered at the old size.
        if let requestedSize {
            guard let pixels = WindowViewport.pixels(requestedSize, scale: metalLayer.contentsScale),
                  pixels == canvasSize, pixels == metalLayer.drawableSize else {
                displayLink?.isPaused = true
                return
            }
        }
        let requestedView = viewport
        let result = renderer.render(
            to: metalLayer, transform: viewport, after: drawnVersion,
            reportsPresentation: reportsPresentation, canvas: ObjectIdentifier(self),
            retry: { [weak self] dropped in
                guard let self, self.window != nil, !self.isBackgrounded,
                      self.viewport == requestedView, self.drawnVersion == dropped else { return }
                self.invalidateFrame()
            }
        ) { [weak self] in
            guard let self, !self.isBackgrounded else { return }
            self.displayLink?.isPaused = false
        }
        switch result {
        case .drawn(let version): drawnVersion = version
        case .idle: displayLink?.isPaused = true
        case .retry: break
        }
    }
}

public struct MetalVideoCanvas: UIViewRepresentable {
    public let renderer: MetalVideoRenderer?
    public let visibleRect: CGRect
    public let reportsPresentation: Bool

    private let region: VideoRegion
    private let revision: UInt64
    private let canvas: CGSize?

    public init(renderer: MetalVideoRenderer?, visibleRect: CGRect, reportsPresentation: Bool = true) {
        self.init(renderer: renderer, visibleRect: visibleRect, region: .full, revision: 0, reportsPresentation: reportsPresentation)
    }

    init(renderer: MetalVideoRenderer?, visibleRect: CGRect, region: VideoRegion, revision: UInt64,
         canvas: CGSize? = nil, reportsPresentation: Bool = true) {
        self.canvas = canvas
        self.region = region
        self.revision = revision
        self.renderer = renderer
        self.visibleRect = visibleRect
        self.reportsPresentation = reportsPresentation
    }

    public func makeUIView(context: Context) -> MetalVideoUIView {
        MetalVideoUIView(renderer: renderer)
    }

    public func updateUIView(_ uiView: MetalVideoUIView, context: Context) {
        uiView.renderer = renderer
        uiView.reportsPresentation = reportsPresentation
        uiView.requestedSize = canvas
        uiView.viewport = VideoTransform(visibleRect, region: region, revision: revision)
    }
}
#endif
