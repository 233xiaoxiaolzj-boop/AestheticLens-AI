import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 灵瞳智拍专业取景器主视图 (v3.0 深度架构重构)
/// 核心升级：
/// 1. 彻底解除主视图对 30Hz/60Hz MotionManager 的直接订阅，根治整页高频重绘与滤镜卡顿；
/// 2. 集成 Canvas + Taptic Engine 丝滑 0.1x 机械马达变焦轮盘；
/// 3. 端侧 Vision 实时构图 + 云端异步增强，常驻醒目【取消 AI】入口，随时 0ms 退出绝不卡死；
/// 4. 15 档热门短视频胶片滤镜 (含色标圆点与实时强度调节)，拍后自动保留所选滤镜色调；
/// 5. 补齐点击画面对焦与曝光动画框。
public struct CameraView: View {
    @ObservedObject private var cameraManager = CameraManager.shared
    @ObservedObject private var apiClient = APIClient.shared
    
    // 滤镜状态 (15 档热门滤镜 + 实时强度调节)
    @State private var activePreset: FilterPreset = FilterCatalog.natural
    @State private var filterIntensity: Float = 0.88
    @State private var showIntensitySlider: Bool = false
    
    // 拍摄模式：0 照片, 1 视频
    @State private var captureMode: Int = 0
    
    // 双指捏合变焦辅助状态
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var isPinching: Bool = false
    @State private var pinchLastStep: Int = 10
    @State private var showZoomBubble: Bool = false
    
    // 点击对焦视觉反馈框
    @State private var focusPoint: CGPoint? = nil
    @State private var focusBoxScale: CGFloat = 1.35
    @State private var focusHideTask: DispatchWorkItem? = nil
    
    // 界面跳转与弹窗
    @State private var showSettings: Bool = false
    @State private var showRetouch: Bool = false
    @State private var showVideoRetouch: Bool = false
    @State private var isFlashing: Bool = false
    
    // 相册选取与拍后传递
    @State private var selectedPhotoPickerItem: PhotosPickerItem? = nil
    @State private var selectedVideoPickerItem: PhotosPickerItem? = nil
    @State private var importedPhoto: UIImage? = nil
    @State private var importedVideoURL: URL? = nil
    
    public init() {}
    
    public var body: some View {
        ZStack {
            // ==========================================
            // 1. 底层：取景画面 (原生预览 + 常驻零闪烁 Metal 3D LUT 渲染层)
            // ==========================================
            if cameraManager.isAuthorized {
                GeometryReader { geo in
                    ZStack {
                        CameraPreviewView()
                        // 常驻存活：原画时自动暂停隐藏节省电量，切滤镜 0ms 瞬切无黑闪、无拉伸
                        MetalView(activePreset: activePreset, intensity: filterIntensity)
                    }
                    .contentShape(Rectangle())
                    // 点击任意位置对焦测光
                    .onTapGesture { location in
                        handleTapToFocus(at: location, in: geo.size)
                    }
                    // 双指捏合变焦 (配 Taptic Engine 机械刻度微震)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { scale in
                                if !isPinching {
                                    isPinching = true
                                    pinchBaseZoom = cameraManager.currentZoom
                                    pinchLastStep = Int((cameraManager.currentZoom * 10.0).rounded())
                                    showZoomBubble = true
                                    HapticEngine.shared.prepareZoomDial()
                                }
                                let rawTarget = pinchBaseZoom * scale
                                let clamped = max(cameraManager.minZoom, min(cameraManager.maxZoom, rawTarget))
                                let rounded = (clamped * 10.0).rounded() / 10.0
                                let stepIdx = Int((rounded * 10.0).rounded())
                                if stepIdx != pinchLastStep {
                                    pinchLastStep = stepIdx
                                    HapticEngine.shared.playZoomStep(for: rounded)
                                }
                                cameraManager.setZoomInteractive(factor: clamped)
                            }
                            .onEnded { _ in
                                isPinching = false
                                pinchBaseZoom = cameraManager.currentZoom
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                                    if !isPinching { showZoomBubble = false }
                                }
                            }
                    )
                }
                .ignoresSafeArea()
                .onAppear {
                    cameraManager.startSession()
                }
            } else {
                cameraUnauthorizedPlaceholder
            }
            
            // 点击对焦黄色呼吸框
            if let pt = focusPoint {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(red: 1.0, green: 0.85, blue: 0.35), lineWidth: 1.6)
                    .frame(width: 68, height: 68)
                    .scaleEffect(focusBoxScale)
                    .position(pt)
                    .allowsHitTesting(false)
            }
            
            // ==========================================
            // 2. 独立水平仪 HUD (独立订阅 MotionManager，绝不拖累主视图)
            // ==========================================
            LevelGaugeView()
                .allowsHitTesting(false)
            
            // ==========================================
            // 3. 独立 AI 实时构图追踪覆盖层 (端侧 Vision 主体框 + 目标锚圈 + 翠绿锁稳)
            // ==========================================
            NavigationOverlayView()
                .allowsHitTesting(false)
            
            // 双指缩放浮动倍率气泡
            if showZoomBubble {
                Text(String(format: "%.1f×", cameraManager.currentZoom))
                    .font(.system(size: 16, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.65))
                    .clipShape(Capsule())
                    .allowsHitTesting(false)
            }
            
            // ==========================================
            // 4. 顶层专业操控台
            // ==========================================
            VStack(spacing: 0) {
                topProfessionalHUD
                
                // 云端 AI 推荐滤镜轻提示 (可一键采纳或忽略，绝不强行切走你的滤镜)
                AIRecommendedFilterBanner(
                    activePreset: activePreset,
                    onApply: { recommended in
                        HapticEngine.shared.playLightTap()
                        activePreset = recommended
                        filterIntensity = recommended.defaultIntensity
                    }
                )
                .padding(.top, 8)
                
                Spacer()
                
                // 滤镜强度微调条 (选中非原画滤镜并展开时显示)
                if showIntensitySlider && !activePreset.isOriginal {
                    filterIntensityBar
                        .padding(.bottom, 8)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                
                // 独立丝滑变焦轮盘 (Canvas 120fps + Taptic Engine 马达反馈)
                ZoomDialControl()
                    .padding(.bottom, 6)
                
                // 独立 AI 构图开关与随时取消控制条 (绝不阻塞快门)
                AICompositionControlBar()
                    .padding(.bottom, 10)
                
                // 15 档抖音/小红书热门胶片 3D LUT 色彩滑轨
                permanentLutSelectorRail
                    .padding(.bottom, 12)
                
                // 模式切换条 (照片拍摄 / 视频录制)
                modeSelectorBar
                    .padding(.bottom, 16)
                
                // 底部核心快门区
                bottomControlBar
                    .padding(.bottom, 34)
            }
            
            // 快门机械曝光闪白
            if isFlashing {
                Color.white
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .fullScreenCover(isPresented: $showRetouch) {
            RetouchView(
                inputImage: importedPhoto,
                initialPreset: activePreset,
                initialLutIntensity: filterIntensity
            )
        }
        .fullScreenCover(isPresented: $showVideoRetouch) {
            VideoRetouchView(
                videoURL: importedVideoURL,
                initialPreset: activePreset
            )
        }
        .onChange(of: selectedPhotoPickerItem) { _, newItem in
            handlePhotoPickerSelection(newItem)
        }
        .onChange(of: selectedVideoPickerItem) { _, newItem in
            handleVideoPickerSelection(newItem)
        }
    }
    
    // MARK: - 无权限引导占位
    private var cameraUnauthorizedPlaceholder: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 52))
                    .foregroundColor(.gray)
                Text("请授予相机访问权限以开启取景与构图辅助")
                    .foregroundColor(.white)
                    .font(.headline)
                Button("前往系统设置开启") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color(red: 1.0, green: 0.85, blue: 0.38))
                .foregroundColor(.black)
                .clipShape(Capsule())
            }
        }
    }
    
    // MARK: - 顶部专业 HUD 状态栏
    private var topProfessionalHUD: some View {
        HStack(spacing: 10) {
            // 云端在线状态胶囊
            HStack(spacing: 6) {
                Circle()
                    .fill(apiClient.currentMode == .mock ? Color.green : (apiClient.isHealthOk ? Color(red: 0.25, green: 0.88, blue: 1.0) : Color.orange))
                    .frame(width: 7, height: 7)
                Text(apiClient.currentMode == .mock ? "离线模式" : (apiClient.isHealthOk ? "云端就绪" : "端侧模式"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.48))
            .clipShape(Capsule())
            
            Spacer()
            
            // 录像计时器 / 当前画质与滤镜状态标识
            if cameraManager.isRecordingVideo {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                    Text(formatSeconds(cameraManager.recordingSeconds))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.45))
                .clipShape(Capsule())
            } else {
                Text(activePreset.isOriginal ? "原生画质 · 60FPS" : "\(activePreset.nameZh) · \(Int(filterIntensity * 100))%")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.42))
                    .clipShape(Capsule())
            }
            
            Spacer()
            
            // 滤镜浓度快捷开关 (仅非原画时出现)
            if !activePreset.isOriginal {
                Button(action: {
                    HapticEngine.shared.playLightTap()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showIntensitySlider.toggle()
                    }
                }) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(showIntensitySlider ? .black : .white)
                        .frame(width: 34, height: 34)
                        .background(showIntensitySlider ? Color(red: 1.0, green: 0.85, blue: 0.38) : Color.black.opacity(0.48))
                        .clipShape(Circle())
                }
                .contentShape(Circle())
            }
            
            // 设置入口
            Button(action: { showSettings = true }) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.48))
                    .clipShape(Circle())
            }
            .contentShape(Circle())
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
    }
    
    // MARK: - 滤镜浓度微调栏
    private var filterIntensityBar: some View {
        HStack(spacing: 10) {
            Text("滤镜强度")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
            Slider(value: Binding(
                get: { Double(filterIntensity) },
                set: { filterIntensity = Float($0) }
            ), in: 0.1...1.0, step: 0.05)
            .accentColor(Color(red: 1.0, green: 0.85, blue: 0.38))
            Text("\(Int(filterIntensity * 100))%")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.38))
                .frame(width: 38, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.62))
        .clipShape(Capsule())
        .padding(.horizontal, 28)
    }
    
    // MARK: - 15 档热门胶片 3D LUT 色彩滑轨 (带色标圆点，0ms 瞬切不闪屏)
    private var permanentLutSelectorRail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 9) {
                ForEach(FilterCatalog.allPresets) { preset in
                    let isSelected = (activePreset.id == preset.id)
                    Button(action: {
                        HapticEngine.shared.playLightTap()
                        if isSelected && !preset.isOriginal {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showIntensitySlider.toggle()
                            }
                        } else {
                            activePreset = preset
                            filterIntensity = preset.defaultIntensity
                            if preset.isOriginal {
                                showIntensitySlider = false
                            }
                        }
                    }) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: preset.swatchColors,
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 11, height: 11)
                                .overlay(
                                    Circle().stroke(Color.white.opacity(isSelected ? 0.9 : 0.35), lineWidth: 1)
                                )
                            
                            Text(preset.nameZh)
                                .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                                .foregroundColor(isSelected ? .black : .white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7.5)
                        .background(isSelected ? Color(red: 1.0, green: 0.85, blue: 0.38) : Color.black.opacity(0.54))
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(isSelected ? Color.clear : Color.white.opacity(0.14), lineWidth: 0.8)
                        )
                    }
                    .contentShape(Capsule())
                }
            }
            .padding(.horizontal, 18)
        }
    }
    
    // MARK: - 模式切换条
    private var modeSelectorBar: some View {
        HStack(spacing: 36) {
            Button(action: {
                guard captureMode != 0 else { return }
                captureMode = 0
                HapticEngine.shared.playLightTap()
            }) {
                Text("照片拍摄")
                    .font(.system(size: 14, weight: captureMode == 0 ? .bold : .medium))
                    .foregroundColor(captureMode == 0 ? Color(red: 1.0, green: 0.85, blue: 0.38) : .white.opacity(0.6))
                    .padding(.vertical, 4)
            }
            .contentShape(Rectangle())
            
            Button(action: {
                guard captureMode != 1 else { return }
                captureMode = 1
                HapticEngine.shared.playLightTap()
            }) {
                Text("视频录制")
                    .font(.system(size: 14, weight: captureMode == 1 ? .bold : .medium))
                    .foregroundColor(captureMode == 1 ? Color(red: 0.3, green: 0.82, blue: 1.0) : .white.opacity(0.6))
                    .padding(.vertical, 4)
            }
            .contentShape(Rectangle())
        }
    }
    
    // MARK: - 底部核心快门操作区
    private var bottomControlBar: some View {
        HStack(spacing: 0) {
            // 左侧：相册润色导入
            VStack(spacing: 4) {
                if captureMode == 0 {
                    PhotosPicker(selection: $selectedPhotoPickerItem, matching: .images) {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.18))
                                .frame(width: 50, height: 50)
                            Image(systemName: "photo.stack")
                                .font(.system(size: 21))
                                .foregroundColor(.white)
                        }
                    }
                    .contentShape(Circle())
                } else {
                    PhotosPicker(selection: $selectedVideoPickerItem, matching: .videos) {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.18))
                                .frame(width: 50, height: 50)
                            Image(systemName: "video.badge.plus")
                                .font(.system(size: 21))
                                .foregroundColor(Color(red: 0.3, green: 0.82, blue: 1.0))
                        }
                    }
                    .contentShape(Circle())
                }
                Text("相册润色")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
            }
            .frame(maxWidth: .infinity)
            
            // 中间：独立响应式快门按钮 (永远可按，绝不被 AI 锁住)
            ShutterButtonView(
                captureMode: captureMode,
                isRecordingVideo: cameraManager.isRecordingVideo,
                action: handleMainShutterAction
            )
            .frame(maxWidth: .infinity)
            
            // 右侧：前后镜头翻转
            VStack(spacing: 4) {
                Button(action: {
                    HapticEngine.shared.playLightTap()
                    cameraManager.switchCamera()
                }) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.18))
                            .frame(width: 50, height: 50)
                        Image(systemName: "arrow.triangle.2.circlepath.camera")
                            .font(.system(size: 21))
                            .foregroundColor(.white)
                    }
                }
                .contentShape(Circle())
                Text("翻转镜头")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
    }
    
    // MARK: - 点击画面对焦测光
    private func handleTapToFocus(at location: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        HapticEngine.shared.playLightTap()
        
        // 竖屏前置/后置坐标映射到 AVCaptureDevice 归一化坐标 (0..1)
        let devicePoint = CGPoint(
            x: location.y / size.height,
            y: 1.0 - (location.x / size.width)
        )
        cameraManager.focusAndExpose(at: devicePoint)
        
        focusHideTask?.cancel()
        focusPoint = location
        focusBoxScale = 1.35
        withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
            focusBoxScale = 1.0
        }
        
        let hideWork = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.25)) {
                focusPoint = nil
            }
        }
        focusHideTask = hideWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: hideWork)
    }
    
    // MARK: - 快门响应 (照片拍照 vs 视频录制)
    private func handleMainShutterAction() {
        if captureMode == 0 {
            HapticEngine.shared.playShutter()
            withAnimation(.easeIn(duration: 0.06)) { isFlashing = true }
            
            // 拍后自动附带用户当前所选滤镜，且保证闪白最长 0.35s 必然解除，绝不白屏卡死
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if isFlashing {
                    withAnimation(.easeOut(duration: 0.12)) { isFlashing = false }
                }
            }
            
            cameraManager.takePhoto { captured in
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.12)) { self.isFlashing = false }
                    if let photo = captured {
                        self.importedPhoto = photo
                        self.showRetouch = true
                    }
                }
            }
        } else {
            HapticEngine.shared.playShutter()
            if cameraManager.isRecordingVideo {
                cameraManager.stopRecordingVideo()
            } else {
                cameraManager.startRecordingVideo { recordedURL in
                    if let url = recordedURL {
                        self.importedVideoURL = url
                        self.showVideoRetouch = true
                    }
                }
            }
        }
    }
    
    // MARK: - 相册照片与视频导入
    private func handlePhotoPickerSelection(_ item: PhotosPickerItem?) {
        guard let item = item else { return }
        Task {
            if let data = try? await item.loadTransferable(type: Data.self),
               let image = UIImage(data: data) {
                await MainActor.run {
                    self.importedPhoto = image
                    self.showRetouch = true
                    self.selectedPhotoPickerItem = nil
                }
            }
        }
    }
    
    private func handleVideoPickerSelection(_ item: PhotosPickerItem?) {
        guard let item = item else { return }
        Task {
            if let movie = try? await item.loadTransferable(type: VideoTransferable.self) {
                await MainActor.run {
                    self.importedVideoURL = movie.url
                    self.showVideoRetouch = true
                    self.selectedVideoPickerItem = nil
                }
            }
        }
    }
    
    private func formatSeconds(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - 独立 AI 构图开启 / 刷新 / 随时取消控制条 (独立订阅引擎，绝不触发主视图重绘)
private struct AICompositionControlBar: View {
    @ObservedObject private var engine = RealtimeCompositionEngine.shared
    
    var body: some View {
        HStack(spacing: 10) {
            if engine.state == .inactive {
                Button(action: {
                    HapticEngine.shared.playLightTap()
                    engine.startRealtimeGuidance(cameraManager: CameraManager.shared)
                }) {
                    HStack(spacing: 7) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 13, weight: .bold))
                        Text("开启 AI 实时构图")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.88, blue: 0.45), Color(red: 1.0, green: 0.72, blue: 0.25)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .clipShape(Capsule())
                    .shadow(color: Color.yellow.opacity(0.32), radius: 5, x: 0, y: 2)
                }
                .contentShape(Capsule())
            } else {
                // 主状态胶囊：支持随时刷新云端建议 (端侧 Vision 持续 0ms 实时跑，不会卡住)
                Button(action: {
                    HapticEngine.shared.playLightTap()
                    if engine.cloudStatus == .analyzing {
                        engine.cancelCloudRequestOnly()
                    } else {
                        engine.refreshCloudAdvisor(cameraManager: CameraManager.shared)
                    }
                }) {
                    HStack(spacing: 7) {
                        if engine.cloudStatus == .analyzing {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .black))
                                .scaleEffect(0.75)
                            Text("端侧实时追踪 · 云端分析中")
                                .font(.system(size: 12, weight: .bold))
                        } else if engine.isAligned {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text("最佳构图已就位 · 重测")
                                .font(.system(size: 12.5, weight: .bold))
                        } else {
                            Image(systemName: "viewfinder")
                                .font(.system(size: 13, weight: .bold))
                            Text("AI 实时指挥中 · 刷新")
                                .font(.system(size: 12.5, weight: .bold))
                        }
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 9)
                    .background(
                        engine.isAligned
                        ? LinearGradient(colors: [Color(red: 0.2, green: 1.0, blue: 0.58), Color(red: 0.0, green: 0.84, blue: 0.42)], startPoint: .leading, endPoint: .trailing)
                        : LinearGradient(colors: [Color(red: 1.0, green: 0.88, blue: 0.45), Color(red: 1.0, green: 0.72, blue: 0.25)], startPoint: .leading, endPoint: .trailing)
                    )
                    .clipShape(Capsule())
                }
                .contentShape(Capsule())
                
                // 随时可点击的独立【取消 AI】按钮：一键掐断网络、清空覆盖层、瞬间还原纯相机
                Button(action: {
                    HapticEngine.shared.playCancel()
                    engine.cancelAndClose(cameraManager: CameraManager.shared)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                        Text("取消 AI")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(Color.red.opacity(0.82))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 1))
                }
                .contentShape(Capsule())
            }
        }
    }
}

// MARK: - 云端 AI 推荐滤镜轻提示横幅 (用户自主点击采纳，不强行切走)
private struct AIRecommendedFilterBanner: View {
    @ObservedObject private var engine = RealtimeCompositionEngine.shared
    let activePreset: FilterPreset
    let onApply: (FilterPreset) -> Void
    
    var body: some View {
        if engine.state != .inactive,
           let rec = engine.recommendedFilterPreset,
           rec.id != activePreset.id {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 12))
                    .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.38))
                Text("AI 推荐滤镜：\(rec.nameZh)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                Button("应用") {
                    onApply(rec)
                }
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color(red: 1.0, green: 0.85, blue: 0.38))
                .clipShape(Capsule())
                
                Button(action: {
                    engine.recommendedFilterPreset = nil
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(0.7))
                        .padding(4)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.72))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color(red: 1.0, green: 0.85, blue: 0.38).opacity(0.45), lineWidth: 1))
        }
    }
}

// MARK: - 独立快门视图 (仅订阅对齐绿灯状态，绝不阻断点击)
private struct ShutterButtonView: View {
    @ObservedObject private var engine = RealtimeCompositionEngine.shared
    let captureMode: Int
    let isRecordingVideo: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            ZStack {
                if engine.isAligned && engine.state != .inactive {
                    Circle()
                        .stroke(Color(red: 0.0, green: 0.95, blue: 0.48).opacity(0.38), lineWidth: 8)
                        .frame(width: 82, height: 82)
                        .blur(radius: 4)
                }
                
                Circle()
                    .stroke(
                        (engine.isAligned && engine.state != .inactive) ? Color(red: 0.0, green: 0.95, blue: 0.48) : Color.white,
                        lineWidth: 4
                    )
                    .frame(width: 74, height: 74)
                
                if captureMode == 0 {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 60, height: 60)
                } else {
                    if isRecordingVideo {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.red)
                            .frame(width: 28, height: 28)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 58, height: 58)
                    }
                }
            }
        }
        .contentShape(Circle())
    }
}

// MARK: - 视频相册传输辅助
struct VideoTransferable: Transferable {
    let url: URL
    
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { receivedData in
            let tempDir = FileManager.default.temporaryDirectory
            let targetURL = tempDir.appendingPathComponent(UUID().uuidString + ".mov")
            try FileManager.default.copyItem(at: receivedData.file, to: targetURL)
            return Self(url: targetURL)
        }
    }
}
