import Foundation
import CoreMotion
import Combine

/// 60Hz CoreMotion 设备姿态解算服务
/// 仅由需要实时水平仪/构图解算的轻量独立子视图订阅，主取景器绝不订阅此对象，避免 60fps 全量重绘。
public final class MotionManager: ObservableObject {
    public static let shared = MotionManager()
    
    private let motionManager = CMMotionManager()
    
    // 发布给独立水平仪 HUD 与构图引擎的实时数据
    @Published public var pitchDegrees: Double = 0.0
    @Published public var rollDegrees: Double = 0.0
    @Published public var yawDegrees: Double = 0.0
    @Published public var isLevel: Bool = false
    
    // 判定水平状态的标准误差阈值 (< 1.0° 舒适绿灯锁准)
    private let levelThresholdDeg: Double = 1.0
    
    public init() {
        startDeviceMotionUpdates()
    }
    
    public func startDeviceMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else {
            print("[MotionManager] 模拟器或硬件不支持 DeviceMotion")
            return
        }
        
        // 30Hz 平衡刷新率 (兼顾丝滑动画与省电低发热，避免过度抢占主线程)
        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] (motion, error) in
            guard let self = self, let motion = motion, error == nil else { return }
            
            // 竖屏手持姿态转换：竖直握持时 gravity.y ≈ -1, gravity.x ≈ 0, gravity.z ≈ 0
            // Roll (左右歪斜角)：水平端正时为 0°
            let g = motion.gravity
            let rollRad = atan2(g.x, -g.y)
            let rollDeg = rollRad * (180.0 / .pi)
            
            // Pitch (前后仰俯角)：手机垂直立正时为 0°，镜头向上仰为正，向下俯为负
            let pitchRad = asin(max(-1.0, min(1.0, g.z)))
            let pitchDeg = -pitchRad * (180.0 / .pi)
            
            let yawDeg = motion.attitude.yaw * (180.0 / .pi)
            
            self.pitchDegrees = pitchDeg
            self.rollDegrees = rollDeg
            self.yawDegrees = yawDeg
            
            // 竖屏左右翻滚误差在 1.0° 内视为地平线平直
            self.isLevel = abs(rollDeg) < self.levelThresholdDeg
        }
    }
    
    public func stopDeviceMotionUpdates() {
        motionManager.stopDeviceMotionUpdates()
    }
}
