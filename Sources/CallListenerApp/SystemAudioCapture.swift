import AVFoundation
import CoreMedia
import ScreenCaptureKit

enum SystemAudioCaptureError: LocalizedError {
    case noDisplay
    case missingAudioFormat
    case unsupportedAudioFormat

    var errorDescription: String? {
        switch self {
        case .noDisplay:
            return "Не найден экран для захвата системного звука"
        case .missingAudioFormat:
            return "Не удалось прочитать формат системного звука"
        case .unsupportedAudioFormat:
            return "Формат системного звука не поддерживается"
        }
    }
}

final class SystemAudioCapture: NSObject {
    static let reconnectingStatus = "Звук звонка пропал. Переподключаю захват"
    static let speechFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private static let captureSampleRate = 48_000
    private static let captureChannelCount = 2

    private let outputQueue = DispatchQueue(label: "local.call-listener.system-audio")
    private let appendSpeechBuffer: ((AVAudioPCMBuffer) -> Void)?
    private let appendAudioBuffer: (AVAudioPCMBuffer) -> Void
    private let captureHealth: (() -> AudioCaptureHealth)?
    private let appendGap: ((AVAudioFramePosition, AVAudioFormat) -> Void)?
    private let reportError: (String) -> Void
    private let reportRestored: () -> Void
    // Stream ownership and recovery run on the main actor. Only the selected
    // stream can deliver samples on outputQueue.
    private var stream: SCStream?
    private var openingStream: SCStream?
    private var openingError: Error?
    private var starting: Task<Void, Error>?
    private var watchdog: Task<Void, Never>?
    private var routeObserver: SystemAudioRouteObserver?
    private var recovery: SystemAudioRecovery?
    private var missingSignalSince: TimeInterval?
    private var canOpenStream = true
    private var outputStream: SCStream?
    private var lastOutputEnd: CMTime?
    private var joiningStream = false
    private var audioConverter: AVAudioConverter?
    private let targetFormat = SystemAudioCapture.speechFormat
    private var trailingSilentSpeechBuffersRemaining = 0
    private var forwardedBuffers = 0
    private var filteredBuffers = 0
    private var lastDiagnosticTime: TimeInterval = 0

    init(
        appendSpeechBuffer: ((AVAudioPCMBuffer) -> Void)? = nil,
        appendAudioBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        captureHealth: (() -> AudioCaptureHealth)? = nil,
        appendGap: ((AVAudioFramePosition, AVAudioFormat) -> Void)? = nil,
        reportError: @escaping (String) -> Void = { _ in },
        reportRestored: @escaping () -> Void = {}
    ) {
        self.appendSpeechBuffer = appendSpeechBuffer
        self.appendAudioBuffer = appendAudioBuffer
        self.captureHealth = captureHealth
        self.appendGap = appendGap
        self.reportError = reportError
        self.reportRestored = reportRestored
    }

    @MainActor
    func start() async throws {
        let task = Task {
            let initialStream = try await openStream()
            guard canOpenStream, !Task.isCancelled else {
                await closeStream(initialStream)
                throw CancellationError()
            }
            selectStream(initialStream)
            if captureHealth != nil { startWatchdog() }
        }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    @MainActor
    private func openStream() async throws -> SCStream {
        Diagnostics.event("capture.system.start", Diagnostics.audioRoute())
        let content = try await SCShareableContent.current
        guard canOpenStream, !Task.isCancelled else { throw CancellationError() }

        guard let display = content.displays.first else {
            throw SystemAudioCaptureError.noDisplay
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == currentPID }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )

        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.queueDepth = 1
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.sampleRate = Self.captureSampleRate
        configuration.channelCount = Self.captureChannelCount
        configuration.excludesCurrentProcessAudio = true

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: outputQueue)
        openingStream = stream
        defer {
            openingStream = nil
            openingError = nil
        }
        do {
            try await stream.startCapture()
            if let openingError { throw openingError }
        } catch {
            Diagnostics.event("capture.system.start.failed", Diagnostics.error(error))
            try? stream.removeStreamOutput(self, type: .audio)
            throw error
        }
        Diagnostics.event("capture.system.started")
        return stream
    }

    @MainActor
    private func selectStream(_ replacement: SCStream) {
        stream = replacement
        outputQueue.sync {
            joiningStream = lastOutputEnd != nil
            outputStream = replacement
        }
    }

    @MainActor
    private func startWatchdog() {
        recovery = SystemAudioRecovery(startedAt: ProcessInfo.processInfo.systemUptime)
        routeObserver = SystemAudioRouteObserver { [weak self] in
            Task { @MainActor [weak self] in self?.audioRouteDidChange() }
        }
        watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, self.canOpenStream else { return }
                await self.recoverIfNeeded()
            }
        }
    }

    @MainActor
    func audioRouteDidChange() {
        recovery?.noteRouteChange(at: ProcessInfo.processInfo.systemUptime)
    }

    @MainActor
    private func recoverIfNeeded() async {
        guard let captureHealth else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let health = captureHealth()
        if let missingSignalSince, let lastNonzero = health.lastNonzero, lastNonzero > missingSignalSince {
            self.missingSignalSince = nil
            reportRestored()
        }
        guard let reason = recovery?.pendingReason(at: now, health: health) else { return }
        recovery?.didAttempt(reason, at: now)
        if reason == .streamStopped || reason == .noBuffers, missingSignalSince == nil {
            missingSignalSince = now
            reportError(Self.reconnectingStatus)
        }
        Diagnostics.event("capture.system.recovery.begin", "reason=\(reason.rawValue)")
        do {
            let replacement = try await openStream()
            guard canOpenStream, !Task.isCancelled else {
                await closeStream(replacement)
                return
            }
            let previous = stream
            selectStream(replacement)
            Diagnostics.event("capture.system.recovery.switched", "reason=\(reason.rawValue)")
            if let previous { await closeStream(previous) }
        } catch {
            guard canOpenStream, !Task.isCancelled else { return }
            Diagnostics.event("capture.system.recovery.failed", "reason=\(reason.rawValue) \(Diagnostics.error(error))")
            if Self.userEndedCapture(error) {
                disableRecovery()
                reportError("Захват звука звонка отключён")
            }
        }
    }

    @MainActor
    func stop() async {
        disableRecovery()
        _ = try? await starting?.value
        await watchdog?.value
        watchdog = nil
        guard let stream else { return }
        self.stream = nil
        await closeStream(stream)
    }

    @MainActor
    private func disableRecovery() {
        canOpenStream = false
        routeObserver = nil
        watchdog?.cancel()
        outputQueue.sync { outputStream = nil }
    }

    @MainActor
    private func closeStream(_ stream: SCStream) async {
        Diagnostics.event("capture.system.stop.requested")
        do {
            try await stream.stopCapture()
            Diagnostics.event("capture.system.stopped", "ok")
        } catch {
            Diagnostics.event("capture.system.stopped", Diagnostics.error(error))
        }
        try? stream.removeStreamOutput(self, type: .audio)
    }

    private static func userEndedCapture(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == SCStreamErrorDomain else { return false }
        return error.code == SCStreamError.Code.userDeclined.rawValue
            || error.code == SCStreamError.Code.userStopped.rawValue
    }

    private func handle(sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }

        do {
            guard let sourceBuffer = try makeSourceBuffer(from: sampleBuffer) else { return }
            appendAudioBuffer(sourceBuffer)

            guard let appendSpeechBuffer else { return }
            let speechBuffer = try makeSpeechBuffer(from: sourceBuffer)
            if speechBuffer.frameLength > 0, shouldAppendSpeechBuffer(speechBuffer) {
                appendSpeechBuffer(speechBuffer)
                forwardedBuffers += 1
            } else {
                filteredBuffers += 1
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastDiagnosticTime >= 10 {
                Diagnostics.event("capture.system.speech_feed", "forwarded_buffers=\(forwardedBuffers) filtered_or_empty_buffers=\(filteredBuffers)")
                forwardedBuffers = 0
                filteredBuffers = 0
                lastDiagnosticTime = now
            }
        } catch {
            Diagnostics.event("capture.system.buffer.failed", Diagnostics.error(error), throttleKey: "system.buffer")
            reportError(error.localizedDescription)
        }
    }

    private func makeSourceBuffer(from sampleBuffer: CMSampleBuffer) throws -> AVAudioPCMBuffer? {
        guard let sourceFormat = sampleBuffer.audioFormat, sourceFormat.sampleRate > 0 else {
            throw SystemAudioCaptureError.missingAudioFormat
        }

        let incomingFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard incomingFrames > 0 else { return nil }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var offset = 0
        var missing: AVAudioFramePosition = 0
        if joiningStream, let previousEnd = lastOutputEnd, timestamp.isNumeric {
            let frameDelta = CMTimeSubtract(timestamp, previousEnd).seconds * sourceFormat.sampleRate
            if frameDelta.isFinite, abs(frameDelta) < Double(AVAudioFramePosition.max) {
                if frameDelta <= -Double(incomingFrames) { return nil }
                offset = Int(max(0, -frameDelta.rounded()))
                missing = AVAudioFramePosition(max(0, frameDelta.rounded()))
            }
        }
        let frameCount = AVAudioFrameCount(incomingFrames - offset)
        guard frameCount > 0 else { return nil }
        guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
            throw SystemAudioCaptureError.unsupportedAudioFormat
        }

        sourceBuffer.frameLength = frameCount
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: Int32(offset),
            frameCount: Int32(frameCount),
            into: sourceBuffer.mutableAudioBufferList
        )

        guard copyStatus == noErr else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(copyStatus),
                userInfo: [NSLocalizedDescriptionKey: "Не удалось прочитать аудиоданные"]
            )
        }

        if missing > 0 {
            appendGap?(missing, sourceFormat)
            Diagnostics.event("capture.system.recovery.gap", "frames=\(missing)")
        }
        joiningStream = false
        lastOutputEnd = timestamp.isNumeric
            ? timestamp + CMTime(value: Int64(incomingFrames), timescale: Int32(sourceFormat.sampleRate))
            : nil
        return sourceBuffer
    }

    private func makeSpeechBuffer(from sourceBuffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let sourceFormat = sourceBuffer.format

        if sourceFormat.sampleRate == targetFormat.sampleRate,
           sourceFormat.channelCount == targetFormat.channelCount,
           sourceFormat.commonFormat == targetFormat.commonFormat {
            return sourceBuffer
        }

        guard let converter = converter(from: sourceFormat) else {
            throw SystemAudioCaptureError.unsupportedAudioFormat
        }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let targetFrames = AVAudioFrameCount(Double(sourceBuffer.frameLength) * ratio) + 32
        guard let targetBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: targetFrames) else {
            throw SystemAudioCaptureError.unsupportedAudioFormat
        }

        var didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: targetBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }

            didProvideInput = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        if status == .error {
            throw conversionError ?? SystemAudioCaptureError.unsupportedAudioFormat
        }

        return targetBuffer
    }

    private func converter(from sourceFormat: AVAudioFormat) -> AVAudioConverter? {
        if let audioConverter,
           audioConverter.inputFormat.sampleRate == sourceFormat.sampleRate,
           audioConverter.inputFormat.channelCount == sourceFormat.channelCount,
           audioConverter.inputFormat.commonFormat == sourceFormat.commonFormat {
            return audioConverter
        }

        let converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
        audioConverter = converter
        return converter
    }

    private func shouldAppendSpeechBuffer(_ buffer: AVAudioPCMBuffer) -> Bool {
        if buffer.containsAudibleSignal {
            trailingSilentSpeechBuffersRemaining = 24
            return true
        }

        guard trailingSilentSpeechBuffersRemaining > 0 else {
            return false
        }

        trailingSilentSpeechBuffersRemaining -= 1
        return true
    }
}

extension SystemAudioCapture: SCStreamOutput {
    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .audio, stream === outputStream else { return }
        handle(sampleBuffer: sampleBuffer)
    }
}

private extension AVAudioPCMBuffer {
    var containsAudibleSignal: Bool {
        guard frameLength > 0,
              let floatChannelData else {
            return true
        }

        let frameCount = Int(frameLength)
        let channelCount = Int(format.channelCount)
        let step = max(1, frameCount / 512)
        var peak: Float = 0

        for channel in 0..<channelCount {
            let samples = floatChannelData[channel]
            var frame = 0

            while frame < frameCount {
                peak = max(peak, abs(samples[frame]))

                if peak > 0.00005 {
                    return true
                }

                frame += step
            }
        }

        return false
    }
}

extension SystemAudioCapture: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard canOpenStream, stream === self.stream || stream === openingStream else { return }
            Diagnostics.event("capture.system.stopped.unexpectedly", Diagnostics.error(error))
            if stream === openingStream { openingError = error }
            if Self.userEndedCapture(error) {
                disableRecovery()
                reportError("Захват звука звонка отключён")
            } else if stream === self.stream {
                recovery?.noteStreamFailure()
            }
        }
    }
}

private extension CMSampleBuffer {
    var audioFormat: AVAudioFormat? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(self),
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return nil
        }

        return AVAudioFormat(streamDescription: streamDescription)
    }
}
