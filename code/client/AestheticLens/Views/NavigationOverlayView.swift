import SwiftUI

/// 空间机位实时导航与主体追踪 HUD (端侧 Vision 主体框 + 目标黄金锚点 + 实时移动指引 + 最佳位置翠绿锁定)
public struct NavigationOverlayView: View {
    @ObservedObject private var engine = RealtimeCompositionEngine.shared
    
    @State private var pulseScale: CGFloat = 1.0
    
    public init() {}
    
    public var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            
            if engine.state != .inactive {
                let isLocked = engine.isAligned
                let crop = engine.targetCropBox
                let boxW = (crop.xmax - crop.xmin) * w
                let boxH = (crop.ymax - crop.ymin) * h
                let boxCenterX = (crop.xmin + crop.xmax) / 2.0 * w
                let boxCenterY = (crop.ymin + crop.ymax) / 2.0 * h
                
                let targetX = engine.targetAnchor.x * w
                let targetY = engine.targetAnchor.y * h
                let liveX = engine.liveSubjectCenter.x * w
                let liveY = engine.liveSubjectCenter.y * h
                
                ZStack {
                    // 1. 三分法淡雅辅助线 (仅构图指挥激活时显示，帮助一眼理解黄金交点)
                    RuleOfThirdsGridShape()
                        .stroke(Color.white.opacity(isLocked ? 0.25 : 0.14), lineWidth: 0.6)
                    
                    // 2. AR 黄金构图参考框 (锁定后转为高亮翠绿实线带柔光)
                    ZStack {
                        if isLocked {
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color(red: 0.0, green: 0.95, blue: 0.48).opacity(0.32), lineWidth: 8)
                                .blur(radius: 6)
                                .frame(width: boxW, height: boxH)
                                .scaleEffect(pulseScale)
                        }
                        
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(
                                isLocked ? Color(red: 0.0, green: 0.95, blue: 0.48) : Color(red: 1.0, green: 0.85, blue: 0.32).opacity(0.65),
                                style: StrokeStyle(lineWidth: isLocked ? 2.2 : 1.2, dash: isLocked ? [] : [6, 5])
                            )
                            .frame(width: boxW, height: boxH)
                        
                        CornerBrackets(width: boxW, height: boxH)
                            .stroke(
                                isLocked ? Color(red: 0.0, green: 0.95, blue: 0.48) : Color.white.opacity(0.85),
                                lineWidth: 2.2
                            )
                    }
                    .position(x: boxCenterX, y: boxCenterY)
                    .animation(.spring(response: 0.3, dampingFraction: 0.78), value: isLocked)
                    
                    // 3. 端侧 Vision 实时追踪到的主体框 (跟随你的移动真实游动)
                    if let sub = engine.subjectBox {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(
                                isLocked ? Color(red: 0.0, green: 0.95, blue: 0.48).opacity(0.9) : Color.white.opacity(0.75),
                                lineWidth: 1.5
                            )
                            .frame(width: max(28, sub.width * w), height: max(28, sub.height * h))
                            .position(x: sub.midX * w, y: sub.midY * h)
                            .animation(.interactiveSpring(response: 0.14, dampingFraction: 0.82), value: sub)
                    }
                    
                    // 4. 黄金目标圆环 (Target Halo) + 主体中心圆点 + 磁吸引导线
                    ZStack {
                        Circle()
                            .stroke(
                                isLocked ? Color(red: 0.0, green: 0.95, blue: 0.48) : Color(red: 1.0, green: 0.85, blue: 0.32).opacity(0.85),
                                lineWidth: 2.0
                            )
                            .frame(width: isLocked ? 34 : 26, height: isLocked ? 34 : 26)
                            .position(x: targetX, y: targetY)
                        
                        if engine.subjectBox != nil {
                            if !isLocked {
                                Path { path in
                                    path.move(to: CGPoint(x: liveX, y: liveY))
                                    path.addLine(to: CGPoint(x: targetX, y: targetY))
                                }
                                .stroke(Color.white.opacity(0.5), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                            }
                            
                            Circle()
                                .fill(isLocked ? Color(red: 0.0, green: 0.95, blue: 0.48) : Color.white)
                                .frame(width: 10, height: 10)
                                .shadow(color: isLocked ? Color.green : Color.black.opacity(0.6), radius: 4)
                                .position(x: liveX, y: liveY)
                                .animation(.interactiveSpring(response: 0.14, dampingFraction: 0.82), value: engine.liveSubjectCenter)
                        }
                    }
                    
                    // 5. 顶部实时动作指挥胶囊 (同步显示端侧动作指令 + 云端美学附加建议)
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            if isLocked {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundColor(Color(red: 0.0, green: 0.95, blue: 0.48))
                            } else {
                                ZStack {
                                    Circle()
                                        .stroke(Color.white.opacity(0.2), lineWidth: 2)
                                        .frame(width: 16, height: 16)
                                    Circle()
                                        .trim(from: 0, to: CGFloat(engine.alignmentProgress))
                                        .stroke(Color(red: 1.0, green: 0.85, blue: 0.32), lineWidth: 2)
                                        .frame(width: 16, height: 16)
                                        .rotationEffect(.degrees(-90))
                                }
                            }
                            
                            Text(engine.currentTip.isEmpty ? "正在追踪画面主体..." : engine.currentTip)
                                .font(.system(size: 14, weight: isLocked ? .bold : .semibold))
                                .foregroundColor(isLocked ? Color(red: 0.0, green: 0.95, blue: 0.48) : .white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(BlurView(style: .systemUltraThinMaterialDark))
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(
                                isLocked ? Color(red: 0.0, green: 0.95, blue: 0.48).opacity(0.85) : Color(red: 1.0, green: 0.85, blue: 0.32).opacity(0.6),
                                lineWidth: isLocked ? 1.5 : 1.0
                            )
                        )
                        .shadow(color: isLocked ? Color.green.opacity(0.35) : Color.black.opacity(0.4), radius: 8, x: 0, y: 3)
                        
                        // 云端美学大师附加小标签 (异步返回后轻盈呈现，绝不抢占视线)
                        if let cloudNote = engine.cloudCoachNote, !cloudNote.isEmpty {
                            Text(cloudNote)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.white.opacity(0.9))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Color.black.opacity(0.62))
                                .clipShape(Capsule())
                        }
                    }
                    .position(x: w / 2.0, y: h * 0.17)
                    .animation(.easeInOut(duration: 0.2), value: isLocked)
                }
                .onAppear {
                    withAnimation(Animation.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        pulseScale = 1.03
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct RuleOfThirdsGridShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let x1 = rect.width / 3.0
        let x2 = rect.width * 2.0 / 3.0
        let y1 = rect.height / 3.0
        let y2 = rect.height * 2.0 / 3.0
        
        path.move(to: CGPoint(x: x1, y: 0))
        path.addLine(to: CGPoint(x: x1, y: rect.height))
        path.move(to: CGPoint(x: x2, y: 0))
        path.addLine(to: CGPoint(x: x2, y: rect.height))
        path.move(to: CGPoint(x: 0, y: y1))
        path.addLine(to: CGPoint(x: rect.width, y: y1))
        path.move(to: CGPoint(x: 0, y: y2))
        path.addLine(to: CGPoint(x: rect.width, y: y2))
        return path
    }
}

private struct CornerBrackets: Shape {
    let width: CGFloat
    let height: CGFloat
    let bracketLen: CGFloat = 18.0
    
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let halfW = width / 2.0
        let halfH = height / 2.0
        let left = rect.midX - halfW
        let right = rect.midX + halfW
        let top = rect.midY - halfH
        let bottom = rect.midY + halfH
        
        path.move(to: CGPoint(x: left, y: top + bracketLen))
        path.addLine(to: CGPoint(x: left, y: top))
        path.addLine(to: CGPoint(x: left + bracketLen, y: top))
        
        path.move(to: CGPoint(x: right - bracketLen, y: top))
        path.addLine(to: CGPoint(x: right, y: top))
        path.addLine(to: CGPoint(x: right, y: top + bracketLen))
        
        path.move(to: CGPoint(x: left, y: bottom - bracketLen))
        path.addLine(to: CGPoint(x: left, y: bottom))
        path.addLine(to: CGPoint(x: left + bracketLen, y: bottom))
        
        path.move(to: CGPoint(x: right - bracketLen, y: bottom))
        path.addLine(to: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: right, y: bottom - bracketLen))
        return path
    }
}

private struct BlurView: UIViewRepresentable {
    let style: UIBlurEffect.Style
    func makeUIView(context: Context) -> UIVisualEffectView {
        UIVisualEffectView(effect: UIBlurEffect(style: style))
    }
    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}
