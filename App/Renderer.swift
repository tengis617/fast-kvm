import CoreVideo
import KVMCore
import Metal
import QuartzCore
import Synchronization

/// Draws decoded frames straight from the decoder's IOSurface with one triangle.
/// Each draw takes the newest frame at the last possible moment, after a drawable is free.
final class Renderer: @unchecked Sendable {
    let layer = CAMetalLayer()
    var onSizeChange: (@Sendable (CGSize) -> Void)?
    var onPresented: (@Sendable (_ receiveToGlassMS: Double) -> Void)?

    private let queue = DispatchQueue(label: "kvm.render", qos: .userInteractive)
    private let mailbox = Mailbox<DecodedFrame>()
    private let commands: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let textures: CVMetalTextureCache
    private var last: DecodedFrame?
    private var videoSize = CGSize.zero

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue(),
              // Compiled at launch so building needs no separate Metal toolchain download.
              let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "vertexMain")
        descriptor.fragmentFunction = library.makeFunction(name: "fragmentMain")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor), let cache else { return nil }
        self.commands = commands
        self.pipeline = pipeline
        textures = cache

        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
        // Hand frames to the compositor as soon as they are drawn; don't queue for vsync here.
        layer.displaySyncEnabled = false
        // Two, not three: a third drawable waits behind the others and added about 12 ms.
        layer.maximumDrawableCount = 2
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
    }

    /// Called on the decoder's thread.
    func submit(_ frame: DecodedFrame) {
        if mailbox.put(frame) { queue.async { self.draw(redraw: false) } }
    }

    /// Repaints the current picture, for example after a resize.
    func redraw() {
        queue.async { self.draw(redraw: true) }
    }

    /// The picture on screen now.
    func newest() async -> DecodedFrame? {
        await withCheckedContinuation { done in queue.async { done.resume(returning: self.last) } }
    }

    func clear() {
        queue.async { [self] in
            _ = mailbox.take()
            last = nil
            videoSize = .zero
        }
    }

    private func draw(redraw: Bool) {
        autoreleasepool {
            guard redraw ? last != nil : true, let drawable = layer.nextDrawable() else {
                // Keep the slot empty so the next submit wakes this queue again.
                if !redraw, let missed = mailbox.take() { last = missed }
                return
            }
            let fresh = mailbox.take()
            guard let frame = fresh ?? (redraw ? last : nil) else { return }
            last = frame
            let size = CGSize(
                width: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer))
            if size != videoSize {
                videoSize = size
                onSizeChange?(size)
            }

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let luma = texture(frame.pixelBuffer, 0, .r8Unorm),
                  let chroma = texture(frame.pixelBuffer, 1, .rg8Unorm),
                  let buffer = commands.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            var color = ColorConversion(frame.pixelBuffer)
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(luma), index: 0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(chroma), index: 1)
            encoder.setFragmentBytes(&color, length: MemoryLayout<ColorConversion>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            // The textures must outlive the GPU work.
            let held = Held(textures: [luma, chroma], frame: frame)
            buffer.addCompletedHandler { _ in withExtendedLifetime(held) {} }
            if fresh != nil {
                let receivedAt = frame.receivedAt
                drawable.addPresentedHandler { [weak self] shown in
                    guard shown.presentedTime > 0 else { return }
                    self?.onPresented?(shown.presentedTime * 1000 - Double(receivedAt) / 1e6)
                }
            }
            buffer.present(drawable)
            buffer.commit()
        }
    }

    private struct Held: @unchecked Sendable {
        let textures: [CVMetalTexture]
        let frame: DecodedFrame
    }

    private func texture(_ buffer: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
        var out: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, textures, buffer, nil, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &out)
        return out
    }

    /// Y'CbCr to R'G'B' factors, matching `Color` in the shader.
    private struct ColorConversion {
        var yScale: Float, yOffset: Float, rv: Float, gu: Float, gv: Float, bu: Float

        init(_ buffer: CVPixelBuffer) {
            let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
            let bt601 = matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String
            let full = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let (kr, kb): (Float, Float) = bt601 ? (0.299, 0.114) : (0.2126, 0.0722)
            let kg = 1 - kr - kb
            let c: Float = full ? 1 : 255.0 / 224.0
            yScale = full ? 1 : 255.0 / 219.0
            yOffset = full ? 0 : 16.0 / 255.0
            rv = 2 * (1 - kr) * c
            bu = 2 * (1 - kb) * c
            gu = 2 * (1 - kb) * kb / kg * c
            gv = 2 * (1 - kr) * kr / kg * c
        }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Color { float yScale, yOffset, rv, gu, gv, bu; };
    struct Vertex { float4 position [[position]]; float2 uv; };

    vertex Vertex vertexMain(uint id [[vertex_id]]) {
        float2 p = float2((id << 1) & 2, id & 2);
        return { float4(p * float2(2, -2) + float2(-1, 1), 0, 1), p };
    }

    fragment float4 fragmentMain(Vertex in [[stage_in]], constant Color &c [[buffer(0)]],
                                 texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float y = (luma.sample(s, in.uv).r - c.yOffset) * c.yScale;
        float2 uv = chroma.sample(s, in.uv).rg - 128.0 / 255.0;
        return float4(saturate(float3(y + c.rv * uv.y, y - c.gu * uv.x - c.gv * uv.y, y + c.bu * uv.x)), 1);
    }
    """
}
