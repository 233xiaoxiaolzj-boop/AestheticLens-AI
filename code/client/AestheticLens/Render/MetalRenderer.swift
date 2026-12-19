import Foundation
import Metal
import MetalKit
import CoreMedia
import CoreVideo
import QuartzCore
import simd

private struct VertexUniforms {
    var uvScale: SIMD2<Float>
}

private struct FilterUniforms {
    var intensity: Float
    var vignette: Float
    var grain: Float
    var time: Float
}

/// Metal 零拷贝片元渲染器 (v3.0：AspectFill 零拉伸 + LUT 内存字典缓存 + 零主线程重复读盘 + 动态颗粒暗角)
public final class MetalRenderer: NSObject, MTKViewDelegate {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    
    private var pipelineState: MTLRenderPipelineState?
    private var passThroughPipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    
    private let frameLock = NSLock()
    private var currentTexture: MTLTexture?
    
    // 内存纹理缓存字典：每张 LUT 整个生命周期最多从磁盘解码一次，切滤镜 0ms 瞬切无卡顿
    private var lutTextureCache: [String: MTLTexture] = [:]
    private var activeLutTexture: MTLTexture?
    private var currentPresetId: String = FilterCatalog.natural.id
    private let textureLoader: MTKTextureLoader
    
    // 当前滤镜实时参数
    public var lutIntensity: Float = 0.85
    public var vignetteStrength: Float = 0.0
    public var grainStrength: Float = 0.0
    private var startTimestamp: CFTimeInterval = CACurrentMediaTime()
    
    public override init() {
        guard let defaultDevice = MTLCreateSystemDefaultDevice(),
              let queue = defaultDevice.makeCommandQueue() else {
            fatalError("[MetalRenderer] 当前设备不支持 Metal")
        }
        self.device = defaultDevice
        self.commandQueue = queue
        self.textureLoader = MTKTextureLoader(device: defaultDevice)
        super.init()
        
        setupTextureCache()
        setupPipeline()
    }
    
    private func setupTextureCache() {
        #if !targetEnvironment(simulator)
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        #endif
    }
    
    private func setupPipeline() {
        guard let defaultLibrary = device.makeDefaultLibrary(),
              let vertexFunc = defaultLibrary.makeFunction(name: "passThroughVertex") else {
            print("[MetalRenderer] 默认 Shader 库未找到或尚未编译")
            return
        }
        
        if let passFragmentFunc = defaultLibrary.makeFunction(name: "passThroughFragmentShader") {
            let passDesc = MTLRenderPipelineDescriptor()
            passDesc.vertexFunction = vertexFunc
            passDesc.fragmentFunction = passFragmentFunc
            passDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.passThroughPipelineState = try? device.makeRenderPipelineState(descriptor: passDesc)
        }
        
        if let lutFragmentFunc = defaultLibrary.makeFunction(name: "lutFragmentShader") {
            let lutDesc = MTLRenderPipelineDescriptor()
            lutDesc.vertexFunction = vertexFunc
            lutDesc.fragmentFunction = lutFragmentFunc
            lutDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipelineState = try? device.makeRenderPipelineState(descriptor: lutDesc)
        }
    }
    
    /// 切换预设滤镜 (内存缓存 + 严格去重，彻底杜绝重复读盘卡死)
    public func applyPreset(_ preset: FilterPreset, intensity: Float) {
        self.lutIntensity = intensity
        self.vignetteStrength = preset.defaultVignette
        self.grainStrength = preset.defaultGrain
        
        // 同一个滤镜直接返回，只更新浮点强度，0 磁盘与纹理开销
        if preset.id == currentPresetId {
            return
        }
        currentPresetId = preset.id
        
        guard let resourceName = preset.resourceName else {
            self.activeLutTexture = nil
            return
        }
        
        // 命中内存缓存：0ms 瞬切
        if let cached = lutTextureCache[resourceName] {
            self.activeLutTexture = cached
            return
        }
        
        // 首次加载时异步从 Bundle 解码，不卡主线程
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self = self,
                  let url = Bundle.main.url(forResource: resourceName, withExtension: "png") else {
                return
            }
            let options: [MTKTextureLoader.Option: Any] = [
                .SRGB: false,
                .generateMipmaps: false
            ]
            if let texture = try? self.textureLoader.newTexture(URL: url, options: options) {
                DispatchQueue.main.async {
                    self.lutTextureCache[resourceName] = texture
                    if self.currentPresetId == preset.id {
                        self.activeLutTexture = texture
                    }
                }
            }
        }
    }
    
    /// 从 AVCaptureSession 的 CMSampleBuffer 零拷贝更新相机纹理
    public func updateFrame(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let textureCache = self.textureCache else { return }
        
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTexture
        )
        
        if status == kCVReturnSuccess, let cvTex = cvTexture, let metalTex = CVMetalTextureGetTexture(cvTex) {
            frameLock.lock()
            self.currentTexture = metalTex
            frameLock.unlock()
        }
    }
    
    // MARK: - MTKViewDelegate
    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    
    public func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let renderPassDesc = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        
        frameLock.lock()
        let camTexture = self.currentTexture
        frameLock.unlock()
        
        guard let camTex = camTexture else {
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDesc) {
                encoder.endEncoding()
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }
        
        // 计算精确 AspectFill UV 缩放比例 (彻底消除 4:3 画面塞进全面屏被拉长的问题)
        let texW = Float(camTex.width)
        let texH = Float(camTex.height)
        let viewW = max(Float(view.drawableSize.width), 1.0)
        let viewH = max(Float(view.drawableSize.height), 1.0)
        
        let texAspect = texW / max(texH, 1.0)
        let viewAspect = viewW / viewH
        
        var uvScale = SIMD2<Float>(1.0, 1.0)
        if texAspect > viewAspect {
            // 相机画面更宽 (如 3:4 对比 9:19.5)：左右等比裁切
            uvScale = SIMD2<Float>(viewAspect / texAspect, 1.0)
        } else {
            // 相机画面更窄：上下等比裁切
            uvScale = SIMD2<Float>(1.0, texAspect / viewAspect)
        }
        var vertexUniforms = VertexUniforms(uvScale: uvScale)
        
        if let lutTex = activeLutTexture, lutIntensity > 0.005, let pipeline = pipelineState {
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDesc) {
                encoder.setRenderPipelineState(pipeline)
                encoder.setVertexBytes(&vertexUniforms, length: MemoryLayout<VertexUniforms>.size, index: 0)
                encoder.setFragmentTexture(camTex, index: 0)
                encoder.setFragmentTexture(lutTex, index: 1)
                
                let elapsed = Float((CACurrentMediaTime() - startTimestamp).truncatingRemainder(dividingBy: 100.0))
                var filterUniforms = FilterUniforms(
                    intensity: lutIntensity,
                    vignette: vignetteStrength,
                    grain: grainStrength,
                    time: elapsed
                )
                encoder.setFragmentBytes(&filterUniforms, length: MemoryLayout<FilterUniforms>.size, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                encoder.endEncoding()
            }
        } else if let passThrough = passThroughPipelineState {
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDesc) {
                encoder.setRenderPipelineState(passThrough)
                encoder.setVertexBytes(&vertexUniforms, length: MemoryLayout<VertexUniforms>.size, index: 0)
                encoder.setFragmentTexture(camTex, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                encoder.endEncoding()
            }
        }
        
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
