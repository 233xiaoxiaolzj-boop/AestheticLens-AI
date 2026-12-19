import Foundation
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// 统一高精度 CoreImage 色彩引擎 (用于拍照成片套用滤镜、RetouchView 完整 10 维无损调色、VideoRetouchView 实时视频调色与导出)
public final class LUTProcessor {
    public static let shared = LUTProcessor()
    
    public let ciContext: CIContext
    private let cubeLock = NSLock()
    private var colorCubeCache: [String: Data] = [:]
    
    private init() {
        self.ciContext = CIContext(options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .useSoftwareRenderer: false
        ])
    }
    
    /// 将 512x512 (8x8 切片, 每片 64x64) 3D LUT PNG 转换为 CoreImage CIColorCube 所需的 64x64x64 RGBA Float32 数据，并内存缓存
    public func colorCubeData(for preset: FilterPreset) -> Data? {
        guard let resourceName = preset.resourceName else { return nil }
        
        cubeLock.lock()
        if let cached = colorCubeCache[resourceName] {
            cubeLock.unlock()
            return cached
        }
        cubeLock.unlock()
        
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "png"),
              let uiImage = UIImage(contentsOfFile: url.path),
              let cgImage = uiImage.cgImage else {
            return nil
        }
        
        let width = cgImage.width
        let height = cgImage.height
        guard width == 512, height == 512 else { return nil }
        
        var rgbaBytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgbaBytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        
        let dim = 64
        var cubeFloats = [Float](repeating: 0, count: dim * dim * dim * 4)
        
        // CIColorCube 内存顺序: R 变化最快, 其次 G, 最后 B
        var dstIdx = 0
        for b in 0..<dim {
            let tileCol = b % 8
            let tileRow = b / 8
            let baseX = tileCol * dim
            let baseY = tileRow * dim
            for g in 0..<dim {
                let py = baseY + g
                let rowOffset = py * width
                for r in 0..<dim {
                    let px = baseX + r
                    let srcOffset = (rowOffset + px) * 4
                    cubeFloats[dstIdx]     = Float(rgbaBytes[srcOffset]) / 255.0
                    cubeFloats[dstIdx + 1] = Float(rgbaBytes[srcOffset + 1]) / 255.0
                    cubeFloats[dstIdx + 2] = Float(rgbaBytes[srcOffset + 2]) / 255.0
                    cubeFloats[dstIdx + 3] = 1.0
                    dstIdx += 4
                }
            }
        }
        
        let data = cubeFloats.withUnsafeBufferPointer { Data(buffer: $0) }
        cubeLock.lock()
        colorCubeCache[resourceName] = data
        cubeLock.unlock()
        return data
    }
    
    /// 对任意 CIImage 施加 3D LUT + 完整 10 维无损调色配方 (照片/视频全通用)
    public func applyGrading(
        to source: CIImage,
        preset: FilterPreset,
        lutIntensity: Float,
        recipe: RecipeParameters? = nil
    ) -> CIImage {
        var output = source
        let extent = source.extent
        
        // 1. 施加 3D LUT 并按 lutIntensity 与原图平滑干湿混合
        let clampedIntensity = max(0.0, min(1.0, lutIntensity))
        if !preset.isOriginal && clampedIntensity > 0.01, let cubeData = colorCubeData(for: preset) {
            if let cubeFilter = CIFilter(name: "CIColorCubeWithColorSpace") {
                cubeFilter.setValue(64, forKey: "inputCubeDimension")
                cubeFilter.setValue(cubeData, forKey: "inputCubeData")
                cubeFilter.setValue(CGColorSpaceCreateDeviceRGB(), forKey: "inputColorSpace")
                cubeFilter.setValue(output, forKey: kCIInputImageKey)
                
                if let graded = cubeFilter.outputImage {
                    if clampedIntensity >= 0.99 {
                        output = graded
                    } else if let alphaFilter = CIFilter(name: "CIColorMatrix"),
                              let blend = CIFilter(name: "CISourceOverCompositing") {
                        alphaFilter.setValue(graded, forKey: kCIInputImageKey)
                        alphaFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: CGFloat(clampedIntensity)), forKey: "inputAVector")
                        if let faded = alphaFilter.outputImage {
                            blend.setValue(faded, forKey: kCIInputImageKey)
                            blend.setValue(output, forKey: kCIInputBackgroundImageKey)
                            if let mixed = blend.outputImage {
                                output = mixed
                            }
                        }
                    }
                }
            }
        }
        
        // 2. 如果没有额外滑块配方，补上预设自带的柔和暗角即返回
        guard let r = recipe else {
            if preset.defaultVignette > 0.01 && clampedIntensity > 0.01 {
                output = applyVignette(to: output, intensity: Double(preset.defaultVignette * clampedIntensity) * 1.4, extent: extent)
            }
            return output.cropped(to: extent)
        }
        
        // 3. 曝光补偿 (CIExposureAdjust)
        if abs(r.exposure) > 0.005, let expFilter = CIFilter(name: "CIExposureAdjust") {
            expFilter.setValue(output, forKey: kCIInputImageKey)
            expFilter.setValue(r.exposure * 1.2, forKey: kCIInputEVKey)
            if let res = expFilter.outputImage { output = res }
        }
        
        // 4. 高光压制与阴影提亮 (CIHighlightShadowAdjust) - 补全原本缺失的真实渲染
        if abs(r.highlights) > 0.005 || abs(r.shadows) > 0.005,
           let hsFilter = CIFilter(name: "CIHighlightShadowAdjust") {
            hsFilter.setValue(output, forKey: kCIInputImageKey)
            // CoreImage: inputHighlightAmount 默认 1.0，越小高光压制越强；inputShadowAmount 默认 0.0，越大阴影越亮
            let highlightAmt = max(0.3, min(1.0, 1.0 + r.highlights * 0.65))
            let shadowAmt = max(-0.5, min(1.0, r.shadows * 0.85))
            hsFilter.setValue(highlightAmt, forKey: "inputHighlightAmount")
            hsFilter.setValue(shadowAmt, forKey: "inputShadowAmount")
            if let res = hsFilter.outputImage { output = res }
        }
        
        // 5. 对比度与纯饱和度 (CIColorControls)
        if abs(r.contrast) > 0.005 || abs(r.saturation) > 0.005,
           let ccFilter = CIFilter(name: "CIColorControls") {
            ccFilter.setValue(output, forKey: kCIInputImageKey)
            ccFilter.setValue(max(0.2, 1.0 + r.contrast * 0.45), forKey: kCIInputContrastKey)
            ccFilter.setValue(max(0.0, 1.0 + r.saturation * 0.6), forKey: kCIInputSaturationKey)
            if let res = ccFilter.outputImage { output = res }
        }
        
        // 6. 自然饱和度 (CIVibrance) - 保护肤色不过饱和
        if abs(r.vibrance) > 0.005, let vibFilter = CIFilter(name: "CIVibrance") {
            vibFilter.setValue(output, forKey: kCIInputImageKey)
            vibFilter.setValue(r.vibrance * 0.9, forKey: "inputAmount")
            if let res = vibFilter.outputImage { output = res }
        }
        
        // 7. 色温与色调 (CITemperatureAndTint)
        if abs(r.temperature) > 0.1 || abs(r.tint) > 0.1,
           let tempFilter = CIFilter(name: "CITemperatureAndTint") {
            tempFilter.setValue(output, forKey: kCIInputImageKey)
            tempFilter.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
            // 暖色温向低开尔文目标转换会变暖，需注意 CoreImage inputTargetNeutral 方向：
            // 当 neutral=6500, target=5500 时，画面偏向更暖（把6500K光源当5500K白平衡校准会偏冷，反过来 target>6500 则偏冷，target<6500 偏暖；这里取 6500 - temp*45 符合直觉：+值更暖，-值更冷）
            let targetK = max(2500.0, min(11000.0, 6500.0 - r.temperature * 45.0))
            let targetTint = r.tint * 2.5
            tempFilter.setValue(CIVector(x: targetK, y: targetTint), forKey: "inputTargetNeutral")
            if let res = tempFilter.outputImage { output = res }
        }
        
        // 8. 镜头暗角 (CIVignette) - 补全原本缺失的真实渲染
        let effectiveVignette = max(0.0, -r.vignette) + Double(preset.defaultVignette * clampedIntensity) * 0.5
        if effectiveVignette > 0.01 {
            output = applyVignette(to: output, intensity: effectiveVignette * 1.6, extent: extent)
        }
        
        // 9. 细腻胶片颗粒 (CIRandomGenerator + 柔和叠加) - 补全原本缺失的真实渲染
        let effectiveGrain = max(r.grain, Double(preset.defaultGrain * clampedIntensity) * 0.8)
        if effectiveGrain > 0.005 {
            output = applyFilmGrain(to: output, amount: effectiveGrain, extent: extent)
        }
        
        return output.cropped(to: extent)
    }
    
    private func applyVignette(to image: CIImage, intensity: Double, extent: CGRect) -> CIImage {
        guard let vig = CIFilter(name: "CIVignette") else { return image }
        vig.setValue(image, forKey: kCIInputImageKey)
        vig.setValue(min(2.2, intensity), forKey: kCIInputIntensityKey)
        vig.setValue(1.6, forKey: kCIInputRadiusKey)
        return vig.outputImage?.cropped(to: extent) ?? image
    }
    
    private func applyFilmGrain(to image: CIImage, amount: Double, extent: CGRect) -> CIImage {
        guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage,
              let monoNoise = CIFilter(name: "CIColorMonochrome"),
              let alphaScale = CIFilter(name: "CIColorMatrix"),
              let blend = CIFilter(name: "CISoftLightBlendMode") else {
            return image
        }
        let croppedNoise = noise.cropped(to: extent)
        monoNoise.setValue(croppedNoise, forKey: kCIInputImageKey)
        monoNoise.setValue(CIColor(red: 0.5, green: 0.5, blue: 0.5), forKey: kCIInputColorKey)
        monoNoise.setValue(1.0, forKey: kCIInputIntensityKey)
        guard let grayNoise = monoNoise.outputImage else { return image }
        
        let grainAlpha = min(0.28, amount * 0.45)
        alphaScale.setValue(grayNoise, forKey: kCIInputImageKey)
        alphaScale.setValue(CIVector(x: 0, y: 0, z: 0, w: grainAlpha), forKey: "inputAVector")
        guard let subtleNoise = alphaScale.outputImage else { return image }
        
        blend.setValue(subtleNoise, forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        return blend.outputImage?.cropped(to: extent) ?? image
    }
    
    /// 辅助：将 UIImage 降采样到适合实时预览的分辨率 (防止 48MP 原图滑块拖动 OOM 闪退)
    public func makePreviewImage(from source: UIImage, maxSide: CGFloat = 1440.0) -> UIImage {
        let longest = max(source.size.width, source.size.height)
        guard longest > maxSide else { return source }
        let scale = maxSide / longest
        let newSize = CGSize(width: source.size.width * scale, height: source.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            source.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
    
    /// 便捷渲染单个 UIImage（自动校正 EXIF 朝向，绝不倒转）
    public func renderUIImage(
        from source: UIImage,
        preset: FilterPreset,
        lutIntensity: Float,
        recipe: RecipeParameters? = nil
    ) -> UIImage? {
        guard let baseCI = CIImage(image: source) else { return source }
        let oriented = baseCI.oriented(forExifOrientation: exifOrientation(from: source.imageOrientation))
        let graded = applyGrading(to: oriented, preset: preset, lutIntensity: lutIntensity, recipe: recipe)
        guard let cg = ciContext.createCGImage(graded, from: graded.extent) else { return nil }
        return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
    }
    
    private func exifOrientation(from orientation: UIImage.Orientation) -> Int32 {
        switch orientation {
        case .up: return 1
        case .down: return 3
        case .left: return 8
        case .right: return 6
        case .upMirrored: return 2
        case .downMirrored: return 4
        case .leftMirrored: return 5
        case .rightMirrored: return 7
        @unknown default: return 1
        }
    }
}
