import AVFoundation
import ScreenCaptureKit

enum AudioPreviewSource: Equatable {
    case microphone(MicrophoneDevice)
    case systemAudio

    @MainActor
    func start(meter: AudioHealthMonitor) async throws -> () async -> Void {
        switch self {
        case let .microphone(device):
            guard await MicrophoneCapture.requestAccess() else { throw PreviewError.microphonePermission }
            try Task.checkCancellation()
            let capture = try MicrophoneCapture(device: device, append: meter.observe)
            try await capture.start()
            return { await capture.stop() }

        case .systemAudio:
            let capture = SystemAudioCapture(appendAudioBuffer: meter.observe)
            do {
                try await capture.start()
                return { await capture.stop() }
            } catch {
                await capture.stop()
                throw error
            }
        }
    }

    static func level(for error: Error) -> AudioInputLevel {
        if case PreviewError.microphonePermission = error { return .permissionRequired }
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
            ? .permissionRequired : .captureUnavailable
    }

    private enum PreviewError: Error {
        case microphonePermission
    }
}

/// The view samples a meter while this channel owns a preview capture. Replacing
/// its source waits for the previous start and stop, then acquires the new input.
final class AudioPreviewChannel {
    private var source: AudioPreviewSource?
    private var meter: AudioHealthMonitor?
    private var inactiveLevel: AudioInputLevel = .off
    private var transition: Task<Void, Never>?
    private var stopCapture: (() async -> Void)?

    @MainActor
    var level: AudioInputLevel { meter?.inputLevel() ?? inactiveLevel }

    @MainActor
    @discardableResult
    func configure(
        source: AudioPreviewSource?,
        offLevel: AudioInputLevel = .off,
        after cleanup: Task<Void, Never>? = nil
    ) -> Task<Void, Never>? {
        if self.source == source {
            if source == nil { inactiveLevel = offLevel }
            return transition
        }

        self.source = source
        meter = nil
        inactiveLevel = source == nil ? offLevel : .connecting

        let previous = transition
        previous?.cancel()
        let next = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }

            if let stop = self.stopCapture {
                await stop()
                self.stopCapture = nil
            }
            await cleanup?.value
            guard let source, !Task.isCancelled else { return }

            let meter = AudioHealthMonitor()
            do {
                let stop = try await source.start(meter: meter)
                guard !Task.isCancelled else {
                    await stop()
                    return
                }
                self.stopCapture = stop
                self.meter = meter
            } catch {
                guard !Task.isCancelled else { return }
                self.inactiveLevel = AudioPreviewSource.level(for: error)
                Diagnostics.event("capture.preview.failed", Diagnostics.error(error))
            }
        }
        transition = next
        return next
    }
}
