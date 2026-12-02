import AppKit
import AVFoundation
import Speech
import SwiftUI

final class SpeechTranscriber: NSObject, ObservableObject, @unchecked Sendable {
    @Published var selectedAudioSource: AudioSource = .callAudio
    @Published var selectedLanguage: SpeechLanguage = .russian
    @Published var selectedMicrophoneID = UserDefaults.standard.string(forKey: "selectedMicrophoneID") {
        didSet { UserDefaults.standard.set(selectedMicrophoneID, forKey: "selectedMicrophoneID") }
    }
    @Published private(set) var microphones: [MicrophoneDevice] = []
    @Published private(set) var defaultMicrophone: MicrophoneDevice?
    @Published var selectedSessionID: RecordingSession.ID? {
        didSet {
            guard oldValue != selectedSessionID else { return }

            Task { @MainActor in
                if playbackSessionID != selectedSessionID {
                    stopPlayback(resetPosition: true)
                }
            }
        }
    }
    @Published private(set) var sessions: [RecordingSession] = []
    @Published private(set) var activeSessionID: RecordingSession.ID?
    @Published private(set) var statusText = "Проверяю доступ"
    @Published private(set) var canStart = false
    @Published private(set) var isListening = false
    @Published private(set) var isStarting = false
    @Published private(set) var isPreviewVisible = false
    @Published private(set) var copyButtonTitle = "Скопировать"
    @Published private(set) var playbackSessionID: RecordingSession.ID?
    @Published var selectedPlaybackAudioMode: PlaybackAudioMode = .primary {
        didSet {
            guard oldValue != selectedPlaybackAudioMode else { return }

            Task { @MainActor in
                stopPlayback(resetPosition: true)
            }
        }
    }
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackCurrentTime: TimeInterval = 0
    @Published private(set) var playbackDuration: TimeInterval = 0

    @Published var vocabulary: String = ""
    @Published private(set) var whisperStatus = ""
    @Published private(set) var isWhisperRunning = false
    @Published private(set) var isWhisperConfigured = WhisperTranscriber.isConfigured

    private let store = RecordingStore()
    private var microphoneDevices: MicrophoneDevices?
    private var microphoneCapture: MicrophoneCapture?
    private let microphonePreview = AudioPreviewChannel()
    private let callPreview = AudioPreviewChannel()
    private var captureCleanup: Task<Void, Never>?
    private var startupID: UUID?
    private var channels: [TranscriptSpeaker: ChannelPipeline] = [:]
    private var completedChannelSegments: [TranscriptSpeaker: [TranscriptSegment]] = [:]
    private var liveWhisperSegments: [TranscriptSpeaker: [TranscriptSegment]] = [:]
    private var liveWhisperTask: Task<Void, Never>?
    private var liveWhisperChunkRecorder: LiveWhisperChunkRecorder?
    private var systemAudioCapture: SystemAudioCapture?
    private var audioPlayer: AVAudioPlayer?
    private var mixedPlaybackEngine: AVAudioEngine?
    private var mixedPlaybackNodes: [AVAudioPlayerNode] = []
    private var mixedPlaybackFiles: [AVAudioFile] = []
    private var mixedPlaybackStartedAt: Date?
    private var mixedPlaybackOffset: TimeInterval = 0
    private var loadedPlaybackAudioMode: PlaybackAudioMode?
    private var playbackTimer: Timer?
    private var copyResetWorkItem: DispatchWorkItem?
    private var sharedCurrentSessionID: RecordingSession.ID?
    private var diagnosticTimer: Timer?
    private var diagnosticRoute = ""
    private var lastRecognitionUpdate: [TranscriptSpeaker: Date] = [:]
    private var lastPersistDate: Date?
    private var pendingPersistWorkItem: DispatchWorkItem?

    override init() {
        super.init()

        Diagnostics.event("app.start", "pid=\(ProcessInfo.processInfo.processIdentifier) os=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        microphoneDevices = MicrophoneDevices { [weak self] in
            self?.refreshMicrophones()
        }
        refreshMicrophones()
        sessions = store.loadSessions()
        migrateTranscriptDirectoriesIfNeeded()
        selectedSessionID = sessions.first?.id
        sharedCurrentSessionID = sessions.first?.id

        if !sessions.isEmpty {
            store.saveSessions(
                sessions,
                activeSessionID: activeSessionID,
                currentSessionID: sharedCurrentSessionID
            )
        }
    }

    deinit {
        diagnosticTimer?.invalidate()
    }

    @MainActor
    private func startDiagnostics(session: RecordingSession) {
        lastRecognitionUpdate.removeAll()
        diagnosticRoute = Diagnostics.audioRoute()
        Diagnostics.event("session.start", "session=\(session.id) source=\(session.source.rawValue) language=\(session.language.rawValue) \(diagnosticRoute)")
        diagnosticTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let id = self.activeSessionID else { return }
                let route = Diagnostics.audioRoute()
                if route != self.diagnosticRoute {
                    Diagnostics.event("audio.route.changed", "session=\(id) old=[\(self.diagnosticRoute)] new=[\(route)]")
                    self.diagnosticRoute = route
                }
                for (speaker, pipeline) in self.channels {
                    let age = self.lastRecognitionUpdate[speaker].map { String(Int(Date().timeIntervalSince($0))) } ?? "never"
                    Diagnostics.event("recognition.health", "session=\(id) speaker=\(speaker.rawValue) task_state=\(pipeline.task.map { String($0.state.rawValue) } ?? "none") result_age_s=\(age) mic_capture_running=\(self.microphoneCapture?.isRunning == true)")
                }
            }
        }
    }

    var isActive: Bool {
        isListening || isStarting
    }

    private func refreshMicrophones() {
        microphones = MicrophoneDevices.available()
        let defaultID = MicrophoneDevices.defaultInputID()
        defaultMicrophone = microphones.first { $0.audioDeviceID == defaultID }
    }

    var selectedMicrophone: MicrophoneDevice? {
        if let selectedMicrophoneID {
            return microphones.first { $0.id == selectedMicrophoneID }
        }
        return defaultMicrophone
    }

    var activeMicrophone: MicrophoneDevice? { microphoneCapture?.device }

    @MainActor
    func setPreviewVisible(_ visible: Bool) {
        guard isPreviewVisible != visible else { return }
        isPreviewVisible = visible
        refreshAudioPreview()
    }

    @MainActor
    func refreshAudioPreview() {
        let enabled = isPreviewVisible && !isActive
        let device = selectedMicrophone
        microphonePreview.configure(
            source: enabled ? device.map(AudioPreviewSource.microphone) : nil,
            offLevel: enabled ? .unavailable : .off,
            after: captureCleanup
        )
        callPreview.configure(source: enabled ? .systemAudio : nil, after: captureCleanup)
    }

    @MainActor
    func inputLevel(for speaker: TranscriptSpeaker) -> AudioInputLevel {
        let isMicrophone = speaker == .me
        guard isActive else { return isMicrophone ? microphonePreview.level : callPreview.level }
        let enabled = isMicrophone ? selectedAudioSource.capturesMicrophone : selectedAudioSource.capturesSystemAudio
        guard enabled else { return .off }
        let level = channels[speaker]?.recorder.inputLevel ?? .noData
        return isStarting && level == .noData ? .connecting : level
    }

    var selectedSession: RecordingSession? {
        guard let selectedSessionID else { return nil }
        return sessions.first { $0.id == selectedSessionID }
    }

    var transcript: String {
        selectedSession?.displayTranscript ?? ""
    }

    var showsSplitTranscript: Bool {
        selectedSession?.source.labelsSpeakers == true
    }

    var counterpartTranscript: String {
        separatedTranscript(for: [.them, .mixed])
    }

    var ownTranscript: String {
        separatedTranscript(for: [.me])
    }

    var selectedMicAudioURL: URL? {
        guard let selectedSession else { return nil }
        return store.micAudioURL(for: selectedSession)
    }

    /// Contextual words the recognizer should expect: names, jargon, project titles.
    var vocabularyTerms: [String] {
        vocabulary
            .split { $0 == "," || $0 == "\n" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var selectedAudioURL: URL? {
        guard let selectedSession else { return nil }
        return store.audioURL(for: selectedSession)
    }

    var selectedTranscriptURL: URL? {
        guard let selectedSession else { return nil }
        return store.transcriptURL(for: selectedSession)
    }

    var selectedTranscriptPath: String {
        selectedTranscriptURL?.path ?? ""
    }

    var canSelectMixedPlaybackAudio: Bool {
        guard let selectedSession,
              selectedSession.id != activeSessionID,
              let micURL = store.micAudioURL(for: selectedSession) else {
            return false
        }

        return FileManager.default.fileExists(atPath: store.audioURL(for: selectedSession).path)
            && FileManager.default.fileExists(atPath: micURL.path)
    }

    var playbackMatchesSelectedAudio: Bool {
        playbackSessionID == selectedSessionID
            && loadedPlaybackAudioMode == effectivePlaybackAudioMode
    }

    var selectedPlaybackDurationEstimate: TimeInterval {
        guard let selectedSession else { return 0 }

        if effectivePlaybackAudioMode == .mixed {
            let primaryDuration = audioDuration(at: store.audioURL(for: selectedSession))
            let micDuration = store.micAudioURL(for: selectedSession).map { audioDuration(at: $0) } ?? 0
            return max(primaryDuration, micDuration, selectedSession.durationSeconds)
        }

        return max(audioDuration(at: store.audioURL(for: selectedSession)), selectedSession.durationSeconds)
    }

    private var selectedDisplaySegments: [TranscriptSegment] {
        guard let selectedSession else { return [] }

        if selectedSession.preferredTranscriptKind == .whisper,
           let whisperSegments = selectedSession.whisperSegments,
           !whisperSegments.isEmpty {
            return whisperSegments
        }

        return selectedSession.segments ?? []
    }

    private var effectivePlaybackAudioMode: PlaybackAudioMode {
        selectedPlaybackAudioMode == .mixed && canSelectMixedPlaybackAudio ? .mixed : .primary
    }

    var canPlaySelectedAudio: Bool {
        guard let selectedSession,
              selectedSession.id != activeSessionID else {
            return false
        }

        if effectivePlaybackAudioMode == .mixed {
            return canSelectMixedPlaybackAudio
        }

        return FileManager.default.fileExists(atPath: store.audioURL(for: selectedSession).path)
    }

    var statusColor: Color {
        if isActive {
            return .red
        }
        return canStart ? .secondary : .orange
    }

    private func separatedTranscript(for speakers: Set<TranscriptSpeaker>) -> String {
        selectedDisplaySegments
            .filter { speakers.contains($0.speaker) }
            .sorted { $0.startSeconds < $1.startSeconds }
            .map { "[\(TranscriptSegment.timecode(for: $0.startSeconds))] \($0.text)" }
            .joined(separator: "\n")
    }

    var wordCountText: String {
        let words = transcript
            .split { $0.isWhitespace || $0.isNewline }
            .count

        switch words {
        case 0:
            return "0 слов"
        case 1:
            return "1 слово"
        case 2...4:
            return "\(words) слова"
        default:
            return "\(words) слов"
        }
    }

    @MainActor
    func refreshPermissionStatus() {
        guard !isActive else { return }
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        let microphoneStatus: AVAuthorizationStatus = selectedAudioSource.capturesMicrophone
            ? AVCaptureDevice.authorizationStatus(for: .audio) : .authorized

        switch (speechStatus, microphoneStatus) {
        case (.authorized, .authorized):
            statusText = "Готов к прослушиванию"
            canStart = true
        case (.authorized, .notDetermined), (.notDetermined, .authorized), (.notDetermined, .notDetermined):
            statusText = "Готов к прослушиванию"
            canStart = true
        case (_, .denied), (_, .restricted):
            statusText = "Нет доступа к микрофону"
            canStart = false
        case (.denied, _), (.restricted, _):
            statusText = "Нет доступа к распознаванию речи"
            canStart = false
        @unknown default:
            statusText = "Не удалось проверить доступ"
            canStart = false
        }
    }

    @MainActor
    private func requestPermissions(source: AudioSource, startupID: UUID) async -> Bool {
        let speechStatus = await requestSpeechAuthorizationIfNeeded()
        guard self.startupID == startupID else { return false }
        let microphoneAllowed = source.capturesMicrophone ? await MicrophoneCapture.requestAccess() : true
        guard self.startupID == startupID else { return false }

        switch (speechStatus, microphoneAllowed) {
        case (.authorized, true):
            statusText = "Готов к прослушиванию"
            canStart = true
            return true
        case (.authorized, false):
            statusText = "Нет доступа к микрофону"
            canStart = false
            return false
        case (.denied, _), (.restricted, _):
            statusText = "Нет доступа к распознаванию речи"
            canStart = false
            return false
        case (.notDetermined, _):
            statusText = "Доступ к распознаванию речи не выбран"
            canStart = false
            return false
        @unknown default:
            statusText = "Не удалось проверить доступ"
            canStart = false
            return false
        }
    }

    @MainActor
    func toggleListening() {
        if isActive {
            stopListening()
        } else {
            Task {
                await startListening()
            }
        }
    }

    @MainActor
    func startListening() async {
        guard !isActive else { return }

        let source = selectedAudioSource
        let attempt = UUID()
        startupID = attempt
        isStarting = true
        statusText = source.connectingStatus
        defer {
            if startupID == attempt {
                startupID = nil
                isStarting = false
                refreshAudioPreview()
            }
        }

        let micStop = microphonePreview.configure(source: nil)
        let callStop = callPreview.configure(source: nil)
        await micStop?.value
        await callStop?.value
        await captureCleanup?.value
        guard startupID == attempt else { return }
        guard await requestPermissions(source: source, startupID: attempt) else { return }
        stopPlayback(resetPosition: true)
        statusText = source.connectingStatus
        let locale = Locale(identifier: selectedLanguage.rawValue)

        guard let probe = SFSpeechRecognizer(locale: locale) else {
            statusText = "Этот язык не поддерживается"
            canStart = false
            return
        }

        guard probe.isAvailable else {
            statusText = "Распознавание речи сейчас недоступно"
            return
        }

        if source.capturesMicrophone { refreshMicrophones() }
        let microphone = source.capturesMicrophone ? selectedMicrophone : nil
        if source.capturesMicrophone && microphone == nil {
            statusText = MicrophoneCaptureError.unavailable.localizedDescription
            return
        }
        let session = createSession()
        startDiagnostics(session: session)

        do {
            if source.capturesSystemAudio {
                let pipeline = try makePipeline(
                    speaker: .them,
                    locale: locale,
                    audioURL: store.audioURL(for: session),
                    transcribesLive: source.capturesSystemAudio
                )
                channels[.them] = pipeline
                try await startSystemAudioCapture(pipeline: pipeline, sessionID: session.id)
                guard activeSessionID == session.id else { return }
            }

            if let device = microphone {
                // Mic-only sessions keep writing to the primary audio file so older
                // recordings and the player keep working unchanged.
                let micURL = source.labelsSpeakers
                    ? (store.micAudioURL(for: session) ?? store.audioURL(for: session))
                    : store.audioURL(for: session)

                let pipeline = try makePipeline(
                    speaker: .me,
                    locale: locale,
                    audioURL: micURL,
                    transcribesLive: source == .microphone
                )
                channels[.me] = pipeline

                if source.labelsSpeakers {
                    let chunkRecorder = try LiveWhisperChunkRecorder(
                        sessionID: session.id,
                        chunkDurationSeconds: Self.liveWhisperChunkDurationSeconds
                    ) { [weak self] message in
                        DispatchQueue.main.async {
                            self?.whisperStatus = message
                        }
                    }

                    liveWhisperChunkRecorder = chunkRecorder
                    startLiveWhisperLoop(
                        sessionID: session.id,
                        chunkRecorder: chunkRecorder,
                        speaker: .me,
                        language: selectedLanguage,
                        vocabulary: vocabularyTerms
                    )
                }

                let chunkRecorder = liveWhisperChunkRecorder
                let capture = try MicrophoneCapture(device: device) { buffer in
                    pipeline.recorder.append(buffer)
                    pipeline.appendSpeechBuffer(buffer)
                    chunkRecorder?.append(buffer)
                }
                microphoneCapture = capture
                try await capture.start()
                guard activeSessionID == session.id else { return }
            }

            isListening = true
            statusText = source.listeningStatus
        } catch {
            guard activeSessionID == session.id else { return }
            Diagnostics.event("session.start.failed", "session=\(session.id) \(Diagnostics.error(error))")
            let failedSessionID = session.id
            stopCurrentRecognition(finalizeSession: false)
            discardSession(withID: failedSessionID)
            statusText = friendlyCaptureError(error)
        }
    }

    @MainActor
    private func makePipeline(
        speaker: TranscriptSpeaker,
        locale: Locale,
        audioURL: URL,
        transcribesLive: Bool
    ) throws -> ChannelPipeline {
        let recognizer: SFSpeechRecognizer?
        let request: SFSpeechAudioBufferRecognitionRequest?

        if transcribesLive {
            guard let liveRecognizer = SFSpeechRecognizer(locale: locale) else {
                throw NSError(
                    domain: "CallListener",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Этот язык не поддерживается"]
                )
            }

            liveRecognizer.delegate = self
            recognizer = liveRecognizer
            request = makeRecognitionRequest()
        } else {
            recognizer = nil
            request = nil
        }
        let recorder = try AudioSessionRecorder(url: audioURL) { [weak self] message in
            DispatchQueue.main.async {
                self?.statusText = message
            }
        }

        let pipeline = ChannelPipeline(
            speaker: speaker,
            recognizer: recognizer,
            request: request,
            recorder: recorder
        )

        startRecognitionTask(for: pipeline)

        return pipeline
    }

    private func makeRecognitionRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        // Names, jargon and project titles are where the recognizer slips most.
        request.contextualStrings = vocabularyTerms

        if #available(macOS 13.0, *) {
            request.addsPunctuation = true
        }

        return request
    }

    private func startRecognitionTask(for pipeline: ChannelPipeline) {
        guard let recognizer = pipeline.recognizer,
              let request = pipeline.request else {
            return
        }

        let speaker = pipeline.speaker
        let sessionID = activeSessionID
        let diagnosticSession = sessionID?.uuidString ?? "none"
        Diagnostics.event("recognition.start", "session=\(diagnosticSession) speaker=\(speaker.rawValue) locale=\(recognizer.locale.identifier) available=\(recognizer.isAvailable) on_device_supported=\(recognizer.supportsOnDeviceRecognition) on_device_required=\(request.requiresOnDeviceRecognition)")

        pipeline.task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }

            if let result {
                let rawSegments = result.bestTranscription.segments.map {
                    RecognizedWord(
                        substring: $0.substring,
                        timestamp: $0.timestamp,
                        duration: $0.duration
                    )
                }
                let formatted = result.bestTranscription.formattedString

                DispatchQueue.main.async {
                    guard self.activeSessionID == sessionID else { return }
                    self.updateChannel(
                        speaker: speaker,
                        rawSegments: rawSegments,
                        formatted: formatted
                    )
                }
            }

            if error != nil || result?.isFinal == true {
                Diagnostics.event("recognition.finished", "session=\(diagnosticSession) speaker=\(speaker.rawValue) final=\(result?.isFinal ?? false) error=\(error.map { Diagnostics.error($0) } ?? "none")")
                DispatchQueue.main.async {
                    guard self.activeSessionID == sessionID else { return }
                    self.channelDidFinish(
                        speaker: speaker,
                        error: error
                    )
                }
            }
        }
    }

    @MainActor
    private func updateChannel(
        speaker: TranscriptSpeaker,
        rawSegments: [RecognizedWord],
        formatted: String
    ) {
        guard let pipeline = channels[speaker] else {
            return
        }

        lastRecognitionUpdate[speaker] = Date()
        Diagnostics.event("recognition.result", "session=\(activeSessionID?.uuidString ?? "none") speaker=\(speaker.rawValue) words=\(rawSegments.count) chars=\(formatted.count)", throttleKey: "recognition.\(speaker.rawValue)")
        pipeline.segments = TranscriptSegment.utterances(from: rawSegments, speaker: speaker)
        pipeline.formattedString = formatted

        updateActiveTranscript()
    }

    /// One channel failing must not discard the other channel's transcript, so the
    /// session is only finalized once every channel has stopped.
    @MainActor
    private func channelDidFinish(
        speaker: TranscriptSpeaker,
        error: Error?
    ) {
        guard let pipeline = channels[speaker] else {
            return
        }

        if selectedAudioSource.labelsSpeakers {
            guard pipeline.stopRecognition() else { return }
            updateActiveTranscript()

            if let error {
                statusText = "\(speaker.title): live остановлен, запись продолжается (\(error.localizedDescription))"
            }

            return
        }

        if !pipeline.segments.isEmpty {
            completedChannelSegments[speaker, default: []].append(contentsOf: pipeline.segments)
        }

        channels[speaker] = nil
        pipeline.stop()

        guard channels.isEmpty else {
            if error != nil {
                statusText = "\(speaker.title): канал остановлен, продолжаю"
            }
            updateActiveTranscript()
            return
        }

        stopCurrentRecognition(finalizeSession: true)
        statusText = error?.localizedDescription ?? "Готов к прослушиванию"
    }

    @MainActor
    func stopListening() {
        stopCurrentRecognition(finalizeSession: true)
        statusText = canStart ? "Готов к прослушиванию" : statusText
    }

    @MainActor
    func clearTranscript() {
        guard let selectedSessionID,
              let index = sessions.firstIndex(where: { $0.id == selectedSessionID }) else {
            return
        }

        sessions[index].transcript = ""
        sessions[index].segments = []
        sessions[index].whisperTranscript = nil
        sessions[index].whisperSegments = nil
        sessions[index].preferredTranscriptKind = .live
        sessions[index].updatedAt = Date()
        persistSessions()
    }

    @MainActor
    func copyTranscript() {
        guard !transcript.isEmpty else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript, forType: .string)

        copyResetWorkItem?.cancel()
        copyButtonTitle = "Скопировано"

        let item = DispatchWorkItem { [weak self] in
            self?.copyButtonTitle = "Скопировать"
        }
        copyResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    var canRunWhisper: Bool {
        guard let selectedSession, selectedSession.id != activeSessionID else { return false }
        guard isWhisperConfigured, !isWhisperRunning else { return false }
        return FileManager.default.fileExists(atPath: store.audioURL(for: selectedSession).path)
    }

    var selectedTranscriptKind: TranscriptKind {
        selectedSession?.preferredTranscriptKind ?? .live
    }

    @MainActor
    func refreshWhisperAvailability() {
        isWhisperConfigured = WhisperTranscriber.isConfigured
    }

    @MainActor
    private func startLiveWhisperLoop(
        sessionID: RecordingSession.ID,
        chunkRecorder: LiveWhisperChunkRecorder,
        speaker: TranscriptSpeaker,
        language: SpeechLanguage,
        vocabulary: [String]
    ) {
        liveWhisperTask?.cancel()
        liveWhisperSegments[speaker] = []

        Diagnostics.event("whisper.live.start", "session=\(sessionID) configured=\(isWhisperConfigured) chunk_s=\(Self.liveWhisperChunkDurationSeconds)")
        guard isWhisperConfigured else {
            whisperStatus = "Whisper не настроен: свой голос online не подтягиваю"
            return
        }

        whisperStatus = "Я: online с задержкой через Whisper"

        liveWhisperTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let chunks = chunkRecorder.drainCompletedChunks()

                guard !chunks.isEmpty else {
                    try? await Task.sleep(nanoseconds: Self.liveWhisperPollIntervalNanoseconds)
                    continue
                }

                if !chunks.isEmpty { Diagnostics.event("whisper.live.batch", "session=\(sessionID) queued_chunks=\(chunks.count)") }
                for chunk in chunks {
                    let chunkStarted = ProcessInfo.processInfo.systemUptime
                    Diagnostics.event("whisper.live.chunk.start", "session=\(sessionID) offset_s=\(chunk.startSeconds)")
                    defer { try? FileManager.default.removeItem(at: chunk.url) }

                    do {
                        let segments = try WhisperTranscriber.transcribe(
                            inputs: [WhisperTranscriber.Input(audioURL: chunk.url, speaker: speaker)],
                            language: language,
                            vocabulary: vocabulary,
                            threadCount: 2
                        ) { _ in }
                            .map { $0.offset(by: chunk.startSeconds) }

                        Diagnostics.event("whisper.live.chunk.done", "session=\(sessionID) offset_s=\(chunk.startSeconds) elapsed_s=\(ProcessInfo.processInfo.systemUptime - chunkStarted) segments=\(segments.count)")
                        guard !Task.isCancelled else { break }

                        await MainActor.run { [weak self] in
                            guard let self,
                                  self.activeSessionID == sessionID else {
                                return
                            }

                            self.liveWhisperSegments[speaker, default: []].append(contentsOf: segments)
                            self.liveWhisperSegments[speaker]?.sort { $0.startSeconds < $1.startSeconds }
                            self.whisperStatus = "Я: online обновлено"
                            self.updateActiveTranscript()
                        }
                    } catch {
                        let kind: String
                        if case WhisperError.emptyResult = error { kind = "empty" } else { kind = Diagnostics.error(error) }
                        Diagnostics.event("whisper.live.chunk.failed", "session=\(sessionID) offset_s=\(chunk.startSeconds) elapsed_s=\(ProcessInfo.processInfo.systemUptime - chunkStarted) reason=\(kind)")
                        guard !Task.isCancelled else { break }

                        if case WhisperError.emptyResult = error {
                            continue
                        }

                        await MainActor.run { [weak self] in
                            guard let self,
                                  self.activeSessionID == sessionID else {
                                return
                            }

                            self.whisperStatus = "Я online: \(error.localizedDescription)"
                        }
                    }
                }
            }
        }
    }

    /// Re-runs the finished recording through whisper.cpp. The live Apple Speech pass
    /// stays untouched so both versions remain available.
    @MainActor
    func runWhisperOnSelectedSession() {
        guard let session = selectedSession,
              session.id != activeSessionID,
              !isWhisperRunning else {
            return
        }

        let inputs = whisperInputs(for: session)

        guard !inputs.isEmpty else {
            whisperStatus = "Нет аудиофайла для распознавания"
            return
        }

        isWhisperRunning = true
        whisperStatus = "Whisper: запускаю"

        let language = session.language
        let terms = vocabularyTerms
        let labelSpeakers = session.source.labelsSpeakers
        let sessionID = session.id

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            do {
                let segments = try WhisperTranscriber.transcribe(
                    inputs: inputs,
                    language: language,
                    vocabulary: terms
                ) { message in
                    Task { @MainActor in
                        self.whisperStatus = message
                    }
                }

                await MainActor.run {
                    self.applyWhisperResult(segments, to: sessionID, labelSpeakers: labelSpeakers)
                }
            } catch {
                await MainActor.run {
                    self.isWhisperRunning = false
                    self.whisperStatus = error.localizedDescription
                }
            }
        }
    }

    @MainActor
    func toggleTranscriptKind() {
        guard let selectedSessionID,
              let index = sessions.firstIndex(where: { $0.id == selectedSessionID }),
              sessions[index].hasWhisperTranscript else {
            return
        }

        sessions[index].preferredTranscriptKind =
            sessions[index].preferredTranscriptKind == .whisper ? .live : .whisper
        sessions[index].updatedAt = Date()
        persistSessions()
    }

    private func whisperInputs(for session: RecordingSession) -> [WhisperTranscriber.Input] {
        var inputs: [WhisperTranscriber.Input] = []

        // Without a separate mic file the single recording belongs to whichever
        // side that session actually captured.
        let primarySpeaker: TranscriptSpeaker = session.source.capturesSystemAudio ? .them : .me
        inputs.append(
            WhisperTranscriber.Input(audioURL: store.audioURL(for: session), speaker: primarySpeaker)
        )

        if let micURL = store.micAudioURL(for: session) {
            inputs.append(WhisperTranscriber.Input(audioURL: micURL, speaker: .me))
        }

        return inputs.filter { FileManager.default.fileExists(atPath: $0.audioURL.path) }
    }

    @MainActor
    private func applyWhisperResult(
        _ segments: [TranscriptSegment],
        to id: RecordingSession.ID,
        labelSpeakers: Bool
    ) {
        isWhisperRunning = false

        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            whisperStatus = "Сеанс больше не существует"
            return
        }

        sessions[index].whisperSegments = segments
        sessions[index].whisperTranscript = labelSpeakers
            ? segments.mergedTranscript()
            : segments.map(\.text).joined(separator: " ")
        sessions[index].preferredTranscriptKind = .whisper
        sessions[index].updatedAt = Date()
        persistSessions()

        whisperStatus = "Whisper: готово"
    }

    @MainActor
    func renameSelectedSession(to title: String) {
        guard let selectedSessionID else { return }
        renameSession(withID: selectedSessionID, to: title)
    }

    @MainActor
    func togglePlayback() {
        if isPlaying {
            pausePlayback()
        } else {
            playSelectedAudio()
        }
    }

    @MainActor
    func playSelectedAudio() {
        guard let selectedSession,
              selectedSession.id != activeSessionID else {
            return
        }

        do {
            if !playbackMatchesSelectedAudio {
                try loadPlayer(for: selectedSession, mode: effectivePlaybackAudioMode)
            }

            if loadedPlaybackAudioMode == .mixed {
                playMixedAudio()
            } else {
                audioPlayer?.play()
            }

            isPlaying = true
            startPlaybackTimer()
        } catch {
            statusText = "Не удалось открыть запись"
            stopPlayback(resetPosition: true)
        }
    }

    @MainActor
    func pausePlayback() {
        if loadedPlaybackAudioMode == .mixed {
            updatePlaybackTime()
            mixedPlaybackOffset = playbackCurrentTime
            mixedPlaybackStartedAt = nil
            mixedPlaybackNodes.forEach { $0.pause() }
        } else {
            audioPlayer?.pause()
        }

        isPlaying = false
        stopPlaybackTimer()
        updatePlaybackTime()
    }

    @MainActor
    func seekPlayback(to time: TimeInterval) {
        guard let selectedSession,
              selectedSession.id != activeSessionID else {
            return
        }

        do {
            if !playbackMatchesSelectedAudio {
                try loadPlayer(for: selectedSession, mode: effectivePlaybackAudioMode)
            }
        } catch {
            statusText = "Не удалось открыть запись"
            stopPlayback(resetPosition: true)
            return
        }

        if loadedPlaybackAudioMode == .mixed {
            seekMixedPlayback(to: time, resume: isPlaying)
            updatePlaybackTime()
            return
        }

        guard let audioPlayer else { return }
        audioPlayer.currentTime = min(max(0, time), audioPlayer.duration)
        updatePlaybackTime()
    }

    @MainActor
    func openSelectedAudio() {
        guard let selectedAudioURL else { return }
        NSWorkspace.shared.open(selectedAudioURL)
    }

    @MainActor
    func revealSelectedAudioInFinder() {
        guard let selectedAudioURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([selectedAudioURL])
    }

    @MainActor
    func copySelectedAudioPath() {
        guard let selectedAudioURL else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedAudioURL.path, forType: .string)
        statusText = "Путь к записи скопирован"
    }

    @MainActor
    func copySelectedTranscriptPath() {
        guard let selectedTranscriptURL else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedTranscriptURL.path, forType: .string)
        statusText = "Путь к txt скопирован"
    }

    @MainActor
    func audioURL(for session: RecordingSession) -> URL {
        store.audioURL(for: session)
    }

    @MainActor
    private func startSystemAudioCapture(pipeline: ChannelPipeline, sessionID: RecordingSession.ID) async throws {
        guard #available(macOS 13.0, *) else {
            throw NSError(
                domain: "CallListener",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Для захвата звука звонка нужна macOS 13 или новее"]
            )
        }

        let capture = SystemAudioCapture(appendSpeechBuffer: { buffer in
            pipeline.appendSpeechBuffer(buffer)
        }, appendAudioBuffer: { buffer in
            pipeline.recorder.append(buffer)
        }, reportError: { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.activeSessionID == sessionID else { return }
                self.statusText = message
            }
        })

        systemAudioCapture = capture
        try await capture.start()
    }

    @MainActor
    private func createSession() -> RecordingSession {
        let now = Date()
        let id = UUID()
        let title = Self.defaultSessionTitle(for: now)
        let session = RecordingSession(
            id: id,
            title: title,
            createdAt: now,
            updatedAt: now,
            audioFileName: "\(id.uuidString).caf",
            micAudioFileName: selectedAudioSource.labelsSpeakers
                ? "\(id.uuidString)-mic.caf"
                : nil,
            transcriptDirectoryName: store.makeTranscriptDirectoryName(
                title: title,
                createdAt: now,
                id: id
            ),
            transcript: "",
            segments: [],
            whisperTranscript: nil,
            whisperSegments: nil,
            preferredTranscriptKind: .live,
            sourceRawValue: selectedAudioSource.rawValue,
            languageRawValue: selectedLanguage.rawValue,
            durationSeconds: 0
        )

        sessions.insert(session, at: 0)
        selectedSessionID = id
        activeSessionID = id
        sharedCurrentSessionID = id
        persistSessions()

        return session
    }

    @MainActor
    private func updateActiveTranscript() {
        guard let activeSessionID,
              let index = sessions.firstIndex(where: { $0.id == activeSessionID }) else {
            return
        }

        let activeSegments = channels.values.flatMap { $0.segments }
        let completedSegments = completedChannelSegments.values.flatMap { $0 }
        let whisperSegments = liveWhisperSegments.values.flatMap { $0 }
        let allSegments = (activeSegments + completedSegments + whisperSegments)
            .sorted { $0.startSeconds < $1.startSeconds }

        sessions[index].segments = allSegments

        if sessions[index].source.labelsSpeakers {
            sessions[index].transcript = allSegments.mergedTranscript()
        } else {
            // Single channel: the recognizer's own formatting beats re-joining words.
            sessions[index].transcript = channels.values.first?.formattedString
                ?? allSegments.map(\.text).joined(separator: " ")
        }

        sessions[index].updatedAt = Date()
        persistSessionsThrottled()
    }

    @MainActor
    private func renameSession(withID id: RecordingSession.ID, to title: String) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }

        sessions[index].title = title
        sessions[index].updatedAt = Date()
        persistSessions()
    }

    @MainActor
    private func discardSession(withID id: RecordingSession.ID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }

        let session = sessions.remove(at: index)
        store.deleteAudio(for: session)
        store.deleteTranscriptFiles(for: session)
        completedChannelSegments.removeAll()
        liveWhisperSegments.removeAll()

        if selectedSessionID == id {
            selectedSessionID = sessions.first?.id
        }

        if activeSessionID == id {
            activeSessionID = nil
        }

        if sharedCurrentSessionID == id {
            sharedCurrentSessionID = sessions.first?.id
        }

        persistSessions()
    }

    @MainActor
    private func finishActiveSession() {
        guard let activeSessionID,
              let index = sessions.firstIndex(where: { $0.id == activeSessionID }) else {
            return
        }

        let now = Date()
        sessions[index].durationSeconds = max(0, now.timeIntervalSince(sessions[index].createdAt))
        sessions[index].updatedAt = now
    }

    @MainActor
    private func persistSessions() {
        pendingPersistWorkItem?.cancel()
        pendingPersistWorkItem = nil
        lastPersistDate = Date()

        store.saveSessions(
            sessions,
            activeSessionID: activeSessionID,
            currentSessionID: sharedCurrentSessionID
        )
    }

    /// Partial results arrive several times a second; writing the whole index and
    /// every transcript file that often is pure waste. Coalesce to ~1 Hz while
    /// recording, and always flush on stop via `persistSessions()`.
    @MainActor
    private func persistSessionsThrottled() {
        let minimumInterval: TimeInterval = 1

        if let lastPersistDate, Date().timeIntervalSince(lastPersistDate) < minimumInterval {
            guard pendingPersistWorkItem == nil else { return }

            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.pendingPersistWorkItem = nil
                    self.persistSessions()
                }
            }
            pendingPersistWorkItem = item

            let delay = minimumInterval - Date().timeIntervalSince(lastPersistDate)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return
        }

        persistSessions()
    }

    private func friendlyCaptureError(_ error: Error) -> String {
        let message = error.localizedDescription

        if selectedAudioSource.capturesSystemAudio {
            return message == "The user declined the application." || message.contains("declined")
                ? "Нет доступа к записи экрана или системному звуку"
                : message
        }

        return message
    }

    @MainActor
    private func loadPlayer(
        for session: RecordingSession,
        mode: PlaybackAudioMode
    ) throws {
        stopPlayback(resetPosition: true)

        switch mode {
        case .primary:
            let player = try AVAudioPlayer(contentsOf: store.audioURL(for: session))
            player.delegate = self
            player.prepareToPlay()

            audioPlayer = player
            playbackDuration = player.duration
        case .mixed:
            try loadMixedPlayer(for: session)
        }

        loadedPlaybackAudioMode = mode
        playbackSessionID = session.id
        playbackCurrentTime = 0
    }

    @MainActor
    private func stopPlayback(resetPosition: Bool) {
        audioPlayer?.stop()
        audioPlayer = nil

        mixedPlaybackNodes.forEach { $0.stop() }
        mixedPlaybackEngine?.stop()
        mixedPlaybackEngine?.reset()
        mixedPlaybackEngine = nil
        mixedPlaybackNodes = []
        mixedPlaybackFiles = []
        mixedPlaybackStartedAt = nil
        mixedPlaybackOffset = 0

        isPlaying = false
        playbackSessionID = nil
        loadedPlaybackAudioMode = nil
        playbackDuration = 0
        if resetPosition {
            playbackCurrentTime = 0
        }
        stopPlaybackTimer()
    }

    @MainActor
    private func startPlaybackTimer() {
        stopPlaybackTimer()

        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updatePlaybackTime()
            }
        }
    }

    @MainActor
    private func stopPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    @MainActor
    private func updatePlaybackTime() {
        if loadedPlaybackAudioMode == .mixed {
            if isPlaying, let mixedPlaybackStartedAt {
                playbackCurrentTime = min(
                    playbackDuration,
                    mixedPlaybackOffset + Date().timeIntervalSince(mixedPlaybackStartedAt)
                )
            } else {
                playbackCurrentTime = min(playbackDuration, mixedPlaybackOffset)
            }

            if isPlaying, playbackCurrentTime >= playbackDuration {
                mixedPlaybackNodes.forEach { $0.stop() }
                mixedPlaybackEngine?.stop()
                mixedPlaybackStartedAt = nil
                mixedPlaybackOffset = playbackDuration
                isPlaying = false
                stopPlaybackTimer()
            }
            return
        }

        guard let audioPlayer else {
            playbackCurrentTime = 0
            playbackDuration = 0
            return
        }

        playbackCurrentTime = audioPlayer.currentTime
        playbackDuration = audioPlayer.duration
        isPlaying = audioPlayer.isPlaying
    }

    @MainActor
    private func loadMixedPlayer(for session: RecordingSession) throws {
        guard let micURL = store.micAudioURL(for: session) else {
            throw NSError(
                domain: "CallListener",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Нет файла микрофона"]
            )
        }

        let primaryFile = try AVAudioFile(forReading: store.audioURL(for: session))
        let micFile = try AVAudioFile(forReading: micURL)
        let engine = AVAudioEngine()
        let primaryNode = AVAudioPlayerNode()
        let micNode = AVAudioPlayerNode()

        engine.attach(primaryNode)
        engine.attach(micNode)
        engine.connect(primaryNode, to: engine.mainMixerNode, format: primaryFile.processingFormat)
        engine.connect(micNode, to: engine.mainMixerNode, format: micFile.processingFormat)
        engine.prepare()

        mixedPlaybackEngine = engine
        mixedPlaybackNodes = [primaryNode, micNode]
        mixedPlaybackFiles = [primaryFile, micFile]
        mixedPlaybackOffset = 0
        mixedPlaybackStartedAt = nil
        playbackDuration = max(duration(of: primaryFile), duration(of: micFile))

        scheduleMixedPlayback(from: 0)
    }

    @MainActor
    private func playMixedAudio() {
        guard let engine = mixedPlaybackEngine else { return }

        do {
            if !engine.isRunning {
                try engine.start()
            }

            mixedPlaybackNodes.forEach { node in
                if !node.isPlaying {
                    node.play()
                }
            }
            mixedPlaybackStartedAt = Date()
        } catch {
            statusText = "Не удалось воспроизвести совмещенную запись"
            stopPlayback(resetPosition: true)
        }
    }

    @MainActor
    private func seekMixedPlayback(to time: TimeInterval, resume: Bool) {
        let clampedTime = min(max(0, time), playbackDuration)
        mixedPlaybackNodes.forEach { $0.stop() }
        mixedPlaybackOffset = clampedTime
        mixedPlaybackStartedAt = nil

        scheduleMixedPlayback(from: clampedTime)

        if resume {
            playMixedAudio()
        }
    }

    @MainActor
    private func scheduleMixedPlayback(from time: TimeInterval) {
        for (node, file) in zip(mixedPlaybackNodes, mixedPlaybackFiles) {
            let sampleRate = file.processingFormat.sampleRate
            let startFrame = AVAudioFramePosition(time * sampleRate)
            guard startFrame < file.length else { continue }

            let frameCount = AVAudioFrameCount(file.length - startFrame)
            node.scheduleSegment(
                file,
                startingFrame: startFrame,
                frameCount: frameCount,
                at: nil
            )
        }
    }

    private func audioDuration(at url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return duration(of: file)
    }

    private func duration(of file: AVAudioFile) -> TimeInterval {
        guard file.processingFormat.sampleRate > 0 else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    @MainActor
    private func stopCurrentRecognition(finalizeSession: Bool) {
        let hadActiveSession = activeSessionID != nil
        if let id = activeSessionID { Diagnostics.event("session.stop", "session=\(id) finalize=\(finalizeSession)") }
        diagnosticTimer?.invalidate()
        diagnosticTimer = nil

        if finalizeSession {
            updateActiveTranscript()
        }

        liveWhisperTask?.cancel()
        liveWhisperTask = nil
        liveWhisperChunkRecorder?.stop()
        liveWhisperChunkRecorder = nil

        let systemCapture = systemAudioCapture
        let micCapture = microphoneCapture
        systemAudioCapture = nil
        microphoneCapture = nil
        if micCapture != nil || systemCapture != nil {
            let previous = captureCleanup
            captureCleanup = Task {
                await previous?.value
                await micCapture?.stop()
                await systemCapture?.stop()
            }
        }

        // Clear first: stopping a pipeline re-enters channelDidFinish.
        let activePipelines = channels
        channels.removeAll()
        activePipelines.values.forEach { $0.stop() }

        if finalizeSession {
            finishActiveSession()
        }

        activeSessionID = nil
        startupID = nil
        isListening = false
        isStarting = false

        if finalizeSession && hadActiveSession {
            persistSessions()
        }

        completedChannelSegments.removeAll()
        liveWhisperSegments.removeAll()
        refreshAudioPreview()
    }

    private func requestSpeechAuthorizationIfNeeded() async -> SFSpeechRecognizerAuthorizationStatus {
        let currentStatus = SFSpeechRecognizer.authorizationStatus()
        guard currentStatus == .notDetermined else { return currentStatus }

        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static let liveWhisperChunkDurationSeconds: TimeInterval = 8
    private static let liveWhisperPollIntervalNanoseconds: UInt64 = 1_000_000_000

    private static func defaultSessionTitle(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM HH:mm"
        return "Сеанс \(formatter.string(from: date))"
    }

    private func migrateTranscriptDirectoriesIfNeeded() {
        var didChange = false

        for index in sessions.indices where sessions[index].transcriptDirectoryName == nil {
            sessions[index].transcriptDirectoryName = store.makeTranscriptDirectoryName(
                title: sessions[index].title,
                createdAt: sessions[index].createdAt,
                id: sessions[index].id
            )
            didChange = true
        }

        if didChange {
            store.saveSessions(sessions, currentSessionID: sessions.first?.id)
        }
    }
}

extension SpeechTranscriber: SFSpeechRecognizerDelegate {
    func speechRecognizer(_ speechRecognizer: SFSpeechRecognizer, availabilityDidChange available: Bool) {
        DispatchQueue.main.async {
            self.canStart = available
            if !available && self.isListening {
                self.stopCurrentRecognition(finalizeSession: true)
            }
            self.statusText = available ? "Готов к прослушиванию" : "Распознавание речи сейчас недоступно"
        }
    }
}

extension SpeechTranscriber: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            player.currentTime = 0
            self.isPlaying = false
            self.playbackCurrentTime = 0
            self.stopPlaybackTimer()
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async {
            self.statusText = "Не удалось воспроизвести запись"
            self.stopPlayback(resetPosition: true)
        }
    }
}

/// One capture channel: its own recorder, recognizer and running transcript.
private final class ChannelPipeline {
    let speaker: TranscriptSpeaker
    let recognizer: SFSpeechRecognizer?
    let request: SFSpeechAudioBufferRecognitionRequest?
    let recorder: AudioSessionRecorder
    private let speechLock = NSLock()
    private var acceptsSpeechBuffers: Bool
    var task: SFSpeechRecognitionTask?
    var segments: [TranscriptSegment] = []
    var formattedString = ""

    init(
        speaker: TranscriptSpeaker,
        recognizer: SFSpeechRecognizer?,
        request: SFSpeechAudioBufferRecognitionRequest?,
        recorder: AudioSessionRecorder
    ) {
        self.speaker = speaker
        self.recognizer = recognizer
        self.request = request
        self.recorder = recorder
        acceptsSpeechBuffers = request != nil
    }

    func appendSpeechBuffer(_ buffer: AVAudioPCMBuffer) {
        speechLock.lock()
        let request = acceptsSpeechBuffers ? self.request : nil
        speechLock.unlock()

        request?.append(buffer)
    }

    @discardableResult
    func stopRecognition() -> Bool {
        speechLock.lock()
        let wasAcceptingSpeechBuffers = acceptsSpeechBuffers
        let request = acceptsSpeechBuffers ? self.request : nil
        acceptsSpeechBuffers = false
        speechLock.unlock()

        guard wasAcceptingSpeechBuffers || task != nil else {
            return false
        }

        request?.endAudio()
        task?.cancel()
        task = nil
        return true
    }

    func stop() {
        stopRecognition()
        recorder.stop()
    }
}
