import Foundation
import SwiftUI
import Vision
import CoreMotion
import CoreVideo
import QuartzCore
import Combine

/// 实时构图引导状态枚举
public enum RealtimeGuidanceState: Equatable {
    case inactive       // 未启用 AI 构图
    case tracking       // 端侧 Vision 实时识别主体 + 陀螺仪同步指挥中
    case aligned        // 主体落入黄金位置 + 机身水平，已移动到最佳构图位置
}

/// 云端高阶美学顾问异步状态 (完全非阻塞，绝不卡死预览与快门)
public enum CloudAdvisorStatus: Equatable {
    case idle
    case analyzing      // 后台静默连线云端大模型中，可随时取消
    case ready          // 云端美学点评与推荐滤镜已送达
    case fallbackLocal  // 弱网/超时，端侧视觉引擎持续独立运行
}

/// 灵瞳 AI 实时构图指挥引擎 (v3.0：端侧 Vision 真主体识别 + CoreMotion 水平融合 + 云端异步增强 + 随时一键取消)
public final class RealtimeCompositionEngine: ObservableObject {
    public static let shared = RealtimeCompositionEngine()
    
    // MARK: - 实时 HUD 状态
    @Published public var state: RealtimeGuidanceState = .inactive
    @Published public var cloudStatus: CloudAdvisorStatus = .idle
    @Published public var currentTip: String = ""
    @Published public var cloudCoachNote: String? = nil
    @Published public var recommendedFilterPreset: FilterPreset? = nil
    @Published public var alignmentProgress: Double = 0.0
    @Published public var isAligned: Bool = false
    
    // 识别到的真实主体信息 (UIKit 归一化坐标: 左上为 (0,0), 右下为 (1,1))
    @Published public var subjectBox: CGRect? = nil
    @Published public var subjectLabel: String = "主体"
    @Published public var liveSubjectCenter: CGPoint = CGPoint(x: 0.5, y: 0.5)
    
    // 动态黄金构图目标 (归一化坐标)
    @Published public var targetCropBox: CropBox = CropBox(ymin: 0.14, xmin: 0.14, ymax: 0.86, xmax: 0.86)
    @Published public var targetAnchor: CGPoint = CGPoint(x: 0.5, y: 0.42)
    
    // MARK: - 底层与线程控制
    private let visionQueue = DispatchQueue(label: "ai.aestheticlens.vision.tracker", qos: .userInitiated)
    private let motionManager = MotionManager.shared
    private let apiClient = APIClient.shared
    
    // 每次开启/取消递增的会话令牌，保证已取消的旧回调绝对不会复活界面
    private var activeSessionID: UUID = UUID()
    
    // Vision 节流与平滑状态
    private let processingLock = NSLock()
    private var isProcessingVisionFrame: Bool = false
    private var lastVisionTimestamp: CFTimeInterval = 0
    private let visionMinInterval: CFTimeInterval = 0.085 // ~12Hz 端侧实时追踪，流畅且极低发热
    
    private var smoothedSubjectCenter: CGPoint? = nil
    private var smoothedSubjectSize: CGSize? = nil
    private var alignedStableFrames: Int = 0
    private var hasTriggeredLockHaptic: Bool = false
    private var cloudSuggestedAnchor: CGPoint? = nil
    
    private init() {}
    
    // MARK: - 开启 AI 实时构图 (0ms 启动端侧 Vision + 异步非阻塞连线云端)
    public func startRealtimeGuidance(cameraManager: CameraManager = .shared) {
        // 先彻底取消上一次残留任务
        apiClient.cancelCompositionRequest()
        
        let newSession = UUID()
        activeSessionID = newSession
        
        smoothedSubjectCenter = nil
        smoothedSubjectSize = nil
        alignedStableFrames = 0
        hasTriggeredLockHaptic = false
        cloudSuggestedAnchor = nil
        
        DispatchQueue.main.async {
            self.state = .tracking
            self.isAligned = false
            self.alignmentProgress = 0.15
            self.subjectBox = nil
            self.cloudCoachNote = nil
            self.recommendedFilterPreset = nil
            self.currentTip = "正在识别画面主体，请对准拍摄对象..."
            self.targetCropBox = CropBox(ymin: 0.14, xmin: 0.14, ymax: 0.86, xmax: 0.86)
            self.targetAnchor = CGPoint(x: 0.5, y: 0.42)
        }
        
        // 1. 立即挂载端侧 Apple Vision 帧回调 (0 延迟实时看见画面里的主体)
        cameraManager.onVisionPixelBuffer = { [weak self] pixelBuffer in
            self?.enqueueVisionFrame(pixelBuffer, sessionID: newSession)
        }
        
        // 2. 后台异步抓一帧轻量化 640px 视频帧发给云端大模型 (绝不调 takePhoto，绝不阻塞预览)
        requestCloudAdvisor(cameraManager: cameraManager, sessionID: newSession)
    }
    
    /// 仅刷新一次云端美学建议 (不影响端侧实时追踪)
    public func refreshCloudAdvisor(cameraManager: CameraManager = .shared) {
        guard state != .inactive else { return }
        requestCloudAdvisor(cameraManager: cameraManager, sessionID: activeSessionID)
    }
    
    /// 随时一键取消 AI 调用并彻底关闭构图引导，0ms 恢复正常纯相机
    public func cancelAndClose(cameraManager: CameraManager = .shared) {
        activeSessionID = UUID()
        apiClient.cancelCompositionRequest()
        cameraManager.onVisionPixelBuffer = nil
        
        smoothedSubjectCenter = nil
        smoothedSubjectSize = nil
        alignedStableFrames = 0
        hasTriggeredLockHaptic = false
        cloudSuggestedAnchor = nil
        
        DispatchQueue.main.async {
            self.state = .inactive
            self.cloudStatus = .idle
            self.isAligned = false
            self.currentTip = ""
            self.cloudCoachNote = nil
            self.recommendedFilterPreset = nil
            self.subjectBox = nil
            self.alignmentProgress = 0.0
        }
    }
    
    /// 仅取消正在转圈的云端请求，保留端侧实时构图继续工作
    public func cancelCloudRequestOnly() {
        apiClient.cancelCompositionRequest()
        DispatchQueue.main.async {
            if self.cloudStatus == .analyzing {
                self.cloudStatus = .fallbackLocal
            }
        }
    }
    
    // MARK: - 后台非阻塞云端 Qwen-VL 美学顾问
    private func requestCloudAdvisor(cameraManager: CameraManager, sessionID: UUID) {
        DispatchQueue.main.async {
            guard self.activeSessionID == sessionID, self.state != .inactive else { return }
            self.cloudStatus = .analyzing
        }
        
        cameraManager.capturePreviewSnapshotForAI(maxSide: 640.0) { [weak self] jpegData in
            guard let self = self, self.activeSessionID == sessionID, self.state != .inactive else { return }
            
            let payloadBase64 = jpegData?.base64EncodedString() ?? "dGVzdF9iYXNlNjQ="
            let pitch = self.motionManager.pitchDegrees
            let roll = self.motionManager.rollDegrees
            
            self.apiClient.fetchCompositionGuidance(
                pitch: pitch,
                roll: roll,
                imageBase64: payloadBase64
            ) { [weak self] result in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    // 二次校验会话代数：如果用户已经点过取消，彻底丢弃结果，绝不复活
                    guard self.activeSessionID == sessionID, self.state != .inactive else { return }
                    
                    switch result {
                    case .success(let data):
                        let guidance = data.compositionGuidance
                        self.targetCropBox = guidance.suggestedCropBox
                        let anchorX = max(0.30, min(0.70, (guidance.suggestedCropBox.xmin + guidance.suggestedCropBox.xmax) / 2.0))
                        let anchorY = max(0.30, min(0.62, (guidance.suggestedCropBox.ymin + guidance.suggestedCropBox.ymax) / 2.0))
                        self.cloudSuggestedAnchor = CGPoint(x: anchorX, y: anchorY)
                        self.targetAnchor = CGPoint(x: anchorX, y: anchorY)
                        self.cloudCoachNote = "\(data.sceneAnalysis.sceneLabelZh) · \(guidance.coachTip)"
                        
                        // 根据云端推荐解析出标准滤镜，交给用户一键采纳而不是强行切走
                        let preset = FilterCatalog.resolve(idOrName: data.filterRecommendation.recommendedLutId)
                        let resolved = preset.isOriginal
                            ? FilterCatalog.resolve(idOrName: data.filterRecommendation.presetNameZh)
                            : preset
                        if !resolved.isOriginal {
                            self.recommendedFilterPreset = resolved
                        }
                        self.cloudStatus = .ready
                        
                    case .failure(let error):
                        if (error as? URLError)?.code == .cancelled {
                            self.cloudStatus = .idle
                        } else {
                            // 弱网或超时：云端退居幕后，端侧 Vision 继续毫无卡顿地实时指挥
                            self.cloudStatus = .fallbackLocal
                        }
                    }
                }
            }
        }
    }
    
    // MARK: - 端侧 Apple Vision 12Hz 实时主体追踪与动作同步指挥
    private func enqueueVisionFrame(_ pixelBuffer: CVPixelBuffer, sessionID: UUID) {
        let now = CACurrentMediaTime()
        processingLock.lock()
        if isProcessingVisionFrame || (now - lastVisionTimestamp) < visionMinInterval {
            processingLock.unlock()
            return
        }
        isProcessingVisionFrame = true
        lastVisionTimestamp = now
        processingLock.unlock()
        
        visionQueue.async { [weak self] in
            defer {
                if let self = self {
                    self.processingLock.lock()
                    self.isProcessingVisionFrame = false
                    self.processingLock.unlock()
                }
            }
            guard let self = self, self.activeSessionID == sessionID else { return }
            self.analyzePixelBufferWithVision(pixelBuffer, sessionID: sessionID)
        }
    }
    
    private func analyzePixelBufferWithVision(_ pixelBuffer: CVPixelBuffer, sessionID: UUID) {
        // 视频连接已设为 .portrait，此处直接使用 .up 方向读取
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        
        let faceReq = VNDetectFaceRectanglesRequest()
        let saliencyReq = VNGenerateAttentionBasedSaliencyImageRequest()
        
        do {
            try handler.perform([faceReq, saliencyReq])
        } catch {
            return
        }
        
        var detectedUIKitBox: CGRect? = nil
        var isFace = false
        
        // 1. 优先锁定画面里最大的人脸作为视觉核心
        if let faces = faceReq.results,
           let mainFace = faces.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }) {
            let b = mainFace.boundingBox
            // Vision 坐标系左下角为原点 -> 转换为 SwiftUI/UIKit 左上角原点
            detectedUIKitBox = CGRect(
                x: b.origin.x,
                y: 1.0 - b.origin.y - b.size.height,
                width: b.size.width,
                height: b.size.height
            )
            isFace = true
        }
        // 2. 无人脸时，自动提取神经网络注意力显著性主体 (静物、美食、建筑、宠物、风景焦点)
        else if let saliency = saliencyReq.results?.first,
                let salientObj = saliency.salientObjects?.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }) {
            let b = salientObj.boundingBox
            detectedUIKitBox = CGRect(
                x: b.origin.x,
                y: 1.0 - b.origin.y - b.size.height,
                width: b.size.width,
                height: b.size.height
            )
            isFace = false
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.activeSessionID == sessionID, self.state != .inactive else { return }
            self.updateGuidanceFromVision(box: detectedUIKitBox, isFace: isFace)
        }
    }
    
    /// 根据真实主体位置 + 大小 + 机身水平角，计算实时物理移动指令
    private func updateGuidanceFromVision(box: CGRect?, isFace: Bool) {
        let rollDeg = motionManager.rollDegrees
        let absRoll = abs(rollDeg)
        
        // 如果画面极为空旷未识别出明确主体，退回到水平与构图居中提示
        guard let rawBox = box else {
            self.subjectBox = nil
            self.alignedStableFrames = 0
            if self.isAligned {
                self.isAligned = false
                self.state = .tracking
                self.hasTriggeredLockHaptic = false
            }
            if absRoll > 2.5 {
                self.currentTip = rollDeg > 0 ? "向左微旋摆正地平线" : "向右微旋摆正地平线"
                self.alignmentProgress = max(0.2, 1.0 - absRoll / 15.0)
            } else {
                self.currentTip = "将拍摄主体移入黄金参考框内"
                self.alignmentProgress = 0.35
            }
            return
        }
        
        let rawCenter = CGPoint(x: rawBox.midX, y: rawBox.midY)
        let rawSize = rawBox.size
        
        // 指数移动平均 (EMA) 平滑滤波，防止主体框边缘抖动导致提示闪烁
        let alpha: CGFloat = 0.32
        let smoothCenter: CGPoint
        let smoothSize: CGSize
        if let prevC = smoothedSubjectCenter, let prevS = smoothedSubjectSize {
            smoothCenter = CGPoint(
                x: prevC.x * (1.0 - alpha) + rawCenter.x * alpha,
                y: prevC.y * (1.0 - alpha) + rawCenter.y * alpha
            )
            smoothSize = CGSize(
                width: prevS.width * (1.0 - alpha) + rawSize.width * alpha,
                height: prevS.height * (1.0 - alpha) + rawSize.height * alpha
            )
        } else {
            smoothCenter = rawCenter
            smoothSize = rawSize
        }
        smoothedSubjectCenter = smoothCenter
        smoothedSubjectSize = smoothSize
        
        self.subjectBox = CGRect(
            x: smoothCenter.x - smoothSize.width / 2.0,
            y: smoothCenter.y - smoothSize.height / 2.0,
            width: smoothSize.width,
            height: smoothSize.height
        )
        self.subjectLabel = isFace ? "人像主体" : "画面主体"
        self.liveSubjectCenter = smoothCenter
        
        // 动态挑选最自然且最近的黄金目标锚点：
        // 人像偏好上三分线 (y ≈ 0.35)，根据当前位置就近吸附左三分(0.36)/居中(0.50)/右三分(0.64)，不强迫大幅走动
        let anchor: CGPoint
        if let cloudAnchor = cloudSuggestedAnchor, !isFace {
            anchor = cloudAnchor
        } else if isFace {
            let bestX: CGFloat
            if smoothCenter.x < 0.41 {
                bestX = 0.36
            } else if smoothCenter.x > 0.59 {
                bestX = 0.64
            } else {
                bestX = 0.50
            }
            anchor = CGPoint(x: bestX, y: 0.35)
        } else {
            let bestX: CGFloat = smoothCenter.x < 0.40 ? 0.35 : (smoothCenter.x > 0.60 ? 0.65 : 0.50)
            let bestY: CGFloat = smoothCenter.y < 0.42 ? 0.38 : 0.50
            anchor = CGPoint(x: bestX, y: bestY)
        }
        self.targetAnchor = anchor
        
        // 物理偏差计算 (单位: 归一化画面比例)
        // dx > 0 表示主体在目标左边 -> 镜头需要向左移才能把主体放进目标点
        // dy > 0 表示主体在目标上边 -> 镜头需要向上抬才能把主体往下放到目标点
        let dx = anchor.x - smoothCenter.x
        let dy = anchor.y - smoothCenter.y
        let dist = hypot(dx, dy)
        
        // 主体大小是否合理 (人脸宽度 0.11~0.52；普通主体面积 0.05~0.68)
        let subjectTooSmall = isFace ? (smoothSize.width < 0.11) : (smoothSize.width * smoothSize.height < 0.05)
        let subjectTooLarge = isFace ? (smoothSize.width > 0.55) : (smoothSize.width * smoothSize.height > 0.70)
        
        // 计算综合吻合度 (0.0 ~ 1.0)
        let posScore = max(0.0, 1.0 - Double(dist) / 0.38)
        let levelScore = max(0.0, 1.0 - absRoll / 12.0)
        let scalePenalty = (subjectTooSmall || subjectTooLarge) ? 0.22 : 0.0
        self.alignmentProgress = max(0.05, min(1.0, posScore * 0.72 + levelScore * 0.28 - scalePenalty))
        
        // 就位判定阈值：中心落入 7.5% 黄金圈 + 机身歪斜 < 2.6° + 距离适中
        let positionReady = dist < 0.075
        let levelReady = absRoll < 2.6
        let distanceReady = !subjectTooSmall && !subjectTooLarge
        
        if positionReady && levelReady && distanceReady {
            alignedStableFrames += 1
            if alignedStableFrames >= 3 {
                if !isAligned {
                    self.isAligned = true
                    self.state = .aligned
                    self.currentTip = "已移动到最佳构图位置，可以直接按快门"
                    if !hasTriggeredLockHaptic {
                        hasTriggeredLockHaptic = true
                        HapticEngine.shared.playSuccess()
                    }
                }
            } else {
                self.currentTip = "马上到位，稳住镜头..."
            }
        } else {
            alignedStableFrames = 0
            if isAligned {
                self.isAligned = false
                self.state = .tracking
                self.hasTriggeredLockHaptic = false
            }
            
            // 按用户最容易执行的直观优先级，实时给出清晰动作方向
            if absRoll > 3.2 {
                self.currentTip = rollDeg > 0 ? "向左微旋摆正水平" : "向右微旋摆正水平"
            } else if abs(dx) >= abs(dy) && abs(dx) > 0.065 {
                self.currentTip = dx > 0 ? "◂ 镜头向左微移" : "▸ 镜头向右微移"
            } else if abs(dy) > 0.065 {
                self.currentTip = dy > 0 ? "▴ 镜头微向上抬" : "▾ 镜头微向下压"
            } else if subjectTooSmall {
                self.currentTip = "▲ 向前靠近一步或拉近焦段"
            } else if subjectTooLarge {
                self.currentTip = "▼ 向后退一步留出画面呼吸感"
            } else {
                self.currentTip = "接近最佳位置，轻轻稳住..."
            }
        }
    }
}
