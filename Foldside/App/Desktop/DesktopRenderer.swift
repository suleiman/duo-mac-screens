import MetalKit

/// Draws the remote framebuffer with Metal. Only dirty rectangles are uploaded,
/// and zoom/pan is a vertex transform — the drawable always matches the screen,
/// so zooming in costs nothing extra.
@MainActor
final class DesktopRenderer: NSObject, MTKViewDelegate {
    weak var session: RDPSession?
    /// Where the desktop sits in the view, in points (may extend past the bounds when zoomed).
    var destinationRect: CGRect = .zero
    /// Use nearest-neighbour sampling when pixels are shown large (crisper text when zoomed).
    var crispWhenMagnified = true

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState
    private let nearestSampler: MTLSamplerState
    private var texture: MTLTexture?
    private var generation: UInt64 = .max

    init?(view: MTKView) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.framebufferOnly = true
        view.autoResizeDrawable = true

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "desktop_vertex")
            desc.fragmentFunction = library.makeFunction(name: "desktop_fragment")
            desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            print("Foldside: Metal pipeline failed: \(error)")
            return nil
        }

        let s = MTLSamplerDescriptor()
        s.sAddressMode = .clampToEdge
        s.tAddressMode = .clampToEdge
        s.minFilter = .linear
        s.magFilter = .linear
        linearSampler = device.makeSamplerState(descriptor: s)!
        s.magFilter = .nearest
        nearestSampler = device.makeSamplerState(descriptor: s)!
        super.init()
        view.delegate = self
    }

    /// Forget the texture (e.g. new session) so the next frame is uploaded in full.
    func reset() {
        texture = nil
        generation = .max
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        upload()
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: pass)
        else { return }

        if let texture, view.bounds.width > 0, view.bounds.height > 0, !destinationRect.isEmpty {
            let b = view.bounds
            // Rect in normalized device coordinates: x,y = top-left; z,w = size.
            var rect = SIMD4<Float>(
                Float(destinationRect.minX / b.width * 2 - 1),
                Float(1 - destinationRect.minY / b.height * 2),
                Float(destinationRect.width / b.width * 2),
                Float(destinationRect.height / b.height * 2))
            let pixelsPerTexel = destinationRect.width * view.contentScaleFactor / CGFloat(texture.width)
            let sampler = (crispWhenMagnified && pixelsPerTexel >= 1.99) ? nearestSampler : linearSampler
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            enc.setFragmentTexture(texture, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    private func upload() {
        guard let session else { return }
        session.withFrame { f in
            guard let pixels = f.pixels, f.width > 0, f.height > 0 else { return }
            let needsNew = texture == nil || f.generation != generation
                || texture!.width != Int(f.width) || texture!.height != Int(f.height)
            if needsNew {
                let d = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: Int(f.width), height: Int(f.height), mipmapped: false)
                d.usage = .shaderRead
                d.storageMode = .shared
                guard let t = device.makeTexture(descriptor: d) else { return }
                t.replace(region: MTLRegionMake2D(0, 0, Int(f.width), Int(f.height)), mipmapLevel: 0,
                          withBytes: pixels, bytesPerRow: Int(f.stride))
                texture = t
                generation = f.generation
            } else if f.dirty_w > 0, f.dirty_h > 0, let texture {
                let offset = Int(f.dirty_y) * Int(f.stride) + Int(f.dirty_x) * 4
                texture.replace(region: MTLRegionMake2D(Int(f.dirty_x), Int(f.dirty_y), Int(f.dirty_w), Int(f.dirty_h)),
                                mipmapLevel: 0, withBytes: pixels.advanced(by: offset), bytesPerRow: Int(f.stride))
            }
        }
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 position [[position]]; float2 uv; };

    vertex VOut desktop_vertex(uint vid [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
        const float2 corners[4] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };
        float2 c = corners[vid];
        VOut o;
        o.position = float4(rect.x + c.x * rect.z, rect.y - c.y * rect.w, 0.0, 1.0);
        o.uv = c;
        return o;
    }

    fragment float4 desktop_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                                     sampler s [[sampler(0)]]) {
        return float4(tex.sample(s, in.uv).rgb, 1.0); // RDP's alpha channel is undefined
    }
    """
}
