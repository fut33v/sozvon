import AVFoundation
import Foundation

@main
struct DiagnosticsSmoke {
    static func main() throws {
        // This harness must run against its own temporary log directory.
        precondition(ProcessInfo.processInfo.environment["SOZVON_DIAGNOSTICS_DIR"] != nil)
        checkSystemAudioRecovery()
        let log = Diagnostics.directory.appendingPathComponent("diagnostics.log")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 2, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = 1600
        let samples = buffer.floatChannelData![0]
        for index in 0..<3200 { samples[index] = 0 }
        let monitor = AudioHealthMonitor(context: "test=states", interval: 0.05)
        precondition(monitor.inputLevel() == .noData)
        let previewMeter = AudioHealthMonitor()
        // Prove the watchdog runs without audio callbacks.
        Thread.sleep(forTimeInterval: 0.12)
        monitor.observe(buffer)
        precondition(monitor.inputLevel() == .silence)
        monitor.report()
        // Sound only in the second interleaved channel must still be detected.
        samples[1] = 0.5
        monitor.observe(buffer)
        guard case .signal(let level) = monitor.inputLevel(), level > 0.8, level <= 1 else {
            preconditionFailure("meter must detect a signal in the second channel")
        }
        previewMeter.observe(buffer)
        guard case .signal = previewMeter.inputLevel() else { preconditionFailure("preview must work without diagnostics") }
        previewMeter.stop()
        precondition(previewMeter.inputLevel() == .noData)
        monitor.wrote(buffer)
        monitor.report()
        precondition(monitor.inputLevel(now: ProcessInfo.processInfo.systemUptime + 1) == .noData)
        samples[1] = 0.000001
        monitor.observe(buffer)
        monitor.report()
        monitor.stop()
        precondition(monitor.inputLevel() == .noData)
        let unsupportedFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
        let unsupported = AVAudioPCMBuffer(pcmFormat: unsupportedFormat, frameCapacity: 16)!
        unsupported.frameLength = 16
        let unknownMonitor = AudioHealthMonitor(context: "test=unsupported", interval: 100)
        unknownMonitor.observe(unsupported)
        precondition(unknownMonitor.inputLevel() == .unknown)
        unknownMonitor.stop()
        Diagnostics.flush()

        let recordingURL = Diagnostics.directory.appendingPathComponent("test-recording.caf")
        let recordingFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 2, interleaved: false)!
        let recordingBuffer = AVAudioPCMBuffer(pcmFormat: recordingFormat, frameCapacity: 1600)!
        recordingBuffer.frameLength = 1600
        for channel in 0..<2 {
            for index in 0..<1600 { recordingBuffer.floatChannelData![channel][index] = 0 }
        }
        recordingBuffer.floatChannelData![1][0] = 0.5
        let recorder = try AudioSessionRecorder(url: recordingURL, format: recordingFormat) { _ in preconditionFailure("write failed") }
        let otherChannelURL = Diagnostics.directory.appendingPathComponent("other-channel.caf")
        let otherChannel = try AudioSessionRecorder(url: otherChannelURL) { _ in preconditionFailure("write failed") }
        recorder.append(recordingBuffer)
        guard case .signal = recorder.inputLevel else { preconditionFailure("recorded signal must reach the meter") }
        let lastInput = recorder.captureHealth.lastBuffer
        recorder.appendGap(frames: 32, format: recordingFormat)
        precondition(recorder.captureHealth.lastBuffer == lastInput)
        recordingBuffer.floatChannelData![1][0] = -0.25
        recorder.append(recordingBuffer)
        precondition(otherChannel.inputLevel == .noData, "a signal must affect only its own channel")
        otherChannel.stop()
        recorder.stop()
        let recorded = try AVAudioFile(forReading: recordingURL)
        precondition(recorded.length == 3232, "both sides of a handoff must remain in the same file")
        let read = AVAudioPCMBuffer(pcmFormat: recorded.processingFormat, frameCapacity: 3232)!
        try recorded.read(into: read)
        precondition(abs(read.floatChannelData![1][0] - 0.5) < 0.00001, "instrumentation must preserve samples")
        precondition((1600..<1632).allSatisfy { read.floatChannelData![1][$0] == 0 })
        precondition(abs(read.floatChannelData![1][1632] + 0.25) < 0.00001)
        Diagnostics.event("test.error", Diagnostics.error(NSError(domain: "test", code: 12, userInfo: [NSLocalizedDescriptionKey: "SECRET_TRANSCRIPT"])))
        Diagnostics.event("test.throttled", throttleKey: "test")
        Diagnostics.event("test.throttled", throttleKey: "test")
        Diagnostics.flush()
        let content = try String(contentsOf: log, encoding: .utf8)
        for state in ["no_buffers", "digital_silence", "signal", "quiet", "level_unknown"] {
            precondition(content.contains("state=\(state)"), "missing state: \(state)")
        }
        precondition(content.contains("written_s=0.10"))
        precondition(content.contains("peak_dbfs=-6.0"))
        precondition(!content.contains("SECRET_TRANSCRIPT"))
        precondition(content.components(separatedBy: "event=test.throttled").count == 2)
        let permissions = try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as! NSNumber
        precondition(permissions.intValue == 0o600)
        // Force rotations without filling the user's real logs.
        for index in 0..<5 {
            try Data(repeating: 32, count: 2_000_000).write(to: log)
            Diagnostics.event("test.rotation", "index=\(index)")
            Diagnostics.flush()
        }
        let archives = try FileManager.default.contentsOfDirectory(atPath: Diagnostics.directory.path).filter { $0.hasPrefix("diagnostics.") }
        precondition(archives.count == 4, "retention must stay bounded")
        print("PASS: silence / callback stall / signal / quiet / unsupported PCM; recorded samples; error privacy; throttling; permissions; rotation")
    }

    private static func checkSystemAudioRecovery() {
        var recovery = SystemAudioRecovery(startedAt: 0)
        // Incident: ScreenCaptureKit kept delivering PCM, but the samples went to
        // zero. No stream error or change of the default output was reported.
        let beforeDrop = AudioCaptureHealth(lastBuffer: 10, lastNonzero: 10, measuresSilence: true)
        precondition(recovery.pendingReason(at: 10, health: beforeDrop) == nil)
        let zeroPCM = AudioCaptureHealth(lastBuffer: 26, lastNonzero: 10, measuresSilence: true)
        precondition(recovery.pendingReason(at: 26, health: zeroPCM) == .digitalSilence)
        recovery.didAttempt(.digitalSilence, at: 26)
        let stillQuiet = AudioCaptureHealth(lastBuffer: 90, lastNonzero: 10, measuresSilence: true)
        precondition(recovery.pendingReason(at: 90, health: stillQuiet) == nil,
                     "a genuine pause or failed probe must not cause a restart loop")

        recovery.noteRouteChange(at: 91)
        recovery.noteRouteChange(at: 91.2)
        precondition(recovery.pendingReason(at: 91.3, health: stillQuiet) == nil)
        let signal = AudioCaptureHealth(lastBuffer: 92, lastNonzero: 92, measuresSilence: true)
        precondition(recovery.pendingReason(at: 92, health: signal) == .routeChanged)
        recovery.didAttempt(.routeChanged, at: 92)
        precondition(recovery.pendingReason(at: 92, health: signal) == nil)

        precondition(recovery.pendingReason(at: 96, health: signal) == .noBuffers)
        recovery.didAttempt(.noBuffers, at: 96)
        precondition(recovery.pendingReason(at: 97, health: signal) == nil, "stalled streams need backoff")
        precondition(recovery.pendingReason(at: 100, health: signal) == .noBuffers)

        let unknownFormat = AudioCaptureHealth(lastBuffer: 40, lastNonzero: nil, measuresSilence: false)
        var newStream = SystemAudioRecovery(startedAt: 0)
        precondition(newStream.pendingReason(at: 40, health: unknownFormat) == nil)
        newStream.noteStreamFailure()
        precondition(newStream.pendingReason(at: 40, health: unknownFormat) == .streamStopped)
        print("PASS: live callbacks with digital silence, debounced route changes, stalled callbacks and stream errors")
    }
}
