import AVFoundation
import Foundation

final class LiveWhisperChunkRecorder: @unchecked Sendable {
    struct CompletedChunk: Sendable {
        let url: URL
        let startSeconds: TimeInterval
    }

    private let queue = DispatchQueue(label: "local.call-listener.live-whisper-chunks")
    private let directoryURL: URL
    private let chunkDurationSeconds: TimeInterval
    private let sessionID: RecordingSession.ID
    private let reportError: (String) -> Void

    private var currentFile: AVAudioFile?
    private var currentURL: URL?
    private var currentStartSeconds: TimeInterval = 0
    private var currentDurationSeconds: TimeInterval = 0
    private var elapsedSeconds: TimeInterval = 0
    private var chunkIndex = 0
    private var completedChunks: [CompletedChunk] = []
    private var isStopped = false

    init(
        sessionID: RecordingSession.ID,
        chunkDurationSeconds: TimeInterval,
        reportError: @escaping (String) -> Void
    ) throws {
        self.sessionID = sessionID
        self.chunkDurationSeconds = chunkDurationSeconds
        self.reportError = reportError

        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sozvon-live-whisper-\(sessionID.uuidString)", isDirectory: true)

        try? FileManager.default.removeItem(at: directoryURL)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let copiedBuffer = buffer.copyForLiveWhisperChunk() else { return }

        queue.async { [weak self] in
            self?.appendOnQueue(copiedBuffer)
        }
    }

    func drainCompletedChunks() -> [CompletedChunk] {
        queue.sync {
            let chunks = completedChunks
            completedChunks = []
            return chunks
        }
    }

    func stop() {
        queue.sync {
            isStopped = true
            currentFile = nil
            currentURL = nil
            completedChunks.removeAll()
        }

        try? FileManager.default.removeItem(at: directoryURL)
    }

    private func appendOnQueue(_ buffer: AVAudioPCMBuffer) {
        guard !isStopped else { return }

        do {
            if currentFile == nil {
                try startChunk(format: buffer.format)
            }

            try currentFile?.write(from: buffer)

            let duration = Double(buffer.frameLength) / buffer.format.sampleRate
            currentDurationSeconds += duration
            elapsedSeconds += duration

            if currentDurationSeconds >= chunkDurationSeconds {
                finishCurrentChunk()
            }
        } catch {
            Diagnostics.event("whisper.chunk.write.failed", "session=\(sessionID) \(Diagnostics.error(error))", throttleKey: "chunk.write")
            reportError("Я online: не удалось записать временный аудиофрагмент")
        }
    }

    private func startChunk(format: AVAudioFormat) throws {
        let url = directoryURL.appendingPathComponent("\(chunkIndex).caf")
        chunkIndex += 1

        currentFile = try AVAudioFile(forWriting: url, settings: format.settings)
        currentURL = url
        currentStartSeconds = elapsedSeconds
        currentDurationSeconds = 0
    }

    private func finishCurrentChunk() {
        guard let url = currentURL,
              currentDurationSeconds > 0 else {
            currentFile = nil
            currentURL = nil
            currentDurationSeconds = 0
            return
        }

        Diagnostics.event("whisper.chunk.ready", "session=\(sessionID) offset_s=\(currentStartSeconds) duration_s=\(currentDurationSeconds) pending=\(completedChunks.count + 1)")
        currentFile = nil
        currentURL = nil
        completedChunks.append(
            CompletedChunk(
                url: url,
                startSeconds: currentStartSeconds
            )
        )
        currentDurationSeconds = 0
    }
}

private extension AVAudioPCMBuffer {
    func copyForLiveWhisperChunk() -> AVAudioPCMBuffer? {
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
