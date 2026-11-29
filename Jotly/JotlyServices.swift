import EventKit
import AVFoundation
import Foundation
import Speech
import UserNotifications
import os

enum JotlyError: LocalizedError {
    case speechPermissionDenied
    case microphonePermissionDenied
    case speechUnavailable
    case speechStartFailed(String)
    case deepSeekHTTPError(Int, String)
    case missingDeepSeekContent
    case invalidDeepSeekResponse
    case invalidDeepSeekResponseWithRaw(String)
    case notificationPermissionDenied
    case calendarPermissionDenied
    case reminderPermissionDenied
    case eventStoreUnavailable
    case calendarEventCreationFailed(String)
    case reminderCreationFailed(String)
    case unsupportedTool(String)
    case missingASRConfiguration(String)
    case invalidToolParameters(String)

    var errorDescription: String? {
        switch self {
        case .speechPermissionDenied:
            "需要语音识别权限，将你的语音转成文字。"
        case .microphonePermissionDenied:
            "需要使用麦克风来识别你的语音记录。"
        case .speechUnavailable:
            "当前设备暂时不可用语音识别。"
        case .speechStartFailed(let message):
            "启动语音识别失败：\(message)"
        case .deepSeekHTTPError(let statusCode, let message):
            "模型请求失败（\(statusCode)）：\(message)"
        case .missingDeepSeekContent:
            "模型没有返回可解析内容。"
        case .invalidDeepSeekResponse:
            "模型返回格式不是有效 JSON。"
        case .invalidDeepSeekResponseWithRaw:
            "模型返回格式不是有效 JSON。"
        case .notificationPermissionDenied:
            "需要通知权限，在重要日期前提醒你。"
        case .calendarPermissionDenied:
            "需要日历权限，把生日写进系统日历。"
        case .reminderPermissionDenied:
            "需要提醒事项权限，把生日提醒写进系统提醒事项。"
        case .eventStoreUnavailable:
            "系统日历服务暂时不可用。"
        case .calendarEventCreationFailed(let message):
            "创建系统日历事件失败：\(message)"
        case .reminderCreationFailed(let message):
            "创建系统提醒事项失败：\(message)"
        case .unsupportedTool(let value):
            "暂不支持这个操作：\(value)"
        case .missingASRConfiguration(let message):
            message
        case .invalidToolParameters(let message):
            message
        }
    }
}

final class SpeechService {
    private final class ConverterInputState: @unchecked Sendable {
        nonisolated(unsafe) var hasData = true
    }

    deinit {
        print("[SpeechService] deinit 被调用！")
    }
    nonisolated(unsafe) private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private lazy var recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))

    // 现代 iOS 26+ 语音识别属性 (使用 Any? 进行类型擦除，以确保在最低部署目标 iOS 18 下能正常编译)
    private var activeAnalyzer: Any?
    private var activeTranscriber: Any?
    private var activeTask: Task<Void, Never>?
    private var activeAnalysisTask: Task<Void, Never>?
    private var activeInputBuilder: Any?

    // 降级与缓存控制属性
    private let lock = NSLock()
    private var isUsingLegacy = false
    private var hasReceivedTranscript = false
    private var rawAudioBuffers: [AVAudioPCMBuffer] = []
    private var fallbackCheckTask: Task<Void, Never>?
    private var onTranscriptHandler: (@MainActor (String, Bool) -> Void)?
    private var onVolumeChangedHandler: (@MainActor (Float) -> Void)?

    private func withLockedState<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func resetFallbackState() {
        withLockedState {
            isUsingLegacy = false
            hasReceivedTranscript = false
            rawAudioBuffers.removeAll()
        }
    }

    private func setUsingLegacy(_ value: Bool) {
        withLockedState {
            isUsingLegacy = value
        }
    }

    private func needsModernFallback() -> Bool {
        withLockedState {
            !hasReceivedTranscript && !isUsingLegacy
        }
    }

    @available(iOS 26.0, *)
    private func setActiveInputBuilder(_ builder: AsyncStream<AnalyzerInput>.Continuation) {
        withLockedState {
            activeInputBuilder = builder
        }
    }

    private func appendRawAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        withLockedState {
            rawAudioBuffers.append(buffer)
            if rawAudioBuffers.count > 30 {
                rawAudioBuffers.removeFirst()
            }
        }
    }

    @available(iOS 26.0, *)
    private func currentRecognitionState() -> (
        useLegacy: Bool,
        legacyRequest: SFSpeechAudioBufferRecognitionRequest?,
        builder: AsyncStream<AnalyzerInput>.Continuation?
    ) {
        withLockedState {
            (
                isUsingLegacy,
                recognitionRequest,
                activeInputBuilder as? AsyncStream<AnalyzerInput>.Continuation
            )
        }
    }

    private func markTranscriptReceived() {
        withLockedState {
            hasReceivedTranscript = true
        }
    }

    private func beginLegacyFallback() -> [AVAudioPCMBuffer]? {
        withLockedState {
            guard !isUsingLegacy else { return nil }
            isUsingLegacy = true
            return rawAudioBuffers
        }
    }

    @available(iOS 26.0, *)
    private func clearModernRecognitionState() {
        withLockedState {
            if let builder = activeInputBuilder as? AsyncStream<AnalyzerInput>.Continuation {
                builder.finish()
            }
            activeInputBuilder = nil
            activeAnalyzer = nil
            activeTranscriber = nil
        }
    }

    private func setRecognitionRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        withLockedState {
            recognitionRequest = request
        }
    }

    @MainActor
    func warmup() {
        _ = self.recognizer
        _ = self.audioEngine.inputNode
        if #available(iOS 26.0, *) {
            Task {
                _ = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN"))
            }
        }
    }

    @MainActor
    func start(
        onTranscript: @escaping @MainActor (String, Bool) -> Void,
        onVolumeChanged: @escaping @MainActor (Float) -> Void
    ) async throws {
        guard await Self.requestSpeechAuthorization() else {
            throw JotlyError.speechPermissionDenied
        }
        guard await Self.requestMicrophonePermission() else {
            throw JotlyError.microphonePermissionDenied
        }

        self.onTranscriptHandler = onTranscript
        self.onVolumeChangedHandler = onVolumeChanged
        
        resetFallbackState()

        do {
            try configureAudioSession()
            
            var startedModern = false
            if #available(iOS 26.0, *) {
                let locale = Locale(identifier: "zh-CN")
                if await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil {
                    do {
                        JotlyLog.speech.info("采用 SpeechAnalyzer 实时流式识别")
                        try await startModernRecognition(onTranscript: onTranscript)
                        startedModern = true
                        
                        // 启动 1.5 秒超时降级检测任务
                        self.fallbackCheckTask = Task { [weak self] in
                            try? await Task.sleep(nanoseconds: 1_500_000_000) // 1.5 秒
                            guard let self else { return }
                            await MainActor.run {
                                let needsFallback = self.needsModernFallback()
                                
                                if needsFallback && self.audioEngine.isRunning {
                                    print("[SpeechService] 1.5秒内未收到现代识别结果，触发安全降级机制...")
                                    self.fallbackToLegacy()
                                }
                            }
                        }
                    } catch {
                        JotlyLog.speech.error("SpeechAnalyzer 启动失败: \(error.localizedDescription, privacy: .public)，将降级使用 SFSpeechRecognizer")
                    }
                } else {
                    JotlyLog.speech.info("当前系统 SpeechTranscriber 不支持 zh-CN 语言包，降级到 SFSpeechRecognizer")
                }
            }

            if !startedModern {
                setUsingLegacy(true)
                
                JotlyLog.speech.info("启动 SFSpeechRecognizer 识别方案")
                guard let recognizer, recognizer.isAvailable else {
                    throw JotlyError.speechUnavailable
                }
                try await startLegacyRecognition(using: recognizer, onTranscript: onTranscript)
            }
        } catch {
            throw JotlyError.speechStartFailed(error.localizedDescription)
        }
    }

    @MainActor
    func stop() {
        print("[SpeechService] stop() 被调用")
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        
        fallbackCheckTask?.cancel()
        fallbackCheckTask = nil
        
        resetFallbackState()
        
        // 清理 legacy 资源
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        
        // 清理 modern 资源
        if #available(iOS 26.0, *) {
            stopModernRecognition()
        }
        
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @available(iOS 26.0, *)
    @MainActor
    private func startModernRecognition(onTranscript: @escaping @MainActor (String, Bool) -> Void) async throws {
        stopModernRecognition()

        let locale = Locale(identifier: "zh-CN")
        guard let finalLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw JotlyError.speechUnavailable
        }
        
        // 使用标准的 progressiveTranscription 预设，获取最佳流式效果
        let transcriber = SpeechTranscriber(
            locale: finalLocale,
            preset: .progressiveTranscription
        )
        
        let status = await AssetInventory.status(forModules: [transcriber])
        print("[SpeechService] 语音识别资产状态: \(status)")
        if status != .installed {
            print("[SpeechService] 中文语音识别资产未完整安装 (status: \(status))，安全降级至 SFSpeechRecognizer")
            throw JotlyError.speechUnavailable
        }
        
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            print("[SpeechService] 无法获取 SpeechAnalyzer 支持的音频格式，降级至 SFSpeechRecognizer")
            throw JotlyError.speechUnavailable
        }
        print("[SpeechService] SpeechAnalyzer 目标音频格式: \(targetFormat)")

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.activeTranscriber = transcriber
        self.activeAnalyzer = analyzer

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        print("[SpeechService] 麦克风录音格式: \(recordingFormat)")
        inputNode.removeTap(onBus: 0)
        
        guard let converter = AVAudioConverter(from: recordingFormat, to: targetFormat) else {
            print("[SpeechService] 无法从 \(recordingFormat) 转换到 \(targetFormat)，将安全降级至 SFSpeechRecognizer")
            throw JotlyError.speechUnavailable
        }
        
        // 构造流式输入队列
        let (inputSequence, inputBuilder) = AsyncStream.makeStream(of: AnalyzerInput.self)
        setActiveInputBuilder(inputBuilder)
        
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            guard let self else { return }
            
            // 计算音量振幅并通知主线程
            let level = SpeechService.calculateLevel(from: buffer)
            Task { @MainActor in
                self.onVolumeChangedHandler?(level)
            }

            // 1. 复制音频帧并加入缓存队列 (用于可能发生的降级)
            if let copy = buffer.copyBuffer() {
                self.appendRawAudioBuffer(copy)
            }
            
            // 2. 检查当前是否已经降级到 legacy
            let state = self.currentRecognitionState()
            let useLegacy = state.useLegacy
            let legacyRequest = state.legacyRequest
            let builder = state.builder
            
            if useLegacy {
                legacyRequest?.append(buffer)
            } else {
                let ratio = Float(targetFormat.sampleRate) / Float(recordingFormat.sampleRate)
                let capacity = AVAudioFrameCount(Float(buffer.frameCapacity) * ratio)
                guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                    print("[SpeechService] 无法创建目标大小的 AVAudioPCMBuffer")
                    return
                }
                
                let inputState = ConverterInputState()
                let inputBlock: AVAudioConverterInputBlock = { inNumPackets, outStatus in
                    if inputState.hasData {
                        outStatus.pointee = .haveData
                        inputState.hasData = false
                        return buffer
                    } else {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                }
                
                var error: NSError?
                let status = converter.convert(to: convertedBuffer, error: &error, withInputFrom: inputBlock)
                if status == .error {
                    print("[SpeechService] 音频格式转换失败: \(String(describing: error))")
                } else {
                    builder?.yield(AnalyzerInput(buffer: convertedBuffer))
                }
            }
        }
        
        audioEngine.prepare()
        try await Task.detached(priority: .userInitiated) { [weak self] in
            try self?.audioEngine.start()
        }.value
        print("[SpeechService] AudioEngine 成功启动，开始输入流...")
        
        // 开启 Swift Concurrency 异步迭代，实时获取 partial results / final results
        let transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                print("[SpeechService] 监听 transcriber.results 异步迭代...")
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    print("[SpeechService] 收到转写文字 length=\(text.count), isFinal: \(isFinal)")
                    
                    if !text.isEmpty {
                        self.markTranscriptReceived()
                        onTranscript(text, isFinal)
                    }
                }
                print("[SpeechService] transcriber.results 迭代结束")
            } catch {
                print("[SpeechService] SpeechTranscriber 流式获取失败: \(error.localizedDescription)")
            }
        }
        
        self.activeTask = transcriptionTask
        
        // 开启分析引擎处理流式输入
        let analysisTask = Task {
            do {
                print("[SpeechService] 启动 SpeechAnalyzer.analyzeSequence...")
                let _ = try await analyzer.analyzeSequence(inputSequence)
                print("[SpeechService] SpeechAnalyzer.analyzeSequence 正常结束")
            } catch {
                print("[SpeechService] SpeechAnalyzer 结束运行，出现错误: \(error.localizedDescription)")
            }
        }
        self.activeAnalysisTask = analysisTask
    }

    @available(iOS 26.0, *)
    @MainActor
    private func fallbackToLegacy() {
        guard let buffersToFeed = beginLegacyFallback() else { return }
        
        print("[SpeechService] 正在降级到 SFSpeechRecognizer...")
        
        // 1. 停止现代识别任务 (不停止 audioEngine 录音，防止噪音或中断)
        activeTask?.cancel()
        activeTask = nil
        activeAnalysisTask?.cancel()
        activeAnalysisTask = nil
        
        clearModernRecognitionState()
        
        // 2. 初始化 SFSpeechRecognizer
        guard let recognizer, recognizer.isAvailable else {
            print("[SpeechService] 降级失败：SFSpeechRecognizer 不可用")
            self.onTranscriptHandler?("", true)
            return
        }
        
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = false
        
        setRecognitionRequest(request)
        
        // 3. 喂入缓存的音频帧 (保持用户说话内容的完整性)
        print("[SpeechService] 喂入缓存的音频帧数量: \(buffersToFeed.count)")
        for buffer in buffersToFeed {
            request.append(buffer)
        }
        
        // 4. 开启 legacy 任务
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                Task { @MainActor in
                    let text = result.bestTranscription.formattedString
                    print("[SpeechService] [Legacy] 收到转写文字 length=\(text.count), isFinal: \(result.isFinal)")
                    self.onTranscriptHandler?(text, result.isFinal)
                }
            }
            if error != nil {
                Task { @MainActor in
                    self.onTranscriptHandler?("", true)
                }
            }
        }
    }

    @available(iOS 26.0, *)
    @MainActor
    private func stopModernRecognition() {
        print("[SpeechService] stopModernRecognition() 被调用")
        activeTask?.cancel()
        activeTask = nil
        
        activeAnalysisTask?.cancel()
        activeAnalysisTask = nil
        
        if let builder = activeInputBuilder as? AsyncStream<AnalyzerInput>.Continuation {
            builder.finish()
        }
        activeInputBuilder = nil
        
        activeAnalyzer = nil
        activeTranscriber = nil
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
        #if os(iOS)
        if #available(iOS 13.0, *) {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        }
        #endif
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    @MainActor
    private func startLegacyRecognition(
        using recognizer: SFSpeechRecognizer,
        onTranscript: @escaping @MainActor (String, Bool) -> Void
    ) async throws {
        recognitionTask?.cancel()
        recognitionTask = nil

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = false
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self, weak request] buffer, _ in
            request?.append(buffer)
            
            // 计算音量振幅并通知主线程
            if let self {
                let level = SpeechService.calculateLevel(from: buffer)
                Task { @MainActor in
                    self.onVolumeChangedHandler?(level)
                }
            }
        }

        audioEngine.prepare()
        try await Task.detached(priority: .userInitiated) { [weak self] in
            try self?.audioEngine.start()
        }.value

        recognitionTask = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                Task { @MainActor in
                    onTranscript(result.bestTranscription.formattedString, result.isFinal)
                }
            }

            if error != nil {
                Task { @MainActor in
                    onTranscript("", true)
                }
            }
        }
    }

    private static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private static func requestMicrophonePermission() async -> Bool {
        if #available(iOS 17.0, *) {
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        } else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    private static func calculateLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let channelVal = channelData[0]
        let frameLength = Int(buffer.frameLength)
        if frameLength == 0 { return 0 }
        
        var sum: Float = 0
        for i in 0..<frameLength {
            let sample = channelVal[i]
            sum += sample * sample
        }
        
        let rms = sqrt(sum / Float(frameLength))
        // 使用非线性映射 (例如平方根) 放大微小音量，让音量振幅变化更加敏感和活跃
        let scaled = sqrt(rms) * 4.5
        return min(max(scaled, 0.0), 1.0)
    }
}
