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
                if self.audioFile == nil {
                    self.audioFile = try AVAudioFile(
                        forWriting: self.url,
                        settings: copiedBuffer.format.settings
                    )
                }

                guard let audioFile = self.audioFile else { return }
                try audioFile.write(from: copiedBuffer)
                self.health.wrote(copiedBuffer)
            } catch {
                Diagnostics.event("recording.write.failed", "recording=\(self.url.lastPathComponent) \(Diagnostics.error(error))", throttleKey: self.url.lastPathComponent)
                self.reportError("Не удалось записать аудио")
            }
        }
    }

    var inputLevel: AudioInputLevel { health.inputLevel() }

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
