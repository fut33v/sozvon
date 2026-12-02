import AVFoundation

enum MicrophoneCaptureError: LocalizedError {
    case unavailable, cannotStart

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Микрофон недоступен. Выберите другой вход."
        case .cannotStart: return "Не удалось подключить выбранный микрофон"
        }
    }
}

final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let device: MicrophoneDevice

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let sessionQueue = DispatchQueue(label: "local.call-listener.microphone-session")
    private let sampleQueue = DispatchQueue(label: "local.call-listener.microphone-samples")
    private let append: (AVAudioPCMBuffer) -> Void
    private var runtimeErrorObserver: NSObjectProtocol?

    var isRunning: Bool { session.isRunning }

    init(device: MicrophoneDevice, append: @escaping (AVAudioPCMBuffer) -> Void) throws {
        guard let captureDevice = AVCaptureDevice(uniqueID: device.id),
              captureDevice.isConnected, captureDevice.hasMediaType(.audio) else {
            throw MicrophoneCaptureError.unavailable
        }

        self.device = device
        self.append = append
        super.init()

        let input = try AVCaptureDeviceInput(device: captureDevice)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw MicrophoneCaptureError.cannotStart }
        session.addInput(input)

        output.audioSettings = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
        ]
        guard session.canAddOutput(output) else { throw MicrophoneCaptureError.cannotStart }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: session, queue: nil
        ) { notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
            Diagnostics.event("capture.mic.runtime.failed", "device=\(device.audioDeviceID) \(error.map { Diagnostics.error($0) } ?? "unknown")")
        }
    }

    deinit {
        if let runtimeErrorObserver { NotificationCenter.default.removeObserver(runtimeErrorObserver) }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [self] in
                Diagnostics.event("capture.mic.start", "device=\(device.audioDeviceID) \(Diagnostics.audioRoute())")
                session.startRunning()
                guard session.isRunning else {
                    continuation.resume(throwing: MicrophoneCaptureError.cannotStart)
                    return
                }
                Diagnostics.event("capture.mic.started", "device=\(device.audioDeviceID) running=true")
                continuation.resume()
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                output.setSampleBufferDelegate(nil, queue: nil)
                if session.isRunning {
                    session.stopRunning()
                    Diagnostics.event("capture.mic.stopped", "device=\(device.audioDeviceID)")
                }
                continuation.resume()
            }
        }
    }

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, CMSampleBufferDataIsReady(sampleBuffer),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: stream),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }

        buffer.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList
        )
        guard status == noErr else {
            Diagnostics.event("capture.mic.buffer.failed", "status=\(status)", throttleKey: "mic.buffer")
            return
        }
        append(buffer)
    }
}
