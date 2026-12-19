import Foundation
import Combine

public enum DataSourceMode: String, CaseIterable, Identifiable {
    case live = "在线云端 (Live Cloud)"
    case mock = "本地仿真 (Local Mock 桩)"
    
    public var id: String { rawValue }
}

public enum ServerEnvironment: String, CaseIterable, Identifiable {
    case cloudProd = "云端生产公网 (Render HTTPS)"
    case localDocker = "本地 Docker 容器 (127.0.0.1:8000)"
    case custom = "自定义服务器 IP"
    
    public var id: String { rawValue }
    
    public var defaultURL: String {
        switch self {
        case .cloudProd:
            return "https://aestheticlens-api.onrender.com"
        case .localDocker:
            return "http://127.0.0.1:8000"
        case .custom:
            return "http://192.168.1.100:8000"
        }
    }
}

/// 端云通信中台客户端 (v3.0 支持随时取消任意 AI 请求、防 401 死循环与全接口统一自愈)
public final class APIClient: ObservableObject {
    public static let shared = APIClient()
    
    @Published public var currentMode: DataSourceMode = .live
    @Published public var isHealthOk: Bool = false
    @Published public var selectedEnv: ServerEnvironment = .cloudProd {
        didSet {
            baseURL = selectedEnv.defaultURL
            checkHealth()
        }
    }
    
    private let kSavedBaseURLKey = "AestheticLens_SavedBaseURL"
    
    @Published public var baseURL: String = ServerEnvironment.cloudProd.defaultURL {
        didSet {
            UserDefaults.standard.set(baseURL, forKey: kSavedBaseURLKey)
        }
    }
    
    @Published public var jwtToken: String? = nil
    public var deviceId: String = UUID().uuidString
    
    // 独立的 URLSession，避免共享队列相互阻塞，并保存活跃任务句柄支持 0ms 随时取消
    private let session: URLSession
    private let taskLock = NSLock()
    private var activeCompositionTask: URLSessionDataTask?
    private var activeRetouchTask: URLSessionDataTask?
    private var activeVideoTask: URLSessionDataTask?
    private var compositionRequestGen: UInt64 = 0
    private var retouchRequestGen: UInt64 = 0
    private var videoRequestGen: UInt64 = 0
    
    public init() {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 12.0
        config.timeoutIntervalForResource = 18.0
        self.session = URLSession(configuration: config)
        
        if let saved = UserDefaults.standard.string(forKey: kSavedBaseURLKey), !saved.isEmpty {
            self.baseURL = saved
        }
        checkHealth()
    }
    
    // MARK: - 随时取消 AI 网络请求 (绝不卡死软件，取消后绝不触发兜底复活)
    
    public func cancelCompositionRequest() {
        taskLock.lock()
        compositionRequestGen &+= 1
        let task = activeCompositionTask
        activeCompositionTask = nil
        taskLock.unlock()
        task?.cancel()
    }
    
    public func cancelRetouchRequest() {
        taskLock.lock()
        retouchRequestGen &+= 1
        let task = activeRetouchTask
        activeRetouchTask = nil
        taskLock.unlock()
        task?.cancel()
    }
    
    public func cancelVideoRequest() {
        taskLock.lock()
        videoRequestGen &+= 1
        let task = activeVideoTask
        activeVideoTask = nil
        taskLock.unlock()
        task?.cancel()
    }
    
    public func cancelAllAIRequests() {
        cancelCompositionRequest()
        cancelRetouchRequest()
        cancelVideoRequest()
    }
    
    private func isCompositionGenValid(_ gen: UInt64) -> Bool {
        taskLock.lock()
        let valid = (gen == compositionRequestGen)
        taskLock.unlock()
        return valid
    }
    
    private func isRetouchGenValid(_ gen: UInt64) -> Bool {
        taskLock.lock()
        let valid = (gen == retouchRequestGen)
        taskLock.unlock()
        return valid
    }
    
    private func isVideoGenValid(_ gen: UInt64) -> Bool {
        taskLock.lock()
        let valid = (gen == videoRequestGen)
        taskLock.unlock()
        return valid
    }
    
    // MARK: - 网关健康检查探测
    public func checkHealth() {
        guard let url = URL(string: "\(baseURL)/health") else {
            self.isHealthOk = false
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3.0
        
        session.dataTask(with: request) { [weak self] _, response, _ in
            DispatchQueue.main.async {
                if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                    self?.isHealthOk = true
                } else {
                    self?.isHealthOk = false
                }
            }
        }.resume()
    }
    
    // MARK: - 设备静默注册与 JWT 令牌获取
    @discardableResult
    public func registerDevice(completion: @escaping (Result<String, Error>) -> Void) -> URLSessionDataTask? {
        if currentMode == .mock {
            let mockToken = "mock_jwt_token_offline_safe"
            DispatchQueue.main.async {
                self.jwtToken = mockToken
                completion(.success(mockToken))
            }
            return nil
        }
        
        guard let url = URL(string: "\(baseURL)/api/v1/auth/device-register") else {
            DispatchQueue.main.async { completion(.failure(URLError(.badURL))) }
            return nil
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 8.0
        
        let body: [String: Any] = [
            "device_id": deviceId,
            "client_version": "3.0.0"
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        let task = session.dataTask(with: request) { [weak self] data, _, error in
            if let error = error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            guard let data = data else {
                DispatchQueue.main.async { completion(.failure(URLError(.cannotDecodeContentData))) }
                return
            }
            do {
                struct AuthData: Codable {
                    let token: String
                    let tokenType: String
                    let expiresIn: Int
                    enum CodingKeys: String, CodingKey {
                        case token
                        case tokenType = "token_type"
                        case expiresIn = "expires_in"
                    }
                }
                let envelope = try JSONDecoder().decode(Envelope<AuthData>.self, from: data)
                if let token = envelope.data?.token {
                    DispatchQueue.main.async {
                        self?.jwtToken = token
                        completion(.success(token))
                    }
                } else {
                    DispatchQueue.main.async {
                        completion(.failure(URLError(.userAuthenticationRequired)))
                    }
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
        task.resume()
        return task
    }
    
    // MARK: - 取景抽帧场景与构图分析 (支持随时取消 + 自动防 401 死循环)
    public func fetchCompositionGuidance(
        pitch: Double,
        roll: Double,
        imageBase64: String = "dGVzdF9iYXNlNjQ=",
        retryCount: Int = 0,
        completion: @escaping (Result<AnalyzeCompositionData, Error>) -> Void
    ) {
        // 新请求自动取消上一条未完成的构图请求，防止并发塞车
        taskLock.lock()
        if retryCount == 0 {
            compositionRequestGen &+= 1
            activeCompositionTask?.cancel()
            activeCompositionTask = nil
        }
        let myGen = compositionRequestGen
        taskLock.unlock()
        
        if currentMode == .mock {
            if let mockData = loadLocalMockComposition() {
                DispatchQueue.main.async {
                    guard self.isCompositionGenValid(myGen) else { return }
                    completion(.success(mockData))
                }
                return
            }
        }
        
        if jwtToken == nil {
            let authTask = registerDevice { [weak self] authResult in
                guard let self = self, self.isCompositionGenValid(myGen) else { return }
                switch authResult {
                case .success:
                    self.fetchCompositionGuidance(pitch: pitch, roll: roll, imageBase64: imageBase64, retryCount: retryCount + 1, completion: completion)
                case .failure(let err):
                    if (err as? URLError)?.code == .cancelled {
                        completion(.failure(err))
                        return
                    }
                    if let fallback = self.loadLocalMockComposition() {
                        completion(.success(fallback))
                    } else {
                        completion(.failure(err))
                    }
                }
            }
            taskLock.lock()
            if myGen == compositionRequestGen {
                activeCompositionTask = authTask
            } else {
                authTask?.cancel()
            }
            taskLock.unlock()
            return
        }
        
        guard let url = URL(string: "\(baseURL)/api/v1/vision/analyze-composition") else {
            DispatchQueue.main.async { completion(.failure(URLError(.badURL))) }
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = jwtToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 12.0
        
        let body: [String: Any] = [
            "client_version": "3.0.0",
            "device_info": [
                "platform": "ios",
                "focal_length_mm": 26.0,
                "sensor_attitude": ["pitch": pitch, "roll": roll]
            ],
            "image_meta": ["width": 640, "height": 854, "format": "jpeg"],
            "image_base64": imageBase64
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            guard self.isCompositionGenValid(myGen) else { return }
            
            if let urlErr = error as? URLError, urlErr.code == .cancelled {
                DispatchQueue.main.async { completion(.failure(urlErr)) }
                return
            }
            
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 401, retryCount < 1 {
                DispatchQueue.main.async { self.jwtToken = nil }
                _ = self.registerDevice { authResult in
                    guard self.isCompositionGenValid(myGen) else { return }
                    if case .success = authResult {
                        self.fetchCompositionGuidance(pitch: pitch, roll: roll, imageBase64: imageBase64, retryCount: retryCount + 1, completion: completion)
                    } else if let fallback = self.loadLocalMockComposition() {
                        completion(.success(fallback))
                    } else {
                        completion(.failure(URLError(.userAuthenticationRequired)))
                    }
                }
                return
            }
            
            if let error = error {
                print("[APIClient] 云端构图连线波动: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    guard self.isCompositionGenValid(myGen) else { return }
                    completion(.failure(error))
                }
                return
            }
            
            guard let data = data,
                  let envelope = try? JSONDecoder().decode(Envelope<AnalyzeCompositionData>.self, from: data),
                  let payload = envelope.data else {
                DispatchQueue.main.async {
                    guard self.isCompositionGenValid(myGen) else { return }
                    completion(.failure(URLError(.cannotParseResponse)))
                }
                return
            }
            
            DispatchQueue.main.async {
                guard self.isCompositionGenValid(myGen) else { return }
                completion(.success(payload))
            }
        }
        
        taskLock.lock()
        if myGen == compositionRequestGen {
            activeCompositionTask = task
        } else {
            taskLock.unlock()
            return
        }
        taskLock.unlock()
        task.resume()
    }
    
    // MARK: - 拍后美学调色配方生成 (支持随时取消 + 防 401 死循环)
    public func fetchRetouchRecipe(
        photoId: String = UUID().uuidString,
        photoBase64: String = "dGVzdF9waG90b19iYXNlNjQ=",
        retryCount: Int = 0,
        completion: @escaping (Result<AnalyzeAndGradeData, Error>) -> Void
    ) {
        taskLock.lock()
        if retryCount == 0 {
            retouchRequestGen &+= 1
            activeRetouchTask?.cancel()
            activeRetouchTask = nil
        }
        let myGen = retouchRequestGen
        taskLock.unlock()
        
        if currentMode == .mock {
            if let mockData = loadLocalMockRetouch() {
                DispatchQueue.main.async {
                    guard self.isRetouchGenValid(myGen) else { return }
                    completion(.success(mockData))
                }
                return
            }
        }
        
        if jwtToken == nil {
            let authTask = registerDevice { [weak self] authResult in
                guard let self = self, self.isRetouchGenValid(myGen) else { return }
                switch authResult {
                case .success:
                    self.fetchRetouchRecipe(photoId: photoId, photoBase64: photoBase64, retryCount: retryCount + 1, completion: completion)
                case .failure(let err):
                    if (err as? URLError)?.code == .cancelled {
                        completion(.failure(err))
                    } else if let fallback = self.loadLocalMockRetouch() {
                        completion(.success(fallback))
                    } else {
                        completion(.failure(err))
                    }
                }
            }
            taskLock.lock()
            if myGen == retouchRequestGen { activeRetouchTask = authTask } else { authTask?.cancel() }
            taskLock.unlock()
            return
        }
        
        guard let url = URL(string: "\(baseURL)/api/v1/retouch/analyze-and-grade") else {
            DispatchQueue.main.async { completion(.failure(URLError(.badURL))) }
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = jwtToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 14.0
        
        let body: [String: Any] = [
            "client_version": "3.0.0",
            "photo_id": photoId,
            "image_meta": ["width": 720, "height": 960, "format": "jpeg"],
            "image_base64": photoBase64
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self, self.isRetouchGenValid(myGen) else { return }
            
            if let urlErr = error as? URLError, urlErr.code == .cancelled {
                DispatchQueue.main.async { completion(.failure(urlErr)) }
                return
            }
            
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 401, retryCount < 1 {
                DispatchQueue.main.async { self.jwtToken = nil }
                _ = self.registerDevice { authResult in
                    guard self.isRetouchGenValid(myGen) else { return }
                    if case .success = authResult {
                        self.fetchRetouchRecipe(photoId: photoId, photoBase64: photoBase64, retryCount: retryCount + 1, completion: completion)
                    } else if let fallback = self.loadLocalMockRetouch() {
                        completion(.success(fallback))
                    }
                }
                return
            }
            
            if let data = data,
               let envelope = try? JSONDecoder().decode(Envelope<AnalyzeAndGradeData>.self, from: data),
               let payload = envelope.data {
                DispatchQueue.main.async {
                    guard self.isRetouchGenValid(myGen) else { return }
                    completion(.success(payload))
                }
                return
            }
            
            DispatchQueue.main.async {
                guard self.isRetouchGenValid(myGen) else { return }
                if let fallback = self.loadLocalMockRetouch() {
                    completion(.success(fallback))
                } else {
                    completion(.failure(error ?? URLError(.cannotParseResponse)))
                }
            }
        }
        
        taskLock.lock()
        if myGen == retouchRequestGen {
            activeRetouchTask = task
        } else {
            taskLock.unlock()
            return
        }
        taskLock.unlock()
        task.resume()
    }
    
    // MARK: - 视频多关键帧 AI 调色配方生成 (支持随时取消 + 15s 超时 + 401 自愈)
    public func fetchVideoRetouchRecipe(
        videoId: String = UUID().uuidString,
        videoMeta: VideoMeta = VideoMeta(durationSec: 15.0, width: 1920, height: 1080),
        keyframes: [KeyframeItem] = [],
        retryCount: Int = 0,
        completion: @escaping (Result<VideoRetouchData, Error>) -> Void
    ) {
        taskLock.lock()
        if retryCount == 0 {
            videoRequestGen &+= 1
            activeVideoTask?.cancel()
            activeVideoTask = nil
        }
        let myGen = videoRequestGen
        taskLock.unlock()
        
        if currentMode == .mock {
            if let mockData = loadLocalMockVideoRetouch() {
                DispatchQueue.main.async {
                    guard self.isVideoGenValid(myGen) else { return }
                    completion(.success(mockData))
                }
                return
            }
        }
        
        if jwtToken == nil {
            let authTask = registerDevice { [weak self] authResult in
                guard let self = self, self.isVideoGenValid(myGen) else { return }
                switch authResult {
                case .success:
                    self.fetchVideoRetouchRecipe(videoId: videoId, videoMeta: videoMeta, keyframes: keyframes, retryCount: retryCount + 1, completion: completion)
                case .failure(let err):
                    if (err as? URLError)?.code == .cancelled {
                        completion(.failure(err))
                    } else if let fallback = self.loadLocalMockVideoRetouch() {
                        completion(.success(fallback))
                    } else {
                        completion(.failure(err))
                    }
                }
            }
            taskLock.lock()
            if myGen == videoRequestGen { activeVideoTask = authTask } else { authTask?.cancel() }
            taskLock.unlock()
            return
        }
        
        guard let url = URL(string: "\(baseURL)/api/v1/retouch/analyze-video") else {
            DispatchQueue.main.async { completion(.failure(URLError(.badURL))) }
            return
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = jwtToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 16.0
        
        let kfList = keyframes.map { kf -> [String: Any] in
            return [
                "timestamp_sec": kf.timestampSec,
                "frame_index": kf.frameIndex,
                "image_base64": kf.imageBase64
            ]
        }
        
        let body: [String: Any] = [
            "client_version": "3.0.0",
            "video_id": videoId,
            "video_meta": [
                "duration_sec": videoMeta.durationSec,
                "width": videoMeta.width,
                "height": videoMeta.height,
                "fps": videoMeta.fps,
                "format": videoMeta.format
            ],
            "keyframes": kfList.isEmpty ? [
                ["timestamp_sec": 0.0, "frame_index": 0, "image_base64": "dGVzdF9rZjE="],
                ["timestamp_sec": 7.5, "frame_index": 450, "image_base64": "dGVzdF9rZjI="],
                ["timestamp_sec": 14.0, "frame_index": 840, "image_base64": "dGVzdF9rZjM="]
            ] : kfList
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self, self.isVideoGenValid(myGen) else { return }
            
            if let urlErr = error as? URLError, urlErr.code == .cancelled {
                DispatchQueue.main.async { completion(.failure(urlErr)) }
                return
            }
            
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 401, retryCount < 1 {
                DispatchQueue.main.async { self.jwtToken = nil }
                _ = self.registerDevice { authResult in
                    guard self.isVideoGenValid(myGen) else { return }
                    if case .success = authResult {
                        self.fetchVideoRetouchRecipe(videoId: videoId, videoMeta: videoMeta, keyframes: keyframes, retryCount: retryCount + 1, completion: completion)
                    } else if let fallback = self.loadLocalMockVideoRetouch() {
                        completion(.success(fallback))
                    }
                }
                return
            }
            
            if let data = data,
               let envelope = try? JSONDecoder().decode(Envelope<VideoRetouchData>.self, from: data),
               let payload = envelope.data {
                DispatchQueue.main.async {
                    guard self.isVideoGenValid(myGen) else { return }
                    completion(.success(payload))
                }
                return
            }
            
            DispatchQueue.main.async {
                guard self.isVideoGenValid(myGen) else { return }
                if let fallback = self.loadLocalMockVideoRetouch() {
                    completion(.success(fallback))
                } else {
                    completion(.failure(error ?? URLError(.cannotParseResponse)))
                }
            }
        }
        
        taskLock.lock()
        if myGen == videoRequestGen {
            activeVideoTask = task
        } else {
            taskLock.unlock()
            return
        }
        taskLock.unlock()
        task.resume()
    }
    
    // MARK: - 离线 Mock 构图与调色数据桩 (对齐新 FilterCatalog)
    private func loadLocalMockComposition() -> AnalyzeCompositionData? {
        let jsonString = """
        {
          "scene_analysis": {
            "scene_type": "portrait_sunset",
            "scene_label_zh": "逆光暖阳人像",
            "confidence": 0.94,
            "detected_issues": ["headroom_too_large"]
          },
          "composition_guidance": {
            "coach_tip": "放低机位并靠近半步，主体落在上三分交点",
            "action_type": "low_angle_and_closer",
            "recommended_grid": "rule_of_thirds",
            "suggested_crop_box": {
              "ymin": 0.14,
              "xmin": 0.14,
              "ymax": 0.86,
              "xmax": 0.86
            },
            "target_pitch_adjustment_deg": 2.0,
            "navigation_vector": {
              "forward_steps": 1,
              "horizontal_translation_m": 0.0,
              "vertical_translation_cm": -10.0
            }
          },
          "filter_recommendation": {
            "recommended_lut_id": "lut_fuji_nc",
            "preset_name_zh": "富士 NC",
            "recommended_intensity": 0.88
          }
        }
        """
        guard let data = jsonString.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AnalyzeCompositionData.self, from: data)
    }
    
    private func loadLocalMockRetouch() -> AnalyzeAndGradeData? {
        let jsonString = """
        {
          "aesthetic_diagnosis": {
            "overall_critique": "主体光影层次柔和，已自动微压高光、提亮暗部细节，并匹配富士经典负片质感。",
            "target_style": "fuji_classic_negative",
            "style_name_zh": "富士 NC"
          },
          "recommended_recipe": {
            "lut_id": "lut_fuji_nc",
            "lut_intensity": 0.88,
            "parameters": {
              "exposure": 0.12,
              "contrast": 0.12,
              "highlights": -0.25,
              "shadows": 0.25,
              "temperature": 6.0,
              "tint": 1.0,
              "vibrance": 0.15,
              "saturation": 0.02,
              "vignette": -0.14,
              "grain": 0.05
            }
          }
        }
        """
        guard let data = jsonString.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AnalyzeAndGradeData.self, from: data)
    }
    
    private func loadLocalMockVideoRetouch() -> VideoRetouchData? {
        let jsonString = """
        {
          "aesthetic_diagnosis": {
            "overall_critique": "视频光比过渡平稳，已自动收敛高光、注入蓝调青橙电影氛围并保持肤色自然。",
            "target_style": "cinematic_teal_orange",
            "style_name_zh": "电影青橙",
            "camera_movement_critique": "运镜平稳，帧间曝光连续"
          },
          "recommended_recipe": {
            "lut_id": "lut_cyber_teal_orange_03",
            "lut_intensity": 0.85,
            "parameters": {
              "exposure": 0.08,
              "contrast": 0.15,
              "highlights": -0.22,
              "shadows": 0.18,
              "temperature": -6.0,
              "tint": 2.0,
              "vibrance": 0.14,
              "saturation": 0.04,
              "vignette": -0.14,
              "grain": 0.04
            }
          },
          "scene_continuity": {
            "consistency_score": 0.93,
            "detected_flickers": false
          }
        }
        """
        guard let data = jsonString.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(VideoRetouchData.self, from: data)
    }
}
