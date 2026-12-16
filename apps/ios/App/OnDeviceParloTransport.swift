import AVFoundation
import Foundation
import MuralCore
import Speech
import os

/// Thread-safe audio capture state holder accessed by CoreAudio real-time tap.
private final class AudioState: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var _isCapturingAudio: Bool = false
    private var _latestRMS: Float = 0.0

    var isCapturingAudio: Bool {
        get {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return _isCapturingAudio
        }
        set {
            os_unfair_lock_lock(&lock)
            _isCapturingAudio = newValue
            os_unfair_lock_unlock(&lock)
        }
    }

    var latestRMS: Float {
        get {
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            return _latestRMS
        }
        set {
            os_unfair_lock_lock(&lock)
            _latestRMS = newValue
            os_unfair_lock_unlock(&lock)
        }
    }
}

/// On-device Parlo transport conforming to the interface expected by `ConversationCoordinator`.
///
/// Implements:
/// - 100% on-device speech recognition via `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`).
/// - Deterministic silence endpointing driven by ASR token stability (1.3s) and absolute turn timeout (10s).
/// - Monotonic session-relative timestamps and stable utterance fragment IDs for accurate passage grouping.
/// - Half-duplex handoff: ASR is paused while `AVSpeechSynthesizer` speaks.
/// - Tap-to-interrupt (barge-in): immediate TTS cutoff returning to Listening.
/// - 10 Hz EMA level metering for `MuralOrb`.
/// - Bounded FIFO turn queue with strict 1:1 transcript / KV-cache parity and session-scoped cancellation guards.
@MainActor
public final class OnDeviceParloTransport: NSObject {
    private static let maxPendingTurns = 8
    private static let maxPendingCorrectionChecks = 8

    private enum TurnKind: Equatable {
        case greeting
        case checkIn
        case help
        case userUtterance
    }

    private struct TurnRequest {
        let kind: TurnKind
        let learnerUtterance: String
        let fragmentID: String?
        let cueDirective: String?
    }

    private struct PendingCorrectionCheck: Identifiable {
        let id = UUID()
        let targetFragmentID: String?
        let previousPartnerTurn: String?
        let learnerUtterance: String
    }

    public var onEvent: (([String: Any]) -> Void)?
    public var onLevels: ((Double, Double) -> Void)?
    public var onFailure: ((String) -> Void)?
    public var onHostedLease: ((Any) -> Void)?

    public private(set) var started = false
    public private(set) var isMuted = false

    private var sessionID = UUID()
    private var sessionStartUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var timeline = TurnTimeline()

    private var audioEngine: AVAudioEngine?
    private var isTapInstalled = false
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var currentRecognitionTaskID: UUID?

    private let audioState = AudioState()

    private let synthesizer = AVSpeechSynthesizer()
    private var isSynthesizerSpeaking = false
    private var activeUtterance: AVSpeechUtterance?
    private var activeUtteranceSessionID: UUID?

    private let modelProvider: any RoleplayModelProviding
    private let promptBuilder = PromptBuilder()
    private let condenser = TranscriptCondenser()
    private let gate = CorrectionGate(languageID: "en")

    private var activeInstructions: String = ""
    private var pendingDirectives: [String] = []
    private var currentTheme: ConversationTheme?
    private var learnerState: LearnerState?
    private var interests: String = ""
    private var conversationHistory: ConversationHistory = .empty
    private var exchangeIndex = 0

    // Audio & silence tracking
    private var currentUtteranceText = ""
    private var currentUtteranceFragmentID: String?
    private var lastASRTokenTime: Date?
    private var utteranceStartTime: Date?
    private var silenceCheckTimer: Task<Void, Never>?
    private var levelMeterTimer: Task<Void, Never>?
    private var turnTask: Task<Void, Never>?
    private var correctionTask: Task<Void, Never>?

    private var currentInputRMS: Double = 0.0
    private var smoothedInputLevel: Double = 0.0
    private var smoothedOutputLevel: Double = 0.0

    private var isThinking = false
    private var pendingTurns: [TurnRequest] = []
    private var pendingCorrectionChecks: [PendingCorrectionCheck] = []
    private var isClosing = false

    public init(modelProvider: any RoleplayModelProviding = ModelProviderFactory.makeRoleplayModel()) {
        self.modelProvider = modelProvider
        super.init()
        self.synthesizer.delegate = self
    }

    deinit {
        silenceCheckTimer?.cancel()
        levelMeterTimer?.cancel()
        turnTask?.cancel()
        correctionTask?.cancel()
    }

    // MARK: - Context Configuration

    public func setTheme(_ theme: ConversationTheme?) {
        self.currentTheme = theme
    }

    public func setLearnerContext(learner: LearnerState?, interests: String) {
        self.learnerState = learner
        self.interests = interests
    }

    // MARK: - Monotonic Timestamps & Thinking State

    private func nextTimestampRange(
        for speaker: Speaker,
        estimatedDurationMS: Int,
        completesTurn: Bool
    ) -> (startMS: Int, endMS: Int) {
        let elapsedMS = max(0, Int((ProcessInfo.processInfo.systemUptime - sessionStartUptime) * 1000))
        return timeline.nextRange(
            for: speaker,
            elapsedMS: elapsedMS,
            estimatedDurationMS: estimatedDurationMS,
            completesTurn: completesTurn
        )
    }

    private func setThinking(_ active: Bool) {
        guard isThinking != active else { return }
        isThinking = active
        onEvent?([
            "type": "session.thinking",
            "active": active
        ])
    }

    private func appendPendingDirective(_ directive: String) {
        let trimmed = directive.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if pendingDirectives.last != trimmed {
            pendingDirectives.append(trimmed)
        }
    }

    private func consumeCoalescedDirective(cueDirective: String?) -> String? {
        var parts = pendingDirectives
        pendingDirectives.removeAll()
        if let cue = cueDirective?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cue.isEmpty,
           parts.last != cue {
            parts.append(cue)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ")
    }

    // MARK: - Permissions

    private func requestPermissions() async -> Bool {
        #if !os(iOS)
        return true
        #else
        if AVAudioApplication.shared.recordPermission == .denied {
            return false
        }
        if AVAudioApplication.shared.recordPermission != .granted {
            guard await AVAudioApplication.requestRecordPermission() else {
                return false
            }
        }

        if SFSpeechRecognizer.authorizationStatus() == .denied || SFSpeechRecognizer.authorizationStatus() == .restricted {
            return false
        }
        if SFSpeechRecognizer.authorizationStatus() != .authorized {
            let speechStatus = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
            guard speechStatus == .authorized else { return false }
        }

        return true
        #endif
    }

    // MARK: - Transport Lifecycle

    public func connect(
        api: APIClient,
        instructions: String,
        history: [[String: Any]] = [],
        hosted: Any? = nil,
        theme: ConversationTheme? = nil,
        learner: LearnerState? = nil,
        interests: String = ""
    ) async throws {
        disconnect()

        let connectingSessionID = UUID()
        self.sessionID = connectingSessionID
        self.sessionStartUptime = ProcessInfo.processInfo.systemUptime
        self.timeline.reset()
        self.activeInstructions = instructions
        self.pendingDirectives = []
        self.pendingTurns = []
        self.pendingCorrectionChecks = []
        self.currentTheme = theme
        self.learnerState = learner
        self.interests = interests
        self.conversationHistory = .empty
        self.exchangeIndex = 0
        self.currentUtteranceText = ""
        self.currentUtteranceFragmentID = nil
        self.isClosing = false
        self.isMuted = false
        self.started = false

        // Request microphone and speech recognition permissions explicitly
        guard await requestPermissions() else {
            throw NSError(domain: "chat.mural.error", code: 1, userInfo: [NSLocalizedDescriptionKey: "Microphone and speech recognition permissions are required."])
        }
        guard !Task.isCancelled, !isClosing, self.sessionID == connectingSessionID else {
            throw CancellationError()
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else {
            throw NSError(domain: "chat.mural.error", code: 3, userInfo: [NSLocalizedDescriptionKey: "English speech recognizer unavailable."])
        }
        self.speechRecognizer = recognizer

        // Configure session-scoped AVAudioSession
        try configureAudioSession()

        // Start level meter loop
        startLevelMeterLoop()

        // Reset session start uptime immediately prior to session start emission
        self.sessionStartUptime = ProcessInfo.processInfo.systemUptime
        self.timeline.reset()

        // Emit synthetic mural.session.created & session.started
        onEvent?([
            "type": "mural.session.created",
            "session": ["id": sessionID.uuidString]
        ])

        self.started = true

        onEvent?([
            "type": "session.started",
            "session": ["id": sessionID.uuidString]
        ])
    }

    public func send(_ event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String else { return false }

        switch type {
        case "session.user.typed":
            guard let rawText = event["text"] as? String else { return false }
            let typedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typedText.isEmpty else { return false }
            let fragmentID = (event["fragment_id"] as? String) ?? (event["event_id"] as? String)
            if let typedEndMS = event["end_ms"] as? Int {
                timeline.recordExternalTurn(speaker: .user, endMS: typedEndMS)
            }
            timeline.markTurnBoundary()
            enqueueTurn(TurnRequest(
                kind: .userUtterance,
                learnerUtterance: typedText,
                fragmentID: fragmentID,
                cueDirective: nil
            ), interruptSpeech: true)
            return true

        case "session.instructions.append":
            if let rawContent = event["content"] as? String {
                let content = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { return true }

                if let range = content.range(of: "The learner typed: ") {
                    let typedText = String(content[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let fragmentID = event["event_id"] as? String
                    if !typedText.isEmpty {
                        timeline.markTurnBoundary()
                        enqueueTurn(TurnRequest(
                            kind: .userUtterance,
                            learnerUtterance: typedText,
                            fragmentID: fragmentID,
                            cueDirective: nil
                        ), interruptSpeech: true)
                    }
                } else if content.contains("Check in with the learner") || content.contains("The learner has been quiet") {
                    guard !isThinking && pendingTurns.isEmpty && turnTask == nil else { return true }
                    enqueueTurn(TurnRequest(
                        kind: .checkIn,
                        learnerUtterance: "",
                        fragmentID: nil,
                        cueDirective: content
                    ), interruptSpeech: false)
                } else if content.contains("asks for help") {
                    // Never fabricate a fake learner utterance; trigger a help cue turn with coalesced pace + help directives.
                    enqueueTurn(TurnRequest(
                        kind: .help,
                        learnerUtterance: "",
                        fragmentID: nil,
                        cueDirective: content
                    ), interruptSpeech: true)
                } else if content.contains("Begin now in English")
                    || content.contains("Begin this new conversation")
                    || content.contains("Resume the conversation") {
                    enqueueTurn(TurnRequest(
                        kind: .greeting,
                        learnerUtterance: "",
                        fragmentID: nil,
                        cueDirective: content
                    ), interruptSpeech: false)
                } else {
                    if content.contains("The learner selected a theme") {
                        if let matched = ConversationTheme.shared.first(where: { content.contains($0.situation) }) {
                            self.currentTheme = matched
                        } else if content.contains("Free conversation") {
                            self.currentTheme = nil
                        }
                    }
                    appendPendingDirective(content)
                }
            }
            return true

        case "session.thinking.append":
            return true

        case "session.commentary.append":
            if let content = event["content"] as? String {
                let activeSessionID = self.sessionID
                Task { @MainActor [weak self] in
                    guard let self, !self.isClosing, self.sessionID == activeSessionID else { return }
                    self.emitOutputTranscriptDelta(text: content)
                    self.speakAudio(text: content)
                }
            }
            return true

        case "session.close":
            close()
            return true

        default:
            return true
        }
    }

    public func mute(_ muted: Bool) {
        self.isMuted = muted
        if muted {
            if !currentUtteranceText.isEmpty {
                finalizeLearnerUtterance()
            }
            stopListening()
        } else {
            if canResumeListening {
                try? startListening()
            }
        }
    }

    public func close() {
        self.isClosing = true
        self.isMuted = true
        self.pendingTurns.removeAll()
        self.pendingCorrectionChecks.removeAll()
        self.pendingDirectives.removeAll()
        turnTask?.cancel()
        turnTask = nil
        correctionTask?.cancel()
        correctionTask = nil
        silenceCheckTimer?.cancel()
        silenceCheckTimer = nil
        stopListening()
        stopSpeakingIfNeeded()
        setThinking(false)
    }

    public func disconnect() {
        close()
        // Advance sessionID on disconnect so any detached completion can never match a retired session
        self.sessionID = UUID()
        levelMeterTimer?.cancel()
        levelMeterTimer = nil
        smoothedInputLevel = 0
        smoothedOutputLevel = 0
        onLevels?(0, 0)

        stopListening()
        stopSpeakingIfNeeded()

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {}
    }

    // MARK: - Audio Session & Level Metering

    private var canResumeListening: Bool {
        !isSynthesizerSpeaking && !isThinking && turnTask == nil && pendingTurns.isEmpty && !isMuted && !isClosing
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func startLevelMeterLoop() {
        levelMeterTimer?.cancel()
        let activeSessionID = self.sessionID
        levelMeterTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, self.sessionID == activeSessionID else { return }

                // Controlled 10 Hz cadence reading atomically from audioState
                let latestRMS = Double(self.audioState.latestRMS)
                self.currentInputRMS = latestRMS

                // 10 Hz EMA smoothing
                if self.isMuted || self.isSynthesizerSpeaking || self.isThinking || !self.audioState.isCapturingAudio {
                    self.smoothedInputLevel = self.smoothedInputLevel * 0.35
                } else {
                    let target = min(1.0, latestRMS * 4.0)
                    self.smoothedInputLevel = self.smoothedInputLevel * 0.35 + target * 0.65
                }

                if self.isSynthesizerSpeaking {
                    let pulse = Double.random(in: 0.35...0.75)
                    self.smoothedOutputLevel = self.smoothedOutputLevel * 0.35 + pulse * 0.65
                } else {
                    self.smoothedOutputLevel = self.smoothedOutputLevel * 0.35
                }

                self.onLevels?(self.smoothedInputLevel, self.smoothedOutputLevel)
            }
        }
    }

    // MARK: - Listening & Silence Endpointing

    private func startListening() throws {
        guard canResumeListening else { return }
        guard !audioState.isCapturingAudio else { return }

        // Clean up any lingering request or task before starting a new listening turn
        stopListening()

        guard let recognizer = speechRecognizer, recognizer.isAvailable else { return }

        let engine = AVAudioEngine()
        self.audioEngine = engine
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            self.audioEngine = nil
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.shouldReportPartialResults = true
        self.recognitionRequest = request
        self.currentUtteranceText = ""
        self.currentUtteranceFragmentID = nil
        self.lastASRTokenTime = nil
        self.utteranceStartTime = nil

        // Set capturing flag before installing tap
        audioState.isCapturingAudio = true
        let taskID = UUID()
        let activeSessionID = self.sessionID
        self.currentRecognitionTaskID = taskID

        let state = self.audioState
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
            guard state.isCapturingAudio, let request else { return }
            request.append(buffer)

            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frames = Int(buffer.frameLength)
            if frames > 0 {
                var sum: Float = 0
                for i in 0..<frames {
                    let sample = channelData[i]
                    sum += sample * sample
                }
                state.latestRMS = sqrt(sum / Float(frames))
            }
        }
        isTapInstalled = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            if isTapInstalled {
                inputNode.removeTap(onBus: 0)
                isTapInstalled = false
            }
            audioState.isCapturingAudio = false
            self.audioEngine = nil
            throw error
        }

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.sessionID == activeSessionID,
                      self.currentRecognitionTaskID == taskID else { return }
                guard self.audioState.isCapturingAudio || !self.currentUtteranceText.isEmpty else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.handlePartialTranscription(text)
                }
            }
        }

        startSilenceCheckTimer(activeSessionID: activeSessionID)
    }

    private func stopListening() {
        silenceCheckTimer?.cancel()
        silenceCheckTimer = nil

        // 1. Set isCapturingAudio = false
        audioState.isCapturingAudio = false

        // 2. Remove input tap on bus 0 and stop engine
        if let engine = audioEngine {
            if isTapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                isTapInstalled = false
            }
            if engine.isRunning {
                engine.stop()
            }
        }
        audioEngine = nil

        // 3. Only then call recognitionRequest?.endAudio()
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        currentRecognitionTaskID = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        currentInputRMS = 0
        audioState.latestRMS = 0
    }

    private func handlePartialTranscription(_ text: String) {
        guard !isClosing else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let previousWords = currentUtteranceText.split(separator: " ").map(String.init)
        let newWords = trimmed.split(separator: " ").map(String.init)

        if utteranceStartTime == nil {
            utteranceStartTime = Date()
        }

        if newWords != previousWords {
            lastASRTokenTime = Date()
        }

        // Only emit clean deltas for newly appended words beyond what has already been emitted
        if newWords.count > previousWords.count {
            let addedWordCount = newWords.count - previousWords.count
            let newSuffix = newWords[previousWords.count...].joined(separator: " ")
            let delta = currentUtteranceText.isEmpty ? newSuffix : " " + newSuffix
            let deltaID = UUID().uuidString
            if currentUtteranceFragmentID == nil {
                currentUtteranceFragmentID = deltaID
            }
            let range = nextTimestampRange(for: .user, estimatedDurationMS: max(80, addedWordCount * 180), completesTurn: false)
            onEvent?([
                "type": "session.input_transcript.delta",
                "event_id": deltaID,
                "delta": delta,
                "start_ms": range.startMS,
                "end_ms": range.endMS
            ])
        }

        self.currentUtteranceText = trimmed
    }

    private func startSilenceCheckTimer(activeSessionID: UUID) {
        silenceCheckTimer?.cancel()
        silenceCheckTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, !self.isClosing, self.sessionID == activeSessionID else { return }

                guard !self.currentUtteranceText.isEmpty else { continue }
                let now = Date()
                let tokenSilence = self.lastASRTokenTime.map { now.timeIntervalSince($0) >= 1.3 } ?? false
                let absoluteTimeout = self.utteranceStartTime.map { now.timeIntervalSince($0) >= 10.0 } ?? false

                if tokenSilence || absoluteTimeout {
                    self.finalizeLearnerUtterance()
                    break
                }
            }
        }
    }

    private func finalizeLearnerUtterance() {
        let utterance = currentUtteranceText
        let fragmentID = currentUtteranceFragmentID
        currentUtteranceText = ""
        currentUtteranceFragmentID = nil
        stopListening()
        guard !utterance.isEmpty else { return }
        timeline.markTurnBoundary()

        enqueueTurn(TurnRequest(
            kind: .userUtterance,
            learnerUtterance: utterance,
            fragmentID: fragmentID,
            cueDirective: nil
        ), interruptSpeech: false)
    }

    // MARK: - Bounded FIFO Turn Queue, Session-Guarded Inference & Async Corrections

    private func appendPendingTurn(_ request: TurnRequest) {
        if request.kind == .help,
           let lastIndex = pendingTurns.indices.last,
           pendingTurns[lastIndex].kind == .help {
            // Coalesce consecutive .help requests without overwriting any queued .userUtterance or .greeting
            let mergedCue: String?
            switch (pendingTurns[lastIndex].cueDirective, request.cueDirective) {
            case let (lhs?, rhs?) where lhs != rhs:
                mergedCue = "\(lhs) \(rhs)"
            case let (lhs?, _):
                mergedCue = lhs
            case let (nil, rhs?):
                mergedCue = rhs
            case (nil, nil):
                mergedCue = nil
            }
            pendingTurns[lastIndex] = TurnRequest(
                kind: .help,
                learnerUtterance: "",
                fragmentID: nil,
                cueDirective: mergedCue
            )
            return
        }

        if pendingTurns.count >= Self.maxPendingTurns {
            if let cueIndex = pendingTurns.firstIndex(where: { $0.kind != .userUtterance }) {
                pendingTurns.remove(at: cueIndex)
            } else {
                pendingTurns.removeFirst()
            }
        }
        pendingTurns.append(request)
    }

    private func appendPendingCorrectionCheck(
        targetFragmentID: String?,
        previousPartnerTurn: String?,
        learnerUtterance: String
    ) {
        guard CorrectionGate.shouldEvaluateUtterance(learnerUtterance) else { return }
        if pendingCorrectionChecks.count >= Self.maxPendingCorrectionChecks {
            pendingCorrectionChecks.removeFirst()
        }
        pendingCorrectionChecks.append(PendingCorrectionCheck(
            targetFragmentID: targetFragmentID,
            previousPartnerTurn: previousPartnerTurn,
            learnerUtterance: learnerUtterance
        ))
    }

    private func enqueueTurn(_ request: TurnRequest, interruptSpeech: Bool) {
        guard !isClosing else { return }

        if request.kind == .checkIn && (isThinking || !pendingTurns.isEmpty || turnTask != nil) {
            return
        }

        stopListening()
        if interruptSpeech {
            stopSpeakingIfNeeded()
        }

        // Cancel any in-flight background correction check so conversational reply generation owns the ANE.
        // Unfinished checks remain in `pendingCorrectionChecks` and run once `pendingTurns` drains.
        correctionTask?.cancel()
        correctionTask = nil

        appendPendingTurn(request)

        guard turnTask == nil else { return }
        let activeSessionID = self.sessionID
        setThinking(true)
        turnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drainTurnQueue(activeSessionID: activeSessionID)
        }
    }

    private func cleanupTurnTaskIfCurrentSession(_ activeSessionID: UUID) {
        guard self.sessionID == activeSessionID else { return }
        turnTask = nil
        setThinking(false)
    }

    private func drainTurnQueue(activeSessionID: UUID) async {
        guard !Task.isCancelled, !isClosing, self.sessionID == activeSessionID else {
            cleanupTurnTaskIfCurrentSession(activeSessionID)
            return
        }

        setThinking(true)

        while !pendingTurns.isEmpty {
            guard !Task.isCancelled, !isClosing, self.sessionID == activeSessionID else {
                cleanupTurnTaskIfCurrentSession(activeSessionID)
                return
            }

            let request = pendingTurns.removeFirst()
            correctionTask?.cancel()
            correctionTask = nil

            let directive = consumeCoalescedDirective(cueDirective: request.cueDirective)
            let baseInstructions = promptBuilder.instructions(
                theme: currentTheme,
                learner: learnerState,
                interests: interests
            )

            let fullPromptForBudget = RoleplayPrompt(
                baseInstructions: baseInstructions,
                ephemeralDirective: directive,
                history: conversationHistory,
                learnerUtterance: request.learnerUtterance
            )

            let historySnapshot = conversationHistory
            let outcome = await condenser.condenseIfNeeded(
                instructions: fullPromptForBudget.instructions,
                history: historySnapshot,
                pendingUtterance: request.learnerUtterance,
                sessionID: activeSessionID
            )

            guard !Task.isCancelled, !isClosing, self.sessionID == activeSessionID else {
                cleanupTurnTaskIfCurrentSession(activeSessionID)
                return
            }

            self.conversationHistory = outcome.history

            let previousPartnerTurn = outcome.history.exchanges.last?.partner
            let prompt = RoleplayPrompt(
                baseInstructions: baseInstructions,
                ephemeralDirective: directive,
                history: outcome.history,
                learnerUtterance: request.learnerUtterance
            )

            do {
                let replyOutcome = try await modelProvider.generateReplyOutcome(for: prompt)
                let reply = replyOutcome.reply

                guard !Task.isCancelled, !isClosing, self.sessionID == activeSessionID else {
                    cleanupTurnTaskIfCurrentSession(activeSessionID)
                    return
                }

                // Always commit the completed exchange to `conversationHistory` AND emit its output transcript
                // delta so `SessionRecord`, `conversationHistory`, and `AFMSessionManager`'s KV cache remain 1:1.
                let exchange = ConversationExchange(
                    index: exchangeIndex,
                    learner: request.learnerUtterance,
                    partner: reply
                )
                exchangeIndex += 1
                conversationHistory = replyOutcome.effectiveHistory.appending(exchange)
                emitOutputTranscriptDelta(text: reply)

                appendPendingCorrectionCheck(
                    targetFragmentID: request.fragmentID,
                    previousPartnerTurn: previousPartnerTurn,
                    learnerUtterance: request.learnerUtterance
                )

                // If another turn was queued while this inference ran, skip AVSpeechSynthesizer playback
                // for the superseded reply so there is zero audio delay before draining the next turn.
                if !pendingTurns.isEmpty {
                    stopSpeakingIfNeeded()
                    continue
                }

                turnTask = nil
                setThinking(false)
                speakAudio(text: reply)
                startPendingCorrectionChecks(activeSessionID: activeSessionID)
                return
            } catch {
                guard !Task.isCancelled, !isClosing, self.sessionID == activeSessionID else {
                    cleanupTurnTaskIfCurrentSession(activeSessionID)
                    return
                }

                if !pendingTurns.isEmpty {
                    continue
                }

                turnTask = nil
                setThinking(false)
                onFailure?("Failed to generate response: \(error.localizedDescription)")
                if canResumeListening {
                    try? startListening()
                }
                return
            }
        }

        cleanupTurnTaskIfCurrentSession(activeSessionID)
    }

    private func startPendingCorrectionChecks(activeSessionID: UUID) {
        correctionTask?.cancel()
        correctionTask = nil

        guard !pendingCorrectionChecks.isEmpty,
              !isClosing,
              self.sessionID == activeSessionID else {
            return
        }

        correctionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while let check = self.pendingCorrectionChecks.first {
                guard !Task.isCancelled, !self.isClosing, self.sessionID == activeSessionID else {
                    return
                }
                do {
                    let suggestion = try await self.modelProvider.extractCorrection(
                        previousPartnerTurn: check.previousPartnerTurn,
                        learnerUtterance: check.learnerUtterance
                    )
                    guard !Task.isCancelled, !self.isClosing, self.sessionID == activeSessionID else {
                        return
                    }
                    self.pendingCorrectionChecks.removeAll { $0.id == check.id }

                    if let suggestion {
                        let gated = self.gate.evaluate(suggestion, learnerUtterance: check.learnerUtterance)
                        if gated.isShown {
                            var payload: [String: Any] = [
                                "type": "session.correction",
                                "correction": gated
                            ]
                            if let targetFragmentID = check.targetFragmentID, !targetFragmentID.isEmpty {
                                payload["fragment_id"] = targetFragmentID
                            }
                            self.onEvent?(payload)
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, !self.isClosing, self.sessionID == activeSessionID else {
                        return
                    }
                    self.pendingCorrectionChecks.removeAll { $0.id == check.id }
                }
            }
        }
    }

    // MARK: - Transcript Emission, Speech Synthesis (TTS) & Barge-In

    private func stopSpeakingIfNeeded() {
        activeUtterance = nil
        activeUtteranceSessionID = nil
        if isSynthesizerSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
            isSynthesizerSpeaking = false
            smoothedOutputLevel = 0
        }
    }

    public func interrupt() {
        // Non-destructive: only barge in on active TTS. `enqueueTurn` already cancels `correctionTask`
        // while preserving `pendingCorrectionChecks`.
        guard isSynthesizerSpeaking else { return }
        stopSpeakingIfNeeded()
        if canResumeListening {
            try? startListening()
        }
    }

    private func emitOutputTranscriptDelta(text: String) {
        guard !text.isEmpty && !isClosing else { return }

        let wordCount = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let estimatedDurationMS = max(400, min(15_000, wordCount * 320))
        let range = nextTimestampRange(for: .assistant, estimatedDurationMS: estimatedDurationMS, completesTurn: true)

        onEvent?([
            "type": "session.output_transcript.delta",
            "event_id": UUID().uuidString,
            "delta": text,
            "start_ms": range.startMS,
            "end_ms": range.endMS
        ])
    }

    private func speakAudio(text: String) {
        guard !text.isEmpty && !isClosing else { return }

        stopListening()
        isSynthesizerSpeaking = true

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = preferredVoice()
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.95

        activeUtterance = utterance
        activeUtteranceSessionID = sessionID
        synthesizer.speak(utterance)
    }

    private func preferredVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let candidates = voices.map { voice in
            let rank: Int
            switch voice.quality {
            case .premium: rank = 3
            case .enhanced: rank = 2
            default: rank = 1
            }
            return SpeechVoiceCandidate(
                identifier: voice.identifier,
                name: voice.name,
                language: voice.language,
                qualityRank: rank,
                isNovelty: voice.voiceTraits.contains(.isNoveltyVoice),
                isPersonal: voice.voiceTraits.contains(.isPersonalVoice)
            )
        }
        if let bestID = SpeechVoiceSelector.selectBestVoiceIdentifier(from: candidates),
           let voice = voices.first(where: { $0.identifier == bestID }) {
            return voice
        }
        return AVSpeechSynthesisVoice(language: "en-US")
    }
}

extension OnDeviceParloTransport: AVSpeechSynthesizerDelegate {
    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self,
                  self.activeUtterance === utterance,
                  self.activeUtteranceSessionID == self.sessionID else { return }
            self.activeUtterance = nil
            self.activeUtteranceSessionID = nil
            self.isSynthesizerSpeaking = false
            self.smoothedOutputLevel = 0
            if self.canResumeListening {
                try? self.startListening()
            }
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self,
                  self.activeUtterance === utterance,
                  self.activeUtteranceSessionID == self.sessionID else { return }
            self.activeUtterance = nil
            self.activeUtteranceSessionID = nil
            self.isSynthesizerSpeaking = false
            self.smoothedOutputLevel = 0
            if self.canResumeListening {
                try? self.startListening()
            }
        }
    }
}
