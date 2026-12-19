import SwiftUI
import AVKit

/// 成品视频 AI 辅助调色与滤镜实时调试工作台 (v3.0：真实 GPU 滤镜播放 + 15 档热门滤镜 + 真关键帧上传 + 随时取消 AI + 真 MP4 导出保存)
public struct VideoRetouchView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var apiClient = APIClient.shared
    @ObservedObject private var videoService = VideoPlayerService.shared
    
    public let videoURL: URL?
    public let initialPreset: FilterPreset
    
    @State private var activePreset: FilterPreset
    @State private var lutIntensity: Float
    @State private var recipe: RecipeParameters = RecipeParameters()
    @State private var critiqueText: String = "可点击右侧让 AI 分析运镜与色彩，或直接切换滤镜调色。"
    @State private var cameraMovementText: String = "运镜分析就绪"
    @State private var styleNameZh: String
    @State private var isComparingOriginal: Bool = false
    @State private var selectedTab: Int = 0
    @State private var isLoadingRecipe: Bool = false
    
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var showAlert: Bool = false
    @State private var shouldDismissAfterAlert: Bool = false
    
    public init(videoURL: URL? = nil, initialPreset: FilterPreset = FilterCatalog.natural) {
        self.videoURL = videoURL
        self.initialPreset = initialPreset
        self._activePreset = State(initialValue: initialPreset)
        self._lutIntensity = State(initialValue: initialPreset.isOriginal ? 0.85 : initialPreset.defaultIntensity)
        self._styleNameZh = State(initialValue: initialPreset.nameZh)
    }
    
    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            
            VStack(spacing: 0) {
                topNavigationBar
                videoPreviewSection
                videoPlaybackControlBar
                videoLutSelectorRail
                aiVideoCritiqueCard
                slidersWorkspace
            }
            
            if videoService.isExporting {
                exportProgressOverlay
            }
        }
        .onAppear {
            if let url = videoURL {
                videoService.loadVideo(url: url, initialPreset: activePreset, recipe: recipe)
            }
            loadVideoRecipeData()
        }
        .onDisappear {
            apiClient.cancelVideoRequest()
            videoService.cleanupPlayer()
        }
        .onChange(of: activePreset) { _, newPreset in
            styleNameZh = newPreset.nameZh
            pushGradingToPlayer()
        }
        .onChange(of: lutIntensity) { _, _ in
            pushGradingToPlayer()
        }
        .onChange(of: recipe) { _, _ in
            pushGradingToPlayer()
        }
        .onChange(of: isComparingOriginal) { _, _ in
            pushGradingToPlayer()
        }
        .alert(alertTitle, isPresented: $showAlert) {
            Button("好的") {
                if shouldDismissAfterAlert {
                    dismiss()
                }
            }
        } message: {
            Text(alertMessage)
        }
    }
    
    private func pushGradingToPlayer() {
        videoService.updateLiveGrading(
            preset: activePreset,
            intensity: lutIntensity,
            recipe: recipe,
            bypassOriginal: isComparingOriginal
        )
    }
    
    // MARK: - 真实抽取关键帧并连线 AI (支持随时取消)
    private func loadVideoRecipeData() {
        guard let url = videoURL else { return }
        isLoadingRecipe = true
        critiqueText = "正在抽取关键帧并连线 AI 分析全片色彩与运镜..."
        
        let asset = AVURLAsset(url: url)
        videoService.extractKeyframes(from: asset) { items, meta in
            guard self.isLoadingRecipe else { return }
            self.apiClient.fetchVideoRetouchRecipe(
                videoMeta: meta,
                keyframes: items
            ) { result in
                self.isLoadingRecipe = false
                switch result {
                case .success(let data):
                    withAnimation(.easeInOut(duration: 0.25)) {
                        self.recipe = data.recommendedRecipe.parameters
                        let recPreset = FilterCatalog.resolve(idOrName: data.recommendedRecipe.lutId)
                        if self.activePreset.isOriginal && !recPreset.isOriginal {
                            self.activePreset = recPreset
                            self.lutIntensity = Float(data.recommendedRecipe.lutIntensity)
                        }
                        self.styleNameZh = self.activePreset.isOriginal ? data.aestheticDiagnosis.styleNameZh : self.activePreset.nameZh
                        self.critiqueText = data.aestheticDiagnosis.overallCritique
                        if let cm = data.aestheticDiagnosis.cameraMovementCritique {
                            self.cameraMovementText = cm
                        }
                    }
                    self.pushGradingToPlayer()
                case .failure(let error):
                    if (error as? URLError)?.code == .cancelled {
                        self.critiqueText = "已取消 AI 视频分析，请自由选择滤镜与滑块调色。"
                    } else {
                        self.critiqueText = "当前网络波动，可直接挑选下方 15 档热门滤镜实时预览与导出。"
                    }
                }
            }
        }
    }
    
    private func cancelAIVideoRecipe() {
        HapticEngine.shared.playCancel()
        isLoadingRecipe = false
        apiClient.cancelVideoRequest()
        critiqueText = "已取消 AI 分析，可随时自由微调并导出。"
    }
    
    // MARK: - 顶部导航栏
    private var topNavigationBar: some View {
        HStack {
            Button(action: {
                apiClient.cancelVideoRequest()
                videoService.cleanupPlayer()
                dismiss()
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Circle())
            }
            .contentShape(Circle())
            
            Spacer()
            
            VStack(spacing: 2) {
                Text(styleNameZh)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Color(red: 0.3, green: 0.82, blue: 1.0))
                Text("AI 视频实时调色台")
                    .font(.system(size: 10.5))
                    .foregroundColor(.gray)
            }
            
            Spacer()
            
            Button(action: triggerExportVideo) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down.circle.fill")
                    Text("导出成片")
                }
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(red: 0.3, green: 0.82, blue: 1.0))
                .cornerRadius(18)
            }
            .disabled(videoService.isExporting || videoURL == nil)
            .contentShape(Capsule())
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }
    
    // MARK: - 实时 GPU 调色视频播放视窗
    private var videoPreviewSection: some View {
        ZStack(alignment: .bottomTrailing) {
            if let player = videoService.player {
                VideoPlayer(player: player)
                    .frame(height: 250)
                    .cornerRadius(14)
                    .padding(.horizontal, 16)
                    .overlay(
                        VStack {
                            Spacer()
                            if isComparingOriginal {
                                Text("正在对比原片")
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color.black.opacity(0.75))
                                    .cornerRadius(8)
                                    .padding(.bottom, 16)
                            }
                        }
                    )
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(white: 0.12))
                    .overlay(Text("未载入视频").foregroundColor(.gray))
                    .frame(height: 250)
                    .padding(.horizontal, 16)
            }
            
            // 独立按住对比原片按钮 (不抢占播放器控制手势)
            Text("按住比对原片")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.65))
                .clipShape(Capsule())
                .padding(24)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in isComparingOriginal = true }
                        .onEnded { _ in isComparingOriginal = false }
                )
        }
    }
    
    // MARK: - 播放控制条
    private var videoPlaybackControlBar: some View {
        HStack(spacing: 10) {
            Button(action: { videoService.togglePlayPause() }) {
                Image(systemName: videoService.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15))
                    .foregroundColor(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.15))
                    .clipShape(Circle())
            }
            .contentShape(Circle())
            
            Text(formatTime(videoService.currentTime))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(.white)
            
            Slider(value: $videoService.currentTime, in: 0...max(videoService.duration, 0.5), onEditingChanged: { editing in
                if !editing {
                    videoService.seek(to: videoService.currentTime)
                }
            })
            .accentColor(Color(red: 0.3, green: 0.82, blue: 1.0))
            
            Text(formatTime(videoService.duration))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(.gray)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 4)
    }
    
    // MARK: - 15 档热门视频 3D LUT 快速切换轨
    private var videoLutSelectorRail: some View {
        VStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(FilterCatalog.allPresets) { preset in
                        let isSelected = (activePreset.id == preset.id)
                        Button(action: {
                            HapticEngine.shared.playLightTap()
                            activePreset = preset
                            lutIntensity = preset.defaultIntensity
                        }) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(LinearGradient(colors: preset.swatchColors, startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 9, height: 9)
                                Text(preset.nameZh)
                                    .font(.system(size: 11.5, weight: isSelected ? .bold : .medium))
                                    .foregroundColor(isSelected ? .black : .white)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(isSelected ? Color(red: 0.3, green: 0.82, blue: 1.0) : Color.white.opacity(0.12))
                            .clipShape(Capsule())
                        }
                        .contentShape(Capsule())
                    }
                }
                .padding(.horizontal, 16)
            }
            
            if !activePreset.isOriginal {
                HStack(spacing: 8) {
                    Text("滤镜强度")
                        .font(.system(size: 11))
                        .foregroundColor(.gray)
                    Slider(value: Binding(
                        get: { Double(lutIntensity) },
                        set: { lutIntensity = Float($0) }
                    ), in: 0.0...1.0, step: 0.05)
                    .accentColor(Color(red: 0.3, green: 0.82, blue: 1.0))
                    Text("\(Int(lutIntensity * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(red: 0.3, green: 0.82, blue: 1.0))
                        .frame(width: 36, alignment: .trailing)
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.vertical, 4)
    }
    
    // MARK: - AI 视频美学诊断卡片 (带随时取消/重测)
    private var aiVideoCritiqueCard: some View {
        HStack(alignment: .center, spacing: 10) {
            if isLoadingRecipe {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: Color(red: 0.3, green: 0.82, blue: 1.0)))
                    .scaleEffect(0.85)
            } else {
                Image(systemName: "film.stack")
                    .font(.system(size: 17))
                    .foregroundColor(Color(red: 0.3, green: 0.82, blue: 1.0))
            }
            
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(styleNameZh)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Color(red: 0.3, green: 0.82, blue: 1.0))
                    Text(cameraMovementText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.green)
                        .lineLimit(1)
                }
                Text(critiqueText)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.86))
                    .lineLimit(2)
            }
            
            Spacer()
            
            if isLoadingRecipe {
                Button("取消") {
                    cancelAIVideoRecipe()
                }
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.78))
                .clipShape(Capsule())
            } else {
                Button("AI 调色") {
                    HapticEngine.shared.playLightTap()
                    loadVideoRecipeData()
                }
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(red: 0.3, green: 0.82, blue: 1.0))
                .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.12))
        .cornerRadius(12)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }
    
    // MARK: - 10 维实时视频滑块工作台
    private var slidersWorkspace: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TabButton(title: "基础光影", index: 0, currentTab: $selectedTab)
                TabButton(title: "色彩科学", index: 1, currentTab: $selectedTab)
                TabButton(title: "质感风格", index: 2, currentTab: $selectedTab)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            
            Divider().background(Color.gray.opacity(0.3))
            
            ScrollView {
                VStack(spacing: 11) {
                    if selectedTab == 0 {
                        SliderRow(name: "曝光补偿", value: $recipe.exposure, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "对比度", value: $recipe.contrast, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "高光保护", value: $recipe.highlights, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "阴影提亮", value: $recipe.shadows, range: -1.0...1.0, step: 0.02)
                    } else if selectedTab == 1 {
                        SliderRow(name: "色温微调", value: $recipe.temperature, range: -30.0...30.0, step: 1.0)
                        SliderRow(name: "色调微调", value: $recipe.tint, range: -20.0...20.0, step: 1.0)
                        SliderRow(name: "自然饱和度", value: $recipe.vibrance, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "饱和度", value: $recipe.saturation, range: -1.0...1.0, step: 0.02)
                    } else {
                        SliderRow(name: "镜头暗角", value: $recipe.vignette, range: -1.0...0.0, step: 0.02)
                        SliderRow(name: "胶片颗粒", value: $recipe.grain, range: 0.0...0.5, step: 0.01)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
            }
            .frame(height: 135)
        }
        .background(Color(white: 0.08))
    }
    
    // MARK: - 导出进度遮罩 (支持取消导出)
    private var exportProgressOverlay: some View {
        ZStack {
            Color.black.opacity(0.75).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: videoService.exportProgress, total: 1.0)
                    .progressViewStyle(LinearProgressViewStyle(tint: Color(red: 0.3, green: 0.82, blue: 1.0)))
                    .frame(width: 200)
                Text("正在硬件压制调色视频...")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                Text("\(Int(videoService.exportProgress * 100))%")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(Color(red: 0.3, green: 0.82, blue: 1.0))
                Button("取消导出") {
                    videoService.cancelExport()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.15))
                .clipShape(Capsule())
            }
            .padding(28)
            .background(Color(white: 0.14))
            .cornerRadius(16)
        }
    }
    
    private func triggerExportVideo() {
        HapticEngine.shared.playLightTap()
        videoService.exportGradedVideo(
            preset: activePreset,
            lutIntensity: lutIntensity,
            recipe: recipe
        ) { result in
            switch result {
            case .success:
                HapticEngine.shared.playSuccess()
                self.shouldDismissAfterAlert = true
                self.alertTitle = "视频导出成功"
                self.alertMessage = "应用了【\(self.styleNameZh)】的调色成品视频已保存至系统相册。"
                self.showAlert = true
            case .failure(let error):
                self.shouldDismissAfterAlert = false
                self.alertTitle = "导出未完成"
                self.alertMessage = error.localizedDescription
                self.showAlert = true
            }
        }
    }
    
    private func formatTime(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds : 0))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
}

private struct SliderRow: View {
    let name: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    
    var body: some View {
        HStack {
            Text(name)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(.white.opacity(0.82))
                .frame(width: 76, alignment: .leading)
            Slider(value: $value, in: range, step: step)
                .accentColor(Color(red: 0.3, green: 0.82, blue: 1.0))
            Text(String(format: "%+.2f", value))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(Color(red: 0.3, green: 0.82, blue: 1.0))
                .frame(width: 52, alignment: .trailing)
        }
    }
}

private struct TabButton: View {
    let title: String
    let index: Int
    @Binding var currentTab: Int
    
    var body: some View {
        Button(action: { currentTab = index }) {
            Text(title)
                .font(.system(size: 12.5, weight: currentTab == index ? .bold : .regular))
                .foregroundColor(currentTab == index ? .black : .white.opacity(0.7))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(currentTab == index ? Color(red: 0.3, green: 0.82, blue: 1.0) : Color.clear)
                .cornerRadius(8)
        }
        .contentShape(Rectangle())
    }
}
