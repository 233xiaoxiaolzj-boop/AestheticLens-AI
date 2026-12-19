import SwiftUI
import MetalKit

/// SwiftUI 与 Metal MTKView 的常驻零闪烁桥接容器
/// 常驻存活不反复销毁重建；自然原画时自动暂停 GPU 绘制节省功耗，切换滤镜 0ms 无缝唤醒。
public struct MetalView: UIViewRepresentable {
    public var activePreset: FilterPreset
    public var intensity: Float
    
    public init(activePreset: FilterPreset, intensity: Float) {
        self.activePreset = activePreset
        self.intensity = intensity
    }
    
    public class Coordinator {
        let renderer: MetalRenderer
        init() {
            self.renderer = MetalRenderer()
        }
    }
    
    public func makeCoordinator() -> Coordinator {
        return Coordinator()
    }
    
    public func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView()
        let renderer = context.coordinator.renderer
        mtkView.device = renderer.device
        mtkView.delegate = renderer
        mtkView.framebufferOnly = true
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.preferredFramesPerSecond = 60
        mtkView.isOpaque = false
        mtkView.backgroundColor = .clear
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        
        CameraManager.shared.onFrameCaptured = { [weak renderer] sampleBuffer in
            renderer?.updateFrame(sampleBuffer)
        }
        
        renderer.applyPreset(activePreset, intensity: intensity)
        mtkView.isPaused = activePreset.isOriginal
        mtkView.isHidden = activePreset.isOriginal
        return mtkView
    }
    
    public func updateUIView(_ uiView: MTKView, context: Context) {
        let isOriginal = activePreset.isOriginal
        context.coordinator.renderer.applyPreset(activePreset, intensity: intensity)
        if uiView.isPaused != isOriginal {
            uiView.isPaused = isOriginal
        }
        if uiView.isHidden != isOriginal {
            uiView.isHidden = isOriginal
        }
    }
}
