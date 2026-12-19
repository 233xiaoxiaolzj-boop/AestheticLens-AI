import Foundation
import UIKit
import QuartzCore

/// 专业触觉马达管理器 (常驻复用 + 提前预热 Taptic Engine，实现类似原生相机与机械镜头的零延迟顿挫反馈)
public final class HapticEngine {
    public static let shared = HapticEngine()
    
    // 常驻复用的触觉发生器 (避免滑动时反复分配对象导致马达唤醒卡顿或丢震)
    private let tickGenerator = UIImpactFeedbackGenerator(style: .rigid)
    private let detentGenerator = UIImpactFeedbackGenerator(style: .medium)
    private let lightTapGenerator = UIImpactFeedbackGenerator(style: .light)
    private let shutterGenerator = UIImpactFeedbackGenerator(style: .heavy)
    private let notificationGenerator = UINotificationFeedbackGenerator()
    
    // 高频滑动微防抖 (防止极端高速甩动时马达过载变闷)
    private var lastTickTime: CFTimeInterval = 0
    private let minTickInterval: CFTimeInterval = 0.018 // ~55Hz 上限，每格 0.1x 清脆分明
    
    // 光学焦段关键节点 (滑过这些倍率时给予更沉稳的阻尼顿挫感，支持盲操回正)
    private let opticalDetents: [CGFloat] = [0.5, 1.0, 2.0, 3.0, 5.0, 10.0]
    
    private init() {}
    
    /// 手指接触变焦滚轮瞬间调用，提前唤醒 Taptic Engine 硬件消除首帧唤醒延迟
    public func prepareZoomDial() {
        DispatchQueue.main.async {
            self.tickGenerator.prepare()
            self.detentGenerator.prepare()
        }
    }
    
    /// 变焦每步进 0.1x 触发一次机械齿轮微震；经过 0.5x/1x/2x/3x/5x 关键焦段触发沉稳顿挫感
    public func playZoomStep(for displayZoom: CGFloat) {
        let now = CACurrentMediaTime()
        let isOpticalDetent = opticalDetents.contains { abs($0 - displayZoom) < 0.03 }
        
        // 关键光学节点即使在快速滑动中也强制响一次，普通 0.1x 齿格做 18ms 防过载节流
        if !isOpticalDetent && (now - lastTickTime) < minTickInterval {
            return
        }
        lastTickTime = now
        
        if isOpticalDetent {
            detentGenerator.impactOccurred(intensity: 0.88)
            detentGenerator.prepare()
        } else {
            tickGenerator.impactOccurred(intensity: 0.42)
            tickGenerator.prepare()
        }
    }
    
    /// 快捷焦段圆圈点击反馈
    public func playZoomPresetTap() {
        detentGenerator.impactOccurred(intensity: 0.72)
        detentGenerator.prepare()
    }
    
    /// 滤镜/模式轻触反馈
    public func playLightTap() {
        lightTapGenerator.impactOccurred(intensity: 0.65)
        lightTapGenerator.prepare()
    }
    
    /// 机械快门反馈
    public func playShutter() {
        shutterGenerator.impactOccurred(intensity: 0.95)
        shutterGenerator.prepare()
    }
    
    /// 最佳构图对准锁定 / 保存成功提示
    public func playSuccess() {
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }
    
    /// 取消或轻度警示反馈
    public func playCancel() {
        lightTapGenerator.impactOccurred(intensity: 0.5)
        lightTapGenerator.prepare()
    }
}
