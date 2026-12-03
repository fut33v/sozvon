import AudioToolbox
import AVFoundation

final class AudioSessionRecorder {
    private let queue = DispatchQueue(label: "local.call-listener.audio-recorder")
    private let url: URL
    private let health: AudioHealthMonitor
    private var audioFile: AVAudioFile?
    private var isStopped = false
    private let reportError: (String) -> Void

    init(url: URL, format: AVAudioFormat? = nil, reportError: @escaping (String) -> Void) throws {
        self.url = url
        health = AudioHealthMonitor(context: "recording=\(url.deletingPathExtension().lastPathComponent)")
        self.reportError = reportError

        if let format {
            audioFile = try AVAudioFile(forWriting: url, settings: format.settings)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        health.observe(buffer)
        guard let copiedBuffer = buffer.deepCopy() else {
            Diagnostics.event("recording.copy.failed", "recording=\(url.lastPathComponent)", throttleKey: "recording.copy")
            return
        }

        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }

            do {
                try self.file(for: copiedBuffer.format).write(from: copiedBuffer)
                self.health.wrote(copiedBuffer)
            } catch {
                self.reportWriteError(error)
            }
        }
    }

    /// Keep the call and microphone tracks aligned when no system audio was
    /// delivered during a handoff. This silence is never counted as live input.
    func appendGap(frames: AVAudioFramePosition, format: AVAudioFormat) {
        queue.async { [weak self] in
            guard let self, !self.isStopped, frames > 0, format.sampleRate >= 1 else { return }
            let blockSize = AVAudioFrameCount(min(frames, AVAudioFramePosition(format.sampleRate)))
            guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockSize) else { return }
            silence.frameLength = blockSize
            for audio in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                if let data = audio.mData { memset(data, 0, Int(audio.mDataByteSize)) }
            }

            do {
                let file = try self.file(for: format)
                var remaining = frames
                while remaining > 0 {
                    silence.frameLength = AVAudioFrameCount(min(remaining, AVAudioFramePosition(blockSize)))
                    try file.write(from: silence)
                    remaining -= AVAudioFramePosition(silence.frameLength)
                }
            } catch {
                self.reportWriteError(error)
            }
        }
    }

    private func file(for format: AVAudioFormat) throws -> AVAudioFile {
        if let audioFile { return audioFile }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        audioFile = file
        return file
    }

    private func reportWriteError(_ error: Error) {
        Diagnostics.event("recording.write.failed", "recording=\(url.lastPathComponent) \(Diagnostics.error(error))", throttleKey: url.lastPathComponent)
        reportError("Не удалось записать аудио")
    }

    var inputLevel: AudioInputLevel { health.inputLevel() }
    var captureHealth: AudioCaptureHealth { health.captureHealth }

    func stop() {
        queue.sync {
            // Without this flag a late buffer would recreate the file and wipe the take.
            isStopped = true
            audioFile = nil
            health.stop()
        }
    }
}

private extension AVAudioPCMBuffer {
    func deepCopy() -> AVAudioPCMBuffer? {
        guard let copiedBuffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameLength
        ) else {
            return nil
        }

        copiedBuffer.frameLength = frameLength

        let mutableSourceAudioBufferList = UnsafeMutablePointer(mutating: audioBufferList)
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(mutableSourceAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copiedBuffer.mutableAudioBufferList)

        for index in sourceBuffers.indices {
            guard let sourceData = sourceBuffers[index].mData,
                  let destinationData = destinationBuffers[index].mData else {
                continue
            }

            let byteCount = Int(sourceBuffers[index].mDataByteSize)
            memcpy(destinationData, sourceData, byteCount)
            destinationBuffers[index].mDataByteSize = sourceBuffers[index].mDataByteSize
        }

        return copiedBuffer
    }
}
