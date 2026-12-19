import SwiftUI

/// 苹果原生相机同款丝滑变焦刻度盘 (独立子视图隔离重绘 + Canvas 高帧率渲染 + Taptic Engine 机械马达每 0.1x 响应)
public struct ZoomDialControl: View {
    @ObservedObject private var cameraManager = CameraManager.shared
    
    @State private var isDialExpanded: Bool = false
    @State private var isDragging: Bool = false
    @State private var dragAnchorZoom: CGFloat = 1.0
    @State private var lastHapticStepIndex: Int = 10
    @State private var autoCollapseWorkItem: DispatchWorkItem? = nil
    
    // 每个 0.1x 刻度的精确屏幕间距 (Canvas 绘制与拖拽换算完全使用同一个常量，绝不错位)
    private let ptPerTenth: CGFloat = 8.0
    
    public init() {}
    
    private var presetFactors: [CGFloat] {
        var list: [CGFloat] = []
        if cameraManager.hasUltraWide && cameraManager.minZoom <= 0.55 {
            list.append(0.5)
        }
        list.append(1.0)
        if cameraManager.maxZoom >= 2.0 { list.append(2.0) }
        if cameraManager.maxZoom >= 3.0 { list.append(3.0) }
        if cameraManager.maxZoom >= 5.0 { list.append(5.0) }
        return list
    }
    
    public var body: some View {
        ZStack {
            if isDialExpanded {
                expandedDialView
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                compactPresetRow
                    .transition(.opacity.combined(with: .scale(scale: 1.02)))
            }
        }
        .frame(height: 68)
        // 统一外层 DragGesture：允许手指从常态圆圈无缝直接滑进展开态刻度盘，无需抬手重拖
        .highPriorityGesture(
            DragGesture(minimumDistance: 5)
                .onChanged { value in
                    autoCollapseWorkItem?.cancel()
                    if !isDragging {
                        isDragging = true
                        dragAnchorZoom = cameraManager.currentZoom
                        lastHapticStepIndex = Int((cameraManager.currentZoom * 10.0).rounded())
                        HapticEngine.shared.prepareZoomDial()
                        if !isDialExpanded {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                                isDialExpanded = true
                            }
                        }
                    }
                    applyDragTranslation(value.translation.width)
                }
                .onEnded { _ in
                    isDragging = false
                    dragAnchorZoom = cameraManager.currentZoom
                    scheduleAutoCollapse()
                }
        )
    }
    
    // MARK: - 1. 常态：苹果经典焦段圆圈栏
    private var compactPresetRow: some View {
        HStack(spacing: 10) {
            ForEach(presetFactors, id: \.self) { factor in
                let isSelected = isPresetSelected(factor)
                Button(action: {
                    HapticEngine.shared.playZoomPresetTap()
                    cameraManager.rampZoom(to: factor, rate: 10.0)
                }) {
                    Text(buttonLabel(for: factor, isSelected: isSelected))
                        .font(.system(size: isSelected ? 12 : 11, weight: isSelected ? .bold : .semibold, design: .rounded))
                        .foregroundColor(isSelected ? Color(red: 1.0, green: 0.84, blue: 0.35) : .white)
                        .frame(width: isSelected ? 36 : 30, height: isSelected ? 36 : 30)
                        .background(Color.black.opacity(isSelected ? 0.65 : 0.42))
                        .clipShape(Circle())
                        .overlay(
                            Circle()
                                .stroke(isSelected ? Color(red: 1.0, green: 0.84, blue: 0.35) : Color.clear, lineWidth: 1.4)
                        )
                }
                .contentShape(Circle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.42))
        .clipShape(Capsule())
    }
    
    // MARK: - 2. 展开态：Canvas 高帧率机械刻度盘 (0.1x 精确步进 + 光学节点加粗)
    private var expandedDialView: some View {
        VStack(spacing: 3) {
            Text(String(format: "%.1f×", cameraManager.currentZoom))
                .font(.system(size: 15, weight: .bold, design: .monospaced))
                .foregroundColor(Color(red: 1.0, green: 0.86, blue: 0.38))
                .shadow(color: Color.black.opacity(0.85), radius: 2, x: 0, y: 1)
            
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.black.opacity(0.62))
                    .frame(height: 44)
                
                // 使用 Metal 硬件加速 Canvas 绘制全部刻度，拖动 120fps 零掉帧
                Canvas { context, size in
                    let centerX = size.width / 2.0
                    let baselineY = size.height - 6.0
                    let minIdx = Int((cameraManager.minZoom * 10.0).rounded())
                    let maxIdx = Int((cameraManager.maxZoom * 10.0).rounded())
                    let currentTenths = cameraManager.currentZoom * 10.0
                    
                    for idx in minIdx...maxIdx {
                        let dx = (CGFloat(idx) - currentTenths) * ptPerTenth
                        let x = centerX + dx
                        if x < -12 || x > size.width + 12 { continue }
                        
                        // 两端柔和弧面淡出
                        let edgeDist = abs(x - centerX) / (size.width * 0.5)
                        let edgeAlpha = max(0.0, min(1.0, 1.0 - pow(edgeDist, 2.2)))
                        if edgeAlpha <= 0.02 { continue }
                        
                        let isMajor = (idx == 5) || (idx % 10 == 0)
                        let isHalf = (idx % 5 == 0) && !isMajor
                        
                        let tickHeight: CGFloat = isMajor ? 16.0 : (isHalf ? 11.0 : 6.5)
                        let tickWidth: CGFloat = isMajor ? 1.8 : (isHalf ? 1.3 : 1.0)
                        let tickOpacity: Double = (isMajor ? 0.95 : (isHalf ? 0.72 : 0.38)) * edgeAlpha
                        
                        let rect = CGRect(
                            x: x - tickWidth / 2.0,
                            y: baselineY - tickHeight,
                            width: tickWidth,
                            height: tickHeight
                        )
                        context.fill(Path(roundedRect: rect, cornerRadius: 0.5), with: .color(Color.white.opacity(tickOpacity)))
                        
                        if isMajor {
                            let labelStr = idx == 5 ? ".5" : "\(idx / 10)"
                            let resolvedText = context.resolve(
                                Text(labelStr)
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(Color.white.opacity(0.85 * edgeAlpha))
                            )
                            context.draw(resolvedText, at: CGPoint(x: x, y: 8.5), anchor: .center)
                        }
                    }
                }
                .frame(height: 44)
                .clipped()
                
                // 中央亮黄色指示指针
                VStack(spacing: 0) {
                    Image(systemName: "arrowtriangle.down.fill")
                        .font(.system(size: 7))
                        .foregroundColor(Color(red: 1.0, green: 0.86, blue: 0.38))
                    Rectangle()
                        .fill(Color(red: 1.0, green: 0.86, blue: 0.38))
                        .frame(width: 2.0, height: 22)
                        .cornerRadius(1)
                }
                .allowsHitTesting(false)
            }
            .frame(height: 44)
            .padding(.horizontal, 22)
        }
    }
    
    // MARK: - 精确步进换算 + Taptic Engine 每格马达响应
    private func applyDragTranslation(_ translationX: CGFloat) {
        let deltaTenths = -translationX / ptPerTenth
        let rawZoom = dragAnchorZoom + deltaTenths * 0.1
        let clamped = max(cameraManager.minZoom, min(cameraManager.maxZoom, rawZoom))
        let roundedZoom = (clamped * 10.0).rounded() / 10.0
        let newStepIndex = Int((roundedZoom * 10.0).rounded())
        
        // 只要跨过 0.1x 刻度，立即触发马达震动反馈 (光学整倍节点自动升级沉稳顿挫感)
        if newStepIndex != lastHapticStepIndex {
            lastHapticStepIndex = newStepIndex
            HapticEngine.shared.playZoomStep(for: roundedZoom)
        }
        
        // 连续传入浮点倍率给相机最新值合并队列，画面如黄油般丝滑无卡顿
        cameraManager.setZoomInteractive(factor: clamped)
    }
    
    private func scheduleAutoCollapse() {
        autoCollapseWorkItem?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                isDialExpanded = false
            }
        }
        autoCollapseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }
    
    private func isPresetSelected(_ factor: CGFloat) -> Bool {
        guard let nearest = presetFactors.min(by: { abs($0 - cameraManager.currentZoom) < abs($1 - cameraManager.currentZoom) }) else {
            return false
        }
        return nearest == factor
    }
    
    private func buttonLabel(for factor: CGFloat, isSelected: Bool) -> String {
        if isSelected {
            if abs(cameraManager.currentZoom - factor) >= 0.08 {
                return String(format: "%.1f×", cameraManager.currentZoom)
            }
            return factor == 0.5 ? ".5×" : String(format: "%.0f×", factor)
        }
        return factor == 0.5 ? ".5" : String(format: "%.0f", factor)
    }
}
