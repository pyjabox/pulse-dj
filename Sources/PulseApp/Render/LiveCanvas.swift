import AppKit
import MetalKit
import SwiftUI

/// One coloured rectangle in view points (origin top-left)
struct RectInstance {
    var rect: SIMD4<Float> // x0, y0, x1, y1
    var color: SIMD4<Float> // straight alpha
}

/// A text label: its rectangle (points), tint and pre-rendered texture
struct LabelInstance {
    var rect: SIMD4<Float>
    var color: SIMD4<Float>
    var texture: MTLTexture
}

/// Rectangles (and a few text labels, drawn on top) for one frame
struct RectList {
    var items: [RectInstance] = []
    var labels: [LabelInstance] = []

    mutating func reset() {
        items.removeAll(keepingCapacity: true)
        labels.removeAll(keepingCapacity: true)
    }

    /// Text with its top-left corner at x, y (bold monospaced); returns its size
    @MainActor @discardableResult
    mutating func text(_ s: String, _ x: Float, _ y: Float, size: CGFloat = 9, _ c: RGBA) -> SIMD2<Float> {
        guard let e = TextCache.shared.entry(s, size) else { return .zero }
        let x0 = (x * 2).rounded() / 2, y0 = (y * 2).rounded() / 2
        labels.append(LabelInstance(rect: SIMD4(x0, y0, x0 + e.size.x, y0 + e.size.y), color: c.simd, texture: e.texture))
        return e.size
    }

    mutating func add(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float, _ c: RGBA) {
        guard c.a > 0.001, x1 > x0, y1 > y0 else { return }
        items.append(RectInstance(rect: SIMD4(x0, y0, x1, y1), color: c.simd))
    }

    /// Vertical line of `width` points centred on x
    mutating func vline(_ x: Float, _ y0: Float, _ y1: Float, _ width: Float, _ c: RGBA) {
        add(x - width / 2, y0, x + width / 2, y1, c)
    }

    mutating func hline(_ x0: Float, _ x1: Float, _ y: Float, _ width: Float, _ c: RGBA) {
        add(x0, y - width / 2, x1, y + width / 2, c)
    }
}

/// Shared Metal objects (one pipeline for every live view)
@MainActor
final class RectPipeline {
    static let shared = RectPipeline()
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let textPipeline: MTLRenderPipelineState

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Rect { float4 rect; float4 color; };
    struct VOut { float4 pos [[position]]; float4 color; };
    vertex VOut rectVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                           const device Rect *rects [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
        const float2 corners[6] = { float2(0,0), float2(1,0), float2(0,1), float2(1,0), float2(1,1), float2(0,1) };
        Rect r = rects[iid];
        float2 p = mix(r.rect.xy, r.rect.zw, corners[vid]);
        VOut o;
        o.pos = float4(p.x / size.x * 2.0 - 1.0, 1.0 - p.y / size.y * 2.0, 0.0, 1.0);
        o.color = float4(r.color.rgb * r.color.a, r.color.a);
        return o;
    }
    fragment float4 rectFragment(VOut in [[stage_in]]) { return in.color; }
    struct TOut { float4 pos [[position]]; float2 uv; float4 color; };
    vertex TOut textVertex(uint vid [[vertex_id]], constant Rect &r [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
        const float2 corners[6] = { float2(0,0), float2(1,0), float2(0,1), float2(1,0), float2(1,1), float2(0,1) };
        float2 p = mix(r.rect.xy, r.rect.zw, corners[vid]);
        TOut o;
        o.pos = float4(p.x / size.x * 2.0 - 1.0, 1.0 - p.y / size.y * 2.0, 0.0, 1.0);
        o.uv = corners[vid];
        o.color = r.color;
        return o;
    }
    fragment float4 textFragment(TOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float a = tex.sample(s, in.uv).a * in.color.a;
        return float4(in.color.rgb * a, a);
    }
    """

    private init() {
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        let library = try! device.makeLibrary(source: Self.source, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "rectVertex")
        desc.fragmentFunction = library.makeFunction(name: "rectFragment")
        let att = desc.colorAttachments[0]!
        att.pixelFormat = .bgra8Unorm
        att.isBlendingEnabled = true
        att.sourceRGBBlendFactor = .one
        att.sourceAlphaBlendFactor = .one
        att.destinationRGBBlendFactor = .oneMinusSourceAlpha
        att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try! device.makeRenderPipelineState(descriptor: desc)
        desc.vertexFunction = library.makeFunction(name: "textVertex")
        desc.fragmentFunction = library.makeFunction(name: "textFragment")
        textPipeline = try! device.makeRenderPipelineState(descriptor: desc)
    }
}

/// Text rendered once per string and size (Core Text, 2×), kept as textures
@MainActor
final class TextCache {
    static let shared = TextCache()
    struct Entry {
        let texture: MTLTexture
        let size: SIMD2<Float> // points
    }

    private var entries: [String: Entry] = [:]
    private let scale: CGFloat = 2

    func entry(_ s: String, _ size: CGFloat) -> Entry? {
        let key = "\(size)|\(s)"
        if let e = entries[key] { return e }
        let attr = NSAttributedString(string: s, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .bold), .foregroundColor: NSColor.white,
        ])
        let b = attr.size()
        let w = Int((b.width * scale).rounded(.up)), h = Int((b.height * scale).rounded(.up))
        guard w > 0, h > 0, entries.count < 512,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        attr.draw(at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = .shaderRead
        guard let data = ctx.data, let tex = RectPipeline.shared.device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        let e = Entry(texture: tex, size: SIMD2(Float(CGFloat(w) / scale), Float(CGFloat(h) / scale)))
        entries[key] = e
        return e
    }
}

/// An MTKView redrawn by the display link: every frame is computed for the moment it will be on screen
/// (FrameClock.target), so a late callback still draws the right picture and frames never bunch up.
@MainActor
final class LiveCanvasView: MTKView, MTKViewDelegate {
    var drawRects: ((inout RectList, CGSize) -> Void)?
    var onMouse: ((NSEvent, CGPoint, CGSize) -> Void)?
    var fps: Int { didSet { if fps != oldValue { configureLink() } } }
    private var rects = RectList()
    private var buffers: [MTLBuffer?] = [nil, nil, nil]
    private var bufferIndex = 0
    private let inFlight = DispatchSemaphore(value: 3)
    private var link: CADisplayLink?

    init(background: RGBA, fps: Int) {
        self.fps = fps
        super.init(frame: .zero, device: RectPipeline.shared.device)
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: Double(background.r), green: Double(background.g), blue: Double(background.b), alpha: 1)
        enableSetNeedsDisplay = false
        isPaused = true // driven by our own display link
        framebufferOnly = true
        delegate = self
    }

    required init(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { return }
        let l = displayLink(target: self, selector: #selector(step(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        configureLink()
    }

    private func configureLink() {
        let f = Float(fps)
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: min(f, 30), maximum: f, preferred: f)
    }

    @objc private func step(_ l: CADisplayLink) {
        FrameClock.target = l.targetTimestamp
        draw()
        FrameClock.target = nil
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { mouse(event) }
    override func mouseDragged(with event: NSEvent) { mouse(event) }
    override func mouseUp(with event: NSEvent) { mouse(event) }
    override func rightMouseDown(with event: NSEvent) { mouse(event) }

    private func mouse(_ event: NSEvent) {
        if event.type == .leftMouseDown { window?.makeFirstResponder(nil) } // leave the search field: shortcuts work again
        onMouse?(event, convert(event.locationInWindow, from: nil), bounds.size)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let size = bounds.size
        guard size.width > 1, size.height > 1, let drawRects else { return }
        rects.reset()
        drawRects(&rects, size)
        // never block the main thread on the GPU: skip this frame instead
        guard inFlight.wait(timeout: .now()) == .success else { return }
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let cmd = RectPipeline.shared.queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else {
            inFlight.signal()
            return
        }
        let count = rects.items.count
        var vsize = SIMD2<Float>(Float(size.width), Float(size.height))
        if count > 0 {
            let bytes = count * MemoryLayout<RectInstance>.stride
            bufferIndex = (bufferIndex + 1) % buffers.count
            if (buffers[bufferIndex]?.length ?? 0) < bytes {
                buffers[bufferIndex] = RectPipeline.shared.device.makeBuffer(length: max(bytes, 64 * 1024) * 2, options: .storageModeShared)
            }
            if let buf = buffers[bufferIndex] {
                rects.items.withUnsafeBytes { buf.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
                enc.setRenderPipelineState(RectPipeline.shared.pipeline)
                enc.setVertexBuffer(buf, offset: 0, index: 0)
                enc.setVertexBytes(&vsize, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            }
        }
        if !rects.labels.isEmpty {
            enc.setRenderPipelineState(RectPipeline.shared.textPipeline)
            enc.setVertexBytes(&vsize, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
            for l in rects.labels {
                var q = RectInstance(rect: l.rect, color: l.color)
                enc.setVertexBytes(&q, length: MemoryLayout<RectInstance>.stride, index: 0)
                enc.setFragmentTexture(l.texture, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }
        enc.endEncoding()
        let sem = inFlight
        cmd.addCompletedHandler { _ in sem.signal() }
        cmd.present(drawable)
        cmd.commit()
    }
}

/// SwiftUI wrapper. `draw` runs every frame on the main thread; keep it allocation-light.
struct LiveCanvas: NSViewRepresentable {
    var background: RGBA = Theme.panel
    /// Redraw rate: the scrolling waveform at the display's rate, small gauges slower
    var fps: Int = 120
    let draw: (inout RectList, CGSize) -> Void
    var mouse: ((NSEvent, CGPoint, CGSize) -> Void)? = nil

    func makeNSView(context: Context) -> LiveCanvasView {
        let v = LiveCanvasView(background: background, fps: fps)
        v.drawRects = draw
        v.onMouse = mouse
        return v
    }

    func updateNSView(_ v: LiveCanvasView, context: Context) {
        v.drawRects = draw
        v.onMouse = mouse
        v.fps = fps
    }
}
