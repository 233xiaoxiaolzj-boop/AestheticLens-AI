import Foundation
import UIKit
import SwiftUI
import AVFoundation
import CoreMedia
import CoreImage
import Combine

/// AVFoundation 相机底层管线服务 (v3.0 专业重构版)
/// 核心升级：
/// 1. 会话控制队列 / 专职变焦对焦队列 / 60fps 视频帧回调队列三轨解耦，杜绝变焦排队卡顿；
/// 2. 读取 virtualDeviceSwitchOverVideoZoomFactors 实现真多摄 0.5x~10.0x 精准换算与硬件平滑 ramp 变焦；
/// 3. 视频流零拷贝最新帧缓存给 AI 与端侧 Vision，彻底告别调用物理快门 takePhoto 导致卡死；
/// 4. 按 uniqueID 映射拍照回调字典，支持连拍绝不丢回调；补齐点击对焦测光、前置镜像、录音与切回三摄恢复。
public final class CameraManager: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    public static let shared = CameraManager()
    
    // 权限与运行状态
    @Published public var isAuthorized: Bool = false
    @Published public var isRunning: Bool = false
    @Published public var currentPosition: AVCaptureDevice.Position = .back
    
    // 对外展示的真实等效变焦倍率 (支持超广角 0.5x ~ 10.0x，单广角 1.0x ~ 10.0x)
    @Published public var currentZoom: CGFloat = 1.0
    @Published public var minZoom: CGFloat = 0.5
    @Published public var maxZoom: CGFloat = 10.0
    @Published public var hasUltraWide: Bool = true
    
    // 真实录像状态
    @Published public var isRecordingVideo: Bool = false
    @Published public var recordingSeconds: Int = 0
    private var recordingTimer: Timer?
    private var videoRecordingCompletion: ((URL?) -> Void)?
    
    public let captureSession = AVCaptureSession()
    
    // 三队列解耦：会话配置队列、高频变焦/对焦专用队列、60fps 视频流输出队列
    private let sessionQueue = DispatchQueue(label: "ai.aestheticlens.camera.session", qos: .userInitiated)
    private let zoomControlQueue = DispatchQueue(label: "ai.aestheticlens.camera.zoom", qos: .userInteractive)
    private let videoDataQueue = DispatchQueue(label: "ai.aestheticlens.camera.videoData", qos: .userInteractive)
    
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var currentVideoInput: AVCaptureDeviceInput?
    private var currentAudioInput: AVCaptureDeviceInput?
    private var currentCameraDevice: AVCaptureDevice?
    
    // 硬件倍率换算基准：三摄/双超广角设备上 1x 主摄对应底层 videoZoomFactor = 2.0，单摄为 1.0
    private var hardwareFactorFor1x: CGFloat = 1.0
    private var hardwareMinFactor: CGFloat = 1.0
    private var hardwareMaxFactor: CGFloat = 10.0
    
    // 变焦最新值合并槽 (Coalescing)：手指高速拖动时自动丢弃中间积压指令，永远执行最新目标
    private let zoomLock = NSLock()
    private var pendingDisplayZoom: CGFloat? = nil
    private var isApplyingZoom: Bool = false
    
    // 拍照回调按 uniqueID 独立映射，杜绝并发覆盖
    private let photoCallbacksLock = NSLock()
    private var photoCaptureCallbacks: [Int64: (UIImage?) -> Void] = [:]
    
    // 最新一帧内存缓存 (供 AI 抽帧与端侧 Vision 实时追踪，零物理快门延迟)
    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer? = nil
    private let snapshotCIContext = CIContext(options: [.useSoftwareRenderer: false])
    
    // 回调分发：Metal 实时渲染 + 端侧 Vision 实时构图追踪
    public var onFrameCaptured: ((CMSampleBuffer) -> Void)?
    public var onVisionPixelBuffer: ((CVPixelBuffer) -> Void)?
    
    public override init() {
        super.init()
        checkPermissions()
    }
    
    public func checkPermissions() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async {
                self.isAuthorized = true
            }
            setupSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.isAuthorized = granted
                    if granted {
                        self?.setupSession()
                    }
                }
            }
        default:
            DispatchQueue.main.async {
                self.isAuthorized = false
            }
        }
    }
    
    /// 统一发现最佳物理多摄组合 (切回后置时也能完美恢复三摄/双超广角)
    private func discoverBestCamera(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if position == .back {
            let deviceTypes: [AVCaptureDevice.DeviceType] = [
                .builtInTripleCamera,
                .builtInDualWideCamera,
                .builtInDualCamera,
                .builtInWideAngleCamera
            ]
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: deviceTypes,
                mediaType: .video,
                position: .back
            )
            if let best = discovery.devices.first {
                return best
            }
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }
    
    /// 计算并配置硬件倍率到用户等效倍率 (0.5x ~ 10.0x) 的映射关系
    private func configureZoomMapping(for device: AVCaptureDevice) {
        var factorFor1x: CGFloat = 1.0
        var ultraWideAvailable = false
        
        if device.deviceType == .builtInTripleCamera || device.deviceType == .builtInDualWideCamera {
            // Apple 官方多摄规范：第一个 switchOver 因子即为从超广角切换到 1x 主摄的硬件系数 (通常为 2.0)
            if let firstSwitch = device.virtualDeviceSwitchOverVideoZoomFactors.first {
                let val = CGFloat(truncating: firstSwitch)
                if val >= 1.5 {
                    factorFor1x = val
                    ultraWideAvailable = true
                }
            }
        }
        
        let hwMin = device.minAvailableVideoZoomFactor
        let hwMax = min(device.maxAvailableVideoZoomFactor, factorFor1x * 10.0)
        
        self.hardwareFactorFor1x = factorFor1x
        self.hardwareMinFactor = hwMin
        self.hardwareMaxFactor = hwMax
        
        // 默认以 1.0x 主摄起拍，避免三摄机一打开处于 0.5x 超广角畸变视角
        let initialHardwareZoom = max(hwMin, min(factorFor1x, hwMax))
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = initialHardwareZoom
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            print("[CameraManager] 初始化相机变焦与对焦配置失败: \(error)")
        }
        
        let displayMin = ((hwMin / factorFor1x) * 10.0).rounded() / 10.0
        let displayMax = ((hwMax / factorFor1x) * 10.0).rounded() / 10.0
        DispatchQueue.main.async {
            self.hasUltraWide = ultraWideAvailable
            self.minZoom = max(0.5, displayMin)
            self.maxZoom = max(5.0, min(10.0, displayMax))
            self.currentZoom = 1.0
        }
    }
    
    private func setupSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.captureSession.beginConfiguration()
            
            if self.captureSession.canSetSessionPreset(.photo) {
                self.captureSession.sessionPreset = .photo
            } else if self.captureSession.canSetSessionPreset(.high) {
                self.captureSession.sessionPreset = .high
            }
            
            guard let camera = self.discoverBestCamera(for: self.currentPosition),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  self.captureSession.canAddInput(input) else {
                self.captureSession.commitConfiguration()
                return
            }
            self.captureSession.addInput(input)
            self.currentVideoInput = input
            self.currentCameraDevice = camera
            
            // 可选挂载麦克风音频输入，确保录像带声音 (用户拒绝权限时静默跳过，绝不报错)
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio),
               let audioInput = try? AVCaptureDeviceInput(device: mic),
               self.captureSession.canAddInput(audioInput) {
                self.captureSession.addInput(audioInput)
                self.currentAudioInput = audioInput
            }
            
            // 配置视频帧输出至独立 videoDataQueue，不再堵塞 sessionQueue
            self.videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.setSampleBufferDelegate(self, queue: self.videoDataQueue)
            
            if self.captureSession.canAddOutput(self.videoOutput) {
                self.captureSession.addOutput(self.videoOutput)
            }
            self.updateVideoConnections(position: self.currentPosition)
            
            // 配置高画质照片输出
            if self.captureSession.canAddOutput(self.photoOutput) {
                self.captureSession.addOutput(self.photoOutput)
                self.photoOutput.isHighResolutionCaptureEnabled = true
            }
            
            // 配置视频录制输出
            if self.captureSession.canAddOutput(self.movieOutput) {
                self.captureSession.addOutput(self.movieOutput)
                if let conn = self.movieOutput.connection(with: .video), conn.isVideoOrientationSupported {
                    conn.videoOrientation = .portrait
                }
            }
            
            self.captureSession.commitConfiguration()
            
            // 必须在 commitConfiguration 后设置多摄初始 1.0x 物理焦段
            self.configureZoomMapping(for: camera)
            
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
                DispatchQueue.main.async {
                    self.isRunning = true
                }
            }
        }
    }
    
    private func updateVideoConnections(position: AVCaptureDevice.Position) {
        if let connection = self.videoOutput.connection(with: .video) {
            if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if connection.isVideoMirroringSupported {
                connection.isVideoMirrored = (position == .front)
            }
        }
        if let movieConn = self.movieOutput.connection(with: .video) {
            if movieConn.isVideoOrientationSupported {
                movieConn.videoOrientation = .portrait
            }
            if movieConn.isVideoMirroringSupported {
                movieConn.isVideoMirrored = (position == .front)
            }
        }
    }
    
    // MARK: - 丝滑无级变焦控制 (最新值合并防堆积 + 真多摄换算 + 硬件平滑推拉)
    
    /// 手指连续滑动 / 双指捏合专用：最新值合并，绝不堆积队列、绝不卡顿掉帧
    public func setZoomInteractive(factor displayFactor: CGFloat) {
        let clampedDisplay = max(minZoom, min(displayFactor, maxZoom))
        let roundedDisplay = (clampedDisplay * 10.0).rounded() / 10.0
        
        if Thread.isMainThread {
            if self.currentZoom != roundedDisplay {
                self.currentZoom = roundedDisplay
            }
        } else {
            DispatchQueue.main.async {
                if self.currentZoom != roundedDisplay {
                    self.currentZoom = roundedDisplay
                }
            }
        }
        
        zoomLock.lock()
        pendingDisplayZoom = clampedDisplay
        let shouldDispatch = !isApplyingZoom
        if shouldDispatch {
            isApplyingZoom = true
        }
        zoomLock.unlock()
        
        if shouldDispatch {
            drainPendingZoom()
        }
    }
    
    private func drainPendingZoom() {
        zoomControlQueue.async { [weak self] in
            guard let self = self else { return }
            while true {
                self.zoomLock.lock()
                guard let nextDisplay = self.pendingDisplayZoom else {
                    self.isApplyingZoom = false
                    self.zoomLock.unlock()
                    return
                }
                self.pendingDisplayZoom = nil
                self.zoomLock.unlock()
                
                guard let device = self.currentCameraDevice else { continue }
                let targetHardware = max(self.hardwareMinFactor, min(nextDisplay * self.hardwareFactorFor1x, self.hardwareMaxFactor))
                do {
                    try device.lockForConfiguration()
                    if device.isRampingVideoZoom {
                        device.cancelVideoZoomRamp()
                    }
                    device.videoZoomFactor = targetHardware
                    device.unlockForConfiguration()
                } catch {
                    // 忽略单帧锁冲突，继续消费最新值
                }
            }
        }
    }
    
    /// 兼容旧调用接口
    public func setZoom(factor: CGFloat) {
        setZoomInteractive(factor: factor)
    }
    
    /// 点击 0.5 / 1 / 2 / 3 / 5 快捷按钮专用：使用硬件 ramp 实现电影感顺滑推拉过渡
    public func rampZoom(to displayFactor: CGFloat, rate: Float = 10.0) {
        let clampedDisplay = max(minZoom, min(displayFactor, maxZoom))
        let roundedDisplay = (clampedDisplay * 10.0).rounded() / 10.0
        
        DispatchQueue.main.async {
            self.currentZoom = roundedDisplay
        }
        
        zoomControlQueue.async { [weak self] in
            guard let self = self, let device = self.currentCameraDevice else { return }
            let targetHardware = max(self.hardwareMinFactor, min(roundedDisplay * self.hardwareFactorFor1x, self.hardwareMaxFactor))
            do {
                try device.lockForConfiguration()
                if device.isRampingVideoZoom {
                    device.cancelVideoZoomRamp()
                }
                if abs(device.videoZoomFactor - targetHardware) > 0.02 {
                    device.ramp(toVideoZoomFactor: targetHardware, withRate: rate)
                } else {
                    device.videoZoomFactor = targetHardware
                }
                device.unlockForConfiguration()
            } catch {
                print("[CameraManager] 平滑变焦失败: \(error)")
            }
        }
    }
    
    // MARK: - 点击屏幕对焦与测光曝光 (Tap to Focus & Expose)
    public func focusAndExpose(at devicePoint: CGPoint) {
        zoomControlQueue.async { [weak self] in
            guard let self = self, let device = self.currentCameraDevice else { return }
            let clampedPoint = CGPoint(
                x: max(0.0, min(1.0, devicePoint.x)),
                y: max(0.0, min(1.0, devicePoint.y))
            )
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = clampedPoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = clampedPoint
                    device.exposureMode = .continuousAutoExposure
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                device.unlockForConfiguration()
            } catch {
                print("[CameraManager] 点击对焦失败: \(error)")
            }
        }
    }
    
    // MARK: - 切换前后摄像头 (切回后置自动恢复多摄能力)
    public func switchCamera() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let newPosition: AVCaptureDevice.Position = (self.currentPosition == .back) ? .front : .back
            guard let newCamera = self.discoverBestCamera(for: newPosition),
                  let newInput = try? AVCaptureDeviceInput(device: newCamera) else {
                return
            }
            
            self.captureSession.beginConfiguration()
            if let oldInput = self.currentVideoInput {
                self.captureSession.removeInput(oldInput)
            }
            if self.captureSession.canAddInput(newInput) {
                self.captureSession.addInput(newInput)
                self.currentVideoInput = newInput
                self.currentCameraDevice = newCamera
            } else if let oldInput = self.currentVideoInput, self.captureSession.canAddInput(oldInput) {
                self.captureSession.addInput(oldInput)
                self.captureSession.commitConfiguration()
                return
            }
            self.updateVideoConnections(position: newPosition)
            self.captureSession.commitConfiguration()
            
            self.configureZoomMapping(for: newCamera)
            DispatchQueue.main.async {
                self.currentPosition = newPosition
            }
        }
    }
    
    public func startSession() {
        sessionQueue.async { [weak self] in
            guard let self = self, !self.captureSession.isRunning else { return }
            self.captureSession.startRunning()
            DispatchQueue.main.async {
                self.isRunning = true
            }
        }
    }
    
    public func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self = self, self.captureSession.isRunning else { return }
            self.captureSession.stopRunning()
            DispatchQueue.main.async {
                self.isRunning = false
            }
        }
    }
    
    // MARK: - 零快门延迟：从视频流内存缓存抓一帧给 AI 分析 (绝不碰物理快门、绝不卡顿)
    public func capturePreviewSnapshotForAI(maxSide: CGFloat = 640.0, completion: @escaping (Data?) -> Void) {
        frameLock.lock()
        let buffer = self.latestPixelBuffer
        frameLock.unlock()
        
        guard let pixelBuffer = buffer else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let extent = ciImage.extent
            guard extent.width > 0, extent.height > 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let scale = min(maxSide / max(extent.width, extent.height), 1.0)
            let scaledImage = scale < 1.0
                ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                : ciImage
            
            guard let cgImage = self.snapshotCIContext.createCGImage(scaledImage, from: scaledImage.extent) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let uiImage = UIImage(cgImage: cgImage)
            // 控制体积在 50KB~120KB 之间，大幅加快跨国上传速度且远低于 200KB 限制
            let jpegData = uiImage.jpegData(compressionQuality: 0.58)
            DispatchQueue.main.async {
                completion(jpegData)
            }
        }
    }
    
    // MARK: - 原生最高画质拍照 (按 uniqueID 映射回调，支持连拍绝不冲突)
    public func takePhoto(completion: @escaping (UIImage?) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self = self, self.captureSession.isRunning else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let settings = AVCapturePhotoSettings()
            settings.isHighResolutionPhotoEnabled = true
            if self.photoOutput.maxPhotoQualityPrioritization == .quality {
                settings.photoQualityPrioritization = .quality
            }
            if let photoConn = self.photoOutput.connection(with: .video) {
                if photoConn.isVideoOrientationSupported {
                    photoConn.videoOrientation = .portrait
                }
                if photoConn.isVideoMirroringSupported {
                    photoConn.isVideoMirrored = (self.currentPosition == .front)
                }
            }
            
            self.photoCallbacksLock.lock()
            self.photoCaptureCallbacks[settings.uniqueID] = completion
            self.photoCallbacksLock.unlock()
            
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
    
    // MARK: - 真实视频录制开始与停止 (首次录制时按需申请麦克风权限)
    public func startRecordingVideo(completion: @escaping (URL?) -> Void) {
        let beginRecord: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.sessionQueue.async {
                guard !self.movieOutput.isRecording else { return }
                
                // 如果刚刚获批麦克风权限且尚未挂载音频输入，顺手补挂
                if self.currentAudioInput == nil,
                   AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                   let mic = AVCaptureDevice.default(for: .audio),
                   let audioInput = try? AVCaptureDeviceInput(device: mic) {
                    self.captureSession.beginConfiguration()
                    if self.captureSession.canAddInput(audioInput) {
                        self.captureSession.addInput(audioInput)
                        self.currentAudioInput = audioInput
                    }
                    self.captureSession.commitConfiguration()
                }
                
                self.videoRecordingCompletion = completion
                let tempDir = FileManager.default.temporaryDirectory
                let outputURL = tempDir.appendingPathComponent("Record_\(UUID().uuidString).mov")
                try? FileManager.default.removeItem(at: outputURL)
                
                if let conn = self.movieOutput.connection(with: .video) {
                    if conn.isVideoOrientationSupported {
                        conn.videoOrientation = .portrait
                    }
                    if conn.isVideoMirroringSupported {
                        conn.isVideoMirrored = (self.currentPosition == .front)
                    }
                }
                self.movieOutput.startRecording(to: outputURL, recordingDelegate: self)
                
                DispatchQueue.main.async {
                    self.isRecordingVideo = true
                    self.recordingSeconds = 0
                    self.recordingTimer?.invalidate()
                    self.recordingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                        self?.recordingSeconds += 1
                    }
                }
            }
        }
        
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                beginRecord()
            }
        } else {
            beginRecord()
        }
    }
    
    public func stopRecordingVideo() {
        sessionQueue.async { [weak self] in
            guard let self = self, self.movieOutput.isRecording else { return }
            self.movieOutput.stopRecording()
            DispatchQueue.main.async {
                self.isRecordingVideo = false
                self.recordingTimer?.invalidate()
                self.recordingTimer = nil
            }
        }
    }
    
    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (独立 videoDataQueue 60fps 零阻塞)
    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            frameLock.lock()
            self.latestPixelBuffer = pixelBuffer
            frameLock.unlock()
            
            self.onVisionPixelBuffer?(pixelBuffer)
        }
        self.onFrameCaptured?(sampleBuffer)
    }
    
    // MARK: - AVCapturePhotoCaptureDelegate
    public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        photoCallbacksLock.lock()
        let callback = photoCaptureCallbacks.removeValue(forKey: id)
        photoCallbacksLock.unlock()
        
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let image = UIImage(data: data) else {
            DispatchQueue.main.async { callback?(nil) }
            return
        }
        DispatchQueue.main.async { callback?(image) }
    }
    
    // MARK: - AVCaptureFileOutputRecordingDelegate
    public func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        let success = (error == nil)
        DispatchQueue.main.async { [weak self] in
            let cb = self?.videoRecordingCompletion
            self?.videoRecordingCompletion = nil
            cb?(success ? outputFileURL : nil)
        }
    }
}

/// 系统原生硬件直通预览层 (零延迟无滤镜直出与点击对焦坐标换算底座)
public struct CameraPreviewView: UIViewRepresentable {
    public init() {}
    
    public class VideoPreviewUIView: UIView {
        override public class var layerClass: AnyClass {
            AVCaptureVideoPreviewLayer.self
        }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
    
    public func makeUIView(context: Context) -> VideoPreviewUIView {
        let view = VideoPreviewUIView()
        view.backgroundColor = .black
        view.previewLayer.session = CameraManager.shared.captureSession
        view.previewLayer.videoGravity = .resizeAspectFill
        if let connection = view.previewLayer.connection, connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        return view
    }
    
    public func updateUIView(_ uiView: VideoPreviewUIView, context: Context) {
        if uiView.previewLayer.session !== CameraManager.shared.captureSession {
            uiView.previewLayer.session = CameraManager.shared.captureSession
        }
    }
}
