import SwiftUI
import Photos
import CoreImage

/// 拍后智能美学诊断与专业调色工作台 (v3.0：完整 10 维真实渲染 + 15 档热门 3D LUT + 防 OOM 降采样预览 + 随时取消 AI + 真相册保存校验)
public struct RetouchView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var apiClient = APIClient.shared
    
    public let inputImage: UIImage?
    public let initialPreset: FilterPreset
    public let initialLutIntensity: Float
    
    @State private var activePreset: FilterPreset
    @State private var lutIntensity: Float
    @State private var recipe: RecipeParameters = RecipeParameters()
    @State private var critiqueText: String = "点击右侧按钮可调用 AI 摄影大师自动调色，也可直接手调。"
    @State private var styleNameZh: String
    @State private var isComparingOriginal: Bool = false
    @State private var selectedTab: Int = 0
    @State private var isLoadingRecipe: Bool = false
    @State private var isSaving: Bool = false
    
    // 防 OOM 预览底座与渲染成品
    @State private var previewBaseImage: UIImage? = nil
    @State private var gradedPreviewImage: UIImage? = nil
    @State private var renderGeneration: Int = 0
    
    // 弹窗反馈
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var showAlert: Bool = false
    @State private var shouldDismissAfterAlert: Bool = false
    
    private let renderQueue = DispatchQueue(label: "ai.aestheticlens.retouch.render", qos: .userInitiated)
    
    public init(
        inputImage: UIImage? = nil,
        initialPreset: FilterPreset = FilterCatalog.natural,
        initialLutIntensity: Float = 0.88
    ) {
        self.inputImage = inputImage
        self.initialPreset = initialPreset
        self.initialLutIntensity = initialLutIntensity
        self._activePreset = State(initialValue: initialPreset)
        self._lutIntensity = State(initialValue: initialPreset.isOriginal ? 0.88 : initialLutIntensity)
        self._styleNameZh = State(initialValue: initialPreset.nameZh)
    }
    
    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            
            VStack(spacing: 0) {
                topNavigationBar
                imagePreviewSection
                lutSelectorRail
                aiCritiqueCard
                slidersWorkspace
            }
            
            if isSaving {
                ZStack {
                    Color.black.opacity(0.65).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: Color(red: 1.0, green: 0.85, blue: 0.38)))
                            .scaleEffect(1.4)
                        Text("正在以全分辨率无损渲染并保存...")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .padding(24)
                    .background(Color(white: 0.14))
                    .cornerRadius(16)
                }
            }
        }
        .onAppear {
            if let img = inputImage {
                let preview = LUTProcessor.shared.makePreviewImage(from: img, maxSide: 1440.0)
                self.previewBaseImage = preview
                self.gradedPreviewImage = preview
                schedulePreviewRender()
            }
            // 进入页面自动异步请求 AI 诊断，且用户随时可点取消或直接手调
            loadAIRecipe()
        }
        .onDisappear {
            apiClient.cancelRetouchRequest()
        }
        .onChange(of: recipe) { _, _ in
            schedulePreviewRender()
        }
        .onChange(of: activePreset) { _, newPreset in
            styleNameZh = newPreset.nameZh
            schedulePreviewRender()
        }
        .onChange(of: lutIntensity) { _, _ in
            schedulePreviewRender()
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
    
    // MARK: - 生成轻量 720px Base64 给 AI 诊断
    private func getPayloadBase64() -> String {
        guard let img = previewBaseImage ?? inputImage else { return "dGVzdF9waG90b19iYXNlNjQ=" }
        let scaled = LUTProcessor.shared.makePreviewImage(from: img, maxSide: 720.0)
        if let data = scaled.jpegData(compressionQuality: 0.65) {
            return data.base64EncodedString()
        }
        return "dGVzdF9waG90b19iYXNlNjQ="
    }
    
    // MARK: - 调用或取消云端 AI 调色诊断
    private func loadAIRecipe() {
        guard inputImage != nil else { return }
        isLoadingRecipe = true
        critiqueText = "正在连线 AI 摄影大师分析光影与色彩..."
        
        DispatchQueue.global(qos: .userInitiated).async {
            let b64 = self.getPayloadBase64()
            DispatchQueue.main.async {
                guard self.isLoadingRecipe else { return }
                self.apiClient.fetchRetouchRecipe(photoBase64: b64) { result in
                    self.isLoadingRecipe = false
                    switch result {
                    case .success(let data):
                        withAnimation(.easeInOut(duration: 0.25)) {
                            self.recipe = data.recommendedRecipe.parameters
                            self.critiqueText = data.aestheticDiagnosis.overallCritique
                            let recPreset = FilterCatalog.resolve(idOrName: data.recommendedRecipe.lutId)
                            if self.activePreset.isOriginal && !recPreset.isOriginal {
                                self.activePreset = recPreset
                                self.lutIntensity = Float(data.recommendedRecipe.lutIntensity)
                            }
                            self.styleNameZh = self.activePreset.isOriginal ? data.aestheticDiagnosis.styleNameZh : self.activePreset.nameZh
                        }
                        self.schedulePreviewRender()
                    case .failure(let error):
                        if (error as? URLError)?.code == .cancelled {
                            self.critiqueText = "已取消 AI 自动诊断，请自由微调滤镜与滑块。"
                        } else {
                            self.critiqueText = "当前网络波动，可直接通过下方 15 档热门滤镜与 10 维滑块调色。"
                        }
                    }
                }
            }
        }
    }
    
    private func cancelAIRecipe() {
        HapticEngine.shared.playCancel()
        isLoadingRecipe = false
        apiClient.cancelRetouchRequest()
        critiqueText = "已取消 AI 自动诊断，可随时手动调整或点击重新分析。"
    }
    
    // MARK: - 串行防 OOM 预览渲染 (最新代数生效，彻底消除拖动卡顿与乱序回跳)
    private func schedulePreviewRender() {
        guard let base = previewBaseImage else { return }
        renderGeneration += 1
        let targetGen = renderGeneration
        let presetSnapshot = activePreset
        let intensitySnapshot = lutIntensity
        let recipeSnapshot = recipe
        
        renderQueue.async {
            let rendered = LUTProcessor.shared.renderUIImage(
                from: base,
                preset: presetSnapshot,
                lutIntensity: intensitySnapshot,
                recipe: recipeSnapshot
            )
            DispatchQueue.main.async {
                guard targetGen == self.renderGeneration, let img = rendered else { return }
                self.gradedPreviewImage = img
            }
        }
    }
    
    // MARK: - 全分辨率无损渲染并真实写入系统相册 (带权限与错误反馈)
    private func saveFullResolutionToPhotos() {
        guard let fullSource = inputImage else {
            dismiss()
            return
        }
        HapticEngine.shared.playLightTap()
        isSaving = true
        
        let presetSnapshot = activePreset
        let intensitySnapshot = lutIntensity
        let recipeSnapshot = recipe
        
        DispatchQueue.global(qos: .userInitiated).async {
            let finalImage = LUTProcessor.shared.renderUIImage(
                from: fullSource,
                preset: presetSnapshot,
                lutIntensity: intensitySnapshot,
                recipe: recipeSnapshot
            ) ?? fullSource
            
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    DispatchQueue.main.async {
                        self.isSaving = false
                        self.shouldDismissAfterAlert = false
                        self.alertTitle = "无法访问相册"
                        self.alertMessage = "请在系统设置中允许灵瞳智拍添加照片到相册后再保存。"
                        self.showAlert = true
                    }
                    return
                }
                
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAsset(from: finalImage)
                }) { success, error in
                    DispatchQueue.main.async {
                        self.isSaving = false
                        if success {
                            HapticEngine.shared.playSuccess()
                            self.shouldDismissAfterAlert = true
                            self.alertTitle = "已保存到相册"
                            self.alertMessage = "应用了【\(self.styleNameZh)】的高清调色成片已写入 iPhone 系统相册。"
                        } else {
                            self.shouldDismissAfterAlert = false
                            self.alertTitle = "保存失败"
                            self.alertMessage = error?.localizedDescription ?? "写入相册时出现未知错误。"
                        }
                        self.showAlert = true
                    }
                }
            }
        }
    }
    
    // MARK: - 顶部导航栏
    private var topNavigationBar: some View {
        HStack {
            Button(action: {
                apiClient.cancelRetouchRequest()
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
                    .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.38))
                Text("10 维无损调色工作台")
                    .font(.system(size: 10.5))
                    .foregroundColor(.gray)
            }
            
            Spacer()
            
            Button(action: saveFullResolutionToPhotos) {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 12, weight: .bold))
                    Text("保存成片")
                        .font(.system(size: 13, weight: .bold))
                }
                .foregroundColor(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(red: 1.0, green: 0.85, blue: 0.38))
                .cornerRadius(18)
            }
            .disabled(isSaving)
            .contentShape(Capsule())
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }
    
    // MARK: - 成片预览区 (长按丝滑对比原片)
    private var imagePreviewSection: some View {
        ZStack(alignment: .bottomTrailing) {
            let displayImg = isComparingOriginal ? (previewBaseImage ?? inputImage) : (gradedPreviewImage ?? previewBaseImage ?? inputImage)
            if let img = displayImg {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .cornerRadius(14)
                    .overlay(
                        VStack {
                            Spacer()
                            if isComparingOriginal {
                                Text("正在对比原片")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.black.opacity(0.75))
                                    .cornerRadius(8)
                                    .padding(.bottom, 16)
                            }
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(white: 0.12))
                    .overlay(Text("未载入照片").foregroundColor(.gray))
                    .frame(maxHeight: .infinity)
                    .padding(16)
            }
            
            Text("长按对比原片")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.55))
                .cornerRadius(10)
                .padding(24)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isComparingOriginal = true }
                .onEnded { _ in isComparingOriginal = false }
        )
    }
    
    // MARK: - 15 档热门滤镜快速切换轨
    private var lutSelectorRail: some View {
        VStack(spacing: 6) {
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
                            .background(isSelected ? Color(red: 1.0, green: 0.85, blue: 0.38) : Color.white.opacity(0.12))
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
                    .accentColor(Color(red: 1.0, green: 0.85, blue: 0.38))
                    Text("\(Int(lutIntensity * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.38))
                        .frame(width: 36, alignment: .trailing)
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.vertical, 4)
    }
    
    // MARK: - AI 诊断卡片 (支持随时取消或一键重测)
    private var aiCritiqueCard: some View {
        HStack(alignment: .center, spacing: 10) {
            if isLoadingRecipe {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: Color(red: 1.0, green: 0.85, blue: 0.38)))
                    .scaleEffect(0.85)
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: 16))
                    .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.38))
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text("AI 摄影大师诊断")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.38))
                Text(critiqueText)
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.88))
                    .lineLimit(2)
            }
            
            Spacer()
            
            if isLoadingRecipe {
                Button("取消") {
                    cancelAIRecipe()
                }
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.78))
                .clipShape(Capsule())
            } else {
                Button("AI 调色") {
                    HapticEngine.shared.playLightTap()
                    loadAIRecipe()
                }
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(red: 1.0, green: 0.85, blue: 0.38))
                .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.08))
        .cornerRadius(12)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }
    
    // MARK: - 10 项全量真实生效的专业滑块面板
    private var slidersWorkspace: some View {
        VStack(spacing: 6) {
            HStack(spacing: 0) {
                TabButton(title: "基础光影", index: 0, currentTab: $selectedTab)
                TabButton(title: "色彩科学", index: 1, currentTab: $selectedTab)
                TabButton(title: "质感风格", index: 2, currentTab: $selectedTab)
            }
            .background(Color.white.opacity(0.06))
            .cornerRadius(9)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 11) {
                    if selectedTab == 0 {
                        SliderRow(name: "曝光", value: $recipe.exposure, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "对比度", value: $recipe.contrast, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "高光压制", value: $recipe.highlights, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "阴影提亮", value: $recipe.shadows, range: -1.0...1.0, step: 0.02)
                    } else if selectedTab == 1 {
                        SliderRow(name: "色温", value: $recipe.temperature, range: -30.0...30.0, step: 1.0)
                        SliderRow(name: "色调", value: $recipe.tint, range: -20.0...20.0, step: 1.0)
                        SliderRow(name: "自然饱和度", value: $recipe.vibrance, range: -1.0...1.0, step: 0.02)
                        SliderRow(name: "饱和度", value: $recipe.saturation, range: -1.0...1.0, step: 0.02)
                    } else {
                        SliderRow(name: "镜头暗角", value: $recipe.vignette, range: -1.0...0.0, step: 0.02)
                        SliderRow(name: "胶片颗粒", value: $recipe.grain, range: 0.0...0.5, step: 0.01)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
            }
            .frame(height: 155)
        }
        .background(Color(white: 0.08))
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
                .accentColor(Color(red: 1.0, green: 0.85, blue: 0.38))
            Text(String(format: "%+.2f", value))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.38))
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
                .background(currentTab == index ? Color(red: 1.0, green: 0.85, blue: 0.38) : Color.clear)
                .cornerRadius(8)
        }
    }
}
