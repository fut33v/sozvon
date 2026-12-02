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
    private let reportError: (String) -> Void
    private var stream: SCStream?
    private var starting: Task<Void, Error>?
    private var audioConverter: AVAudioConverter?
    private let targetFormat = SystemAudioCapture.speechFormat
    private var trailingSilentSpeechBuffersRemaining = 0
    private var forwardedBuffers = 0
    private var filteredBuffers = 0
    private var lastDiagnosticTime: TimeInterval = 0

    init(
        appendSpeechBuffer: ((AVAudioPCMBuffer) -> Void)? = nil,
        appendAudioBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        reportError: @escaping (String) -> Void = { _ in }
    ) {
        self.appendSpeechBuffer = appendSpeechBuffer
        self.appendAudioBuffer = appendAudioBuffer
        self.reportError = reportError
    }

    @MainActor
    func start() async throws {
        let task = Task { try await startStream() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    @MainActor
    private func startStream() async throws {
        Diagnostics.event("capture.system.start", Diagnostics.audioRoute())
        let content = try await SCShareableContent.current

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

        self.stream = stream

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.startCapture { error in
                if let error {
                    Diagnostics.event("capture.system.start.failed", Diagnostics.error(error))
                    continuation.resume(throwing: error)
                } else {
                    Diagnostics.event("capture.system.started")
                    continuation.resume(returning: ())
                }
            }
        }
    }

    @MainActor
    func stop() async {
        _ = try? await starting?.value
        guard let stream else { return }
        self.stream = nil

        Diagnostics.event("capture.system.stop.requested")
        do {
            try await stream.stopCapture()
            Diagnostics.event("capture.system.stopped", "ok")
        } catch {
            Diagnostics.event("capture.system.stopped", Diagnostics.error(error))
        }
    }

    private func handle(sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }

        do {
            let sourceBuffer = try makeSourceBuffer(from: sampleBuffer)
            if sourceBuffer.frameLength > 0 {
                appendAudioBuffer(sourceBuffer)
            }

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

    private func makeSourceBuffer(from sampleBuffer: CMSampleBuffer) throws -> AVAudioPCMBuffer {
        guard let sourceFormat = sampleBuffer.audioFormat else {
            throw SystemAudioCaptureError.missingAudioFormat
        }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
            throw SystemAudioCaptureError.unsupportedAudioFormat
        }

        sourceBuffer.frameLength = frameCount
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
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
        guard type == .audio else { return }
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
        Diagnostics.event("capture.system.stopped.unexpectedly", Diagnostics.error(error))
        reportError(error.localizedDescription)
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
