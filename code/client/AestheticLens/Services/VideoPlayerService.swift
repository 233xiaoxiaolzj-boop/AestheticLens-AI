import Foundation
import AVFoundation
import CoreImage
import Photos
import UIKit
import Combine

/// 视频播放、实时 3D LUT 调色预览与真实硬件导出服务 (v3.0：AVVideoComposition 真实 GPU 渲染 + 真实 MP4 导出入相册)
public final class VideoPlayerService: ObservableObject {
    public static let shared = VideoPlayerService()
    
    @Published public var isPlaying: Bool = false
    @Published public var currentTime: Double = 0.0
    @Published public var duration: Double = 1.0
    @Published public var isExporting: Bool = false
    @Published public var exportProgress: Double = 0.0
    @Published public var player: AVPlayer?
    
    private var currentAsset: AVAsset?
    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var activeExportSession: AVAssetExportSession?
    private var exportTimer: Timer?
    
    // 线程安全实时调色参数快照，供 AVVideoComposition 每帧 GPU 读取 (支持长按无缝切换原片)
    private let gradingLock = NSLock()
    private var livePreset: FilterPreset = FilterCatalog.natural
    private var liveIntensity: Float = 0.85
    private var liveRecipe: RecipeParameters = RecipeParameters()
    private var liveBypassForCompare: Bool = false
    
    public init() {}
    
    // MARK: - 载入视频并挂载实时 GPU 调色合成管线
    public func loadVideo(url: URL, initialPreset: FilterPreset = FilterCatalog.natural, recipe: RecipeParameters = RecipeParameters()) {
        cleanupPlayer()
        
        let asset = AVURLAsset(url: url)
        self.currentAsset = asset
        
        gradingLock.lock()
        self.livePreset = initialPreset
        self.liveIntensity = initialPreset.defaultIntensity
        self.liveRecipe = recipe
        self.liveBypassForCompare = false
        gradingLock.unlock()
        
        let playerItem = AVPlayerItem(asset: asset)
        if let composition = makeLiveVideoComposition(for: asset) {
            playerItem.videoComposition = composition
        }
        
        let avPlayer = AVPlayer(playerItem: playerItem)
        self.player = avPlayer
        
        let secs = CMTimeGetSeconds(asset.duration)
        if secs.isFinite && secs > 0 {
            self.duration = secs
        } else {
            self.duration = 1.0
        }
        self.currentTime = 0.0
        
        // 监听播放进度
        let interval = CMTime(seconds: 0.1, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let s = CMTimeGetSeconds(time)
            if s.isFinite {
                self?.currentTime = s
            }
        }
        
        // 播完自动回到开头循环，方便反复预览调色效果
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            self?.player?.seek(to: .zero)
            self?.player?.play()
            self?.isPlaying = true
        }
        
        avPlayer.play()
        self.isPlaying = true
    }
    
    /// 实时更新滤镜、滑块或长按对比状态 (零重建播放器，暂停状态下微调也能立刻刷新当前帧)
    public func updateLiveGrading(preset: FilterPreset, intensity: Float, recipe: RecipeParameters, bypassOriginal: Bool) {
        gradingLock.lock()
        self.livePreset = preset
        self.liveIntensity = intensity
        self.liveRecipe = recipe
        self.liveBypassForCompare = bypassOriginal
        gradingLock.unlock()
        
        // 如果处于暂停态，轻微 nudge 当前时间点强制 AVVideoComposition 重绘静止帧
        if !isPlaying, let p = player {
            let t = p.currentTime()
            p.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }
    
    private func makeLiveVideoComposition(for asset: AVAsset) -> AVVideoComposition? {
        guard !asset.tracks(withMediaType: .video).isEmpty else { return nil }
        return AVVideoComposition(asset: asset) { [weak self] request in
            let source = request.sourceImage.clampedToExtent()
            guard let self = self else {
                request.finish(with: request.sourceImage, context: nil)
                return
            }
            
            self.gradingLock.lock()
            let preset = self.livePreset
            let intensity = self.liveIntensity
            let recipe = self.liveRecipe
            let bypass = self.liveBypassForCompare
            self.gradingLock.unlock()
            
            if bypass {
                request.finish(with: request.sourceImage, context: LUTProcessor.shared.ciContext)
                return
            }
            
            let graded = LUTProcessor.shared.applyGrading(
                to: source,
                preset: preset,
                lutIntensity: intensity,
                recipe: recipe
            ).cropped(to: request.sourceImage.extent)
            
            request.finish(with: graded, context: LUTProcessor.shared.ciContext)
        }
    }
    
    public func cleanupPlayer() {
        player?.pause()
        isPlaying = false
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
        player = nil
    }
    
    // MARK: - 播放控制与毫秒级拖动
    public func togglePlayPause() {
        guard let p = player else {
            isPlaying.toggle()
            return
        }
        if isPlaying {
            p.pause()
            isPlaying = false
        } else {
            p.play()
            isPlaying = true
        }
    }
    
    public func seek(to seconds: Double) {
        currentTime = seconds
        let targetTime = CMTime(seconds: seconds, preferredTimescale: 600)
        player?.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }
    
    // MARK: - 按真实视频时长动态提取 3 张关键帧与真实元数据
    public func extractKeyframes(from asset: AVAsset, completion: @escaping ([KeyframeItem], VideoMeta) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let totalSec = max(CMTimeGetSeconds(asset.duration), 0.5)
            let videoTrack = asset.tracks(withMediaType: .video).first
            let naturalSize = videoTrack?.naturalSize ?? CGSize(width: 1080, height: 1920)
            let fps = Double(videoTrack?.nominalFrameRate ?? 30.0)
            let meta = VideoMeta(
                durationSec: totalSec.isFinite ? totalSec : 10.0,
                width: Int(abs(naturalSize.width)),
                height: Int(abs(naturalSize.height)),
                fps: fps > 0 ? fps : 30.0,
                format: "mov"
            )
            
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            
            let fractions: [Double] = [0.15, 0.50, 0.85]
            var items: [KeyframeItem] = []
            
            for (idx, frac) in fractions.enumerated() {
                let sec = max(0.0, min(meta.durationSec - 0.05, meta.durationSec * frac))
                let cmTime = CMTime(seconds: sec, preferredTimescale: 600)
                if let cgImage = try? generator.copyCGImage(at: cmTime, actualTime: nil) {
                    let uiImg = UIImage(cgImage: cgImage)
                    if let jpegData = uiImg.jpegData(compressionQuality: 0.58) {
                        items.append(KeyframeItem(
                            timestampSec: sec,
                            frameIndex: Int(sec * meta.fps) + idx,
                            imageBase64: jpegData.base64EncodedString()
                        ))
                    }
                }
            }
            
            DispatchQueue.main.async {
                completion(items, meta)
            }
        }
    }
    
    // MARK: - 真实硬件加速导出带 3D LUT 与 10 维调色的成品视频并保存系统相册
    public func exportGradedVideo(
        preset: FilterPreset,
        lutIntensity: Float,
        recipe: RecipeParameters,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        guard let asset = currentAsset else {
            completion(.failure(NSError(domain: "VideoPlayerService", code: -1, userInfo: [NSLocalizedDescriptionKey: "当前没有可导出的视频文件"])))
            return
        }
        
        // 锁定导出参数快照 (忽略预览对比状态，确保导出一定带滤镜)
        let exportComposition = AVVideoComposition(asset: asset) { request in
            let source = request.sourceImage.clampedToExtent()
            let graded = LUTProcessor.shared.applyGrading(
                to: source,
                preset: preset,
                lutIntensity: lutIntensity,
                recipe: recipe
            ).cropped(to: request.sourceImage.extent)
            request.finish(with: graded, context: LUTProcessor.shared.ciContext)
        }
        
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            completion(.failure(NSError(domain: "VideoPlayerService", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法初始化硬件视频编码器"])))
            return
        }
        
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("AestheticLens_\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: outputURL)
        
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true
        exportSession.videoComposition = exportComposition
        self.activeExportSession = exportSession
        
        DispatchQueue.main.async {
            self.isExporting = true
            self.exportProgress = 0.0
            self.exportTimer?.invalidate()
            self.exportTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self = self, let session = self.activeExportSession else { return }
                self.exportProgress = Double(session.progress)
            }
        }
        
        exportSession.exportAsynchronously { [weak self] in
            DispatchQueue.main.async {
                self?.exportTimer?.invalidate()
                self?.exportTimer = nil
                self?.activeExportSession = nil
            }
            
            guard exportSession.status == .completed else {
                let err = exportSession.error ?? NSError(domain: "VideoPlayerService", code: -3, userInfo: [NSLocalizedDescriptionKey: "视频导出已取消或失败"])
                DispatchQueue.main.async {
                    self?.isExporting = false
                    completion(.failure(err))
                }
                return
            }
            
            // 真正写入 iPhone 系统相册
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    DispatchQueue.main.async {
                        self?.isExporting = false
                        completion(.failure(NSError(domain: "VideoPlayerService", code: -4, userInfo: [NSLocalizedDescriptionKey: "无相册写入权限，请在系统设置中开启"])))
                    }
                    return
                }
                
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputURL)
                }) { success, error in
                    DispatchQueue.main.async {
                        self?.exportProgress = 1.0
                        self?.isExporting = false
                        if success {
                            completion(.success(outputURL))
                        } else {
                            completion(.failure(error ?? NSError(domain: "VideoPlayerService", code: -5, userInfo: [NSLocalizedDescriptionKey: "保存视频到相册失败"])))
                        }
                    }
                }
            }
        }
    }
    
    public func cancelExport() {
        activeExportSession?.cancelExport()
        exportTimer?.invalidate()
        exportTimer = nil
        activeExportSession = nil
        isExporting = false
    }
    
    deinit {
        cleanupPlayer()
    }
}
