import AVFoundation
import CoreAudio
import Foundation
import OSLog

/// Metadata only. Never pass transcript text, vocabulary, raw stderr or audio here.
enum Diagnostics {
    private static let queue = DispatchQueue(label: "local.call-listener.diagnostics", qos: .utility)
    private static let systemLog = Logger(subsystem: "local.call-listener", category: "diagnostics")
    static let directory: URL = {
        if let path = ProcessInfo.processInfo.environment["SOZVON_DIAGNOSTICS_DIR"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SOZVON/Logs", isDirectory: true)
    }()
    private static let runID = UUID().uuidString
    private static var lastEvents: [String: TimeInterval] = [:]

    static func error(_ error: Error) -> String {
        let error = error as NSError
        return "domain=\(error.domain) code=\(error.code)"
    }

    static func event(_ name: String, _ fields: String = "", throttleKey: String? = nil) {
        queue.async {
            let now = ProcessInfo.processInfo.systemUptime
            if let key = throttleKey {
                if now - (lastEvents[key] ?? -.infinity) < 30 { return }
                lastEvents[key] = now
                if lastEvents.count > 512 { lastEvents = lastEvents.filter { now - $0.value < 60 } }
            }
            let timestamp = ISO8601DateFormatter().string(from: Date())
            let line = "\(timestamp) run=\(runID) event=\(name) \(fields.replacingOccurrences(of: "\n", with: " "))\n"
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                let url = directory.appendingPathComponent("diagnostics.log")
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
                // Current file plus three archives: at most approximately 8 MB.
                if size >= 2_000_000 {
                    for index in stride(from: 3, through: 1, by: -1) {
                        let destination = directory.appendingPathComponent("diagnostics.\(index).log")
                        let source = index == 1 ? url : directory.appendingPathComponent("diagnostics.\(index - 1).log")
                        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                        if fm.fileExists(atPath: source.path) { try fm.moveItem(at: source, to: destination) }
                    }
                }
                if !fm.fileExists(atPath: url.path) {
                    guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
            } catch {
                systemLog.error("Diagnostic file write failed: \(self.error(error), privacy: .public)")
            }
        }
    }

    static func flush() { queue.sync {} }

    /// Numeric device IDs and transport codes, never Bluetooth addresses or device UIDs.
    static func audioRoute() -> String {
        func device(_ selector: AudioObjectPropertySelector) -> String {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                    mElement: kAudioObjectPropertyElementMain)
            var id = AudioDeviceID(0)
            var size = UInt32(MemoryLayout.size(ofValue: id))
            let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
            guard status == noErr else { return "unavailable(\(status))" }
            address.mSelector = kAudioDevicePropertyTransportType
            var transport: UInt32 = 0
            size = UInt32(MemoryLayout.size(ofValue: transport))
            let transportStatus = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)
            return "\(id):transport=\(transport):status=\(transportStatus)"
        }
        return "input=\(device(kAudioHardwarePropertyDefaultInputDevice)) output=\(device(kAudioHardwarePropertyDefaultOutputDevice))"
    }
}

enum AudioInputLevel: Equatable {
    case off, connecting, noData, silence, unknown, unavailable, permissionRequired, captureUnavailable
    case signal(Double)
}

/// One monitor per captured channel. Its timer also reports when callbacks stop entirely.
/// Only counters/levels cross the callback boundary; audio buffers are never retained.
final class AudioHealthMonitor {
    private let lock = NSLock()
    private let context: String?
    private var timer: DispatchSourceTimer?
    private let started = ProcessInfo.processInfo.systemUptime
    private var lastBuffer: TimeInterval?
    private var lastSignal: TimeInterval?
    private var lastNonzero: TimeInterval?
    private var meterPeak: Float = 0
    private var meterSupported = true
    private var buffers = 0
    private var seconds: Double = 0
    private var peak: Float = 0
    private var nonzero = false
    private var levelSupported = true
    private var format = "unknown"
    private var writtenSeconds: Double = 0
    private var lastWrite: TimeInterval?
    private var stopped = false

    init(context: String? = nil, interval: TimeInterval = 10) {
        self.context = context
        guard let context else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.report() }
        self.timer = timer
        timer.resume()
        Diagnostics.event("audio.monitor.start", context)
    }

    deinit { timer?.cancel() }

    func observe(_ buffer: AVAudioPCMBuffer) {
        var maximum: Float = 0
        var hasNonzero = false
        // Scan Float32 samples (the capture formats), including interleaved channels.
        // No allocation or file I/O on the audio callback.
        let supported = buffer.format.commonFormat == .pcmFormatFloat32
        if supported {
            for audio in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList)) {
                guard let data = audio.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                for index in 0..<(Int(audio.mDataByteSize) / MemoryLayout<Float>.size) {
                    let value = abs(samples[index])
                    if value > 0 { hasNonzero = true }
                    if value.isFinite { maximum = max(maximum, value) }
                }
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        let elapsed = now - (lastBuffer ?? now)
        meterPeak = max(maximum, meterPeak * Float(exp(-8 * elapsed)))
        meterSupported = supported
        lastBuffer = now
        if hasNonzero { lastNonzero = now }
        guard context != nil else { return }
        buffers += 1
        if buffer.format.sampleRate > 0 { seconds += Double(buffer.frameLength) / buffer.format.sampleRate }
        peak = max(peak, maximum)
        nonzero = nonzero || hasNonzero
        levelSupported = levelSupported && supported
        if maximum > 0.00005 { lastSignal = now }
        format = "\(Int(buffer.format.sampleRate))Hz/\(buffer.format.channelCount)ch/\(buffer.format.commonFormat.rawValue)"
    }

    var captureHealth: AudioCaptureHealth {
        lock.lock()
        defer { lock.unlock() }
        return AudioCaptureHealth(lastBuffer: lastBuffer, lastNonzero: lastNonzero, measuresSilence: meterSupported)
    }

    func inputLevel(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> AudioInputLevel {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, let lastBuffer, now - lastBuffer < 1 else { return .noData }
        guard meterSupported else { return .unknown }

        let amplitude = Double(meterPeak) * exp(-8 * max(0, now - lastBuffer))
        guard amplitude > 0.001 else { return .silence }
        return .signal(min(1, (20 * log10(amplitude) + 60) / 60))
    }

    func wrote(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        if buffer.format.sampleRate > 0 { writtenSeconds += Double(buffer.frameLength) / buffer.format.sampleRate }
        lastWrite = ProcessInfo.processInfo.systemUptime
    }

    func report() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, let context else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let state = buffers == 0 ? "no_buffers" : (!levelSupported ? "level_unknown" : (nonzero ? (peak > 0.00005 ? "signal" : "quiet") : "digital_silence"))
        let peakDB = peak > 0 ? String(format: "%.1f", 20 * log10(peak)) : "-inf"
        Diagnostics.event("audio.health", "\(context) state=\(state) buffers=\(buffers) audio_s=\(String(format: "%.2f", seconds)) written_s=\(String(format: "%.2f", writtenSeconds)) peak_dbfs=\(peakDB) buffer_age_s=\(Int(now - (lastBuffer ?? started))) signal_age_s=\(Int(now - (lastSignal ?? started))) write_age_s=\(Int(now - (lastWrite ?? started))) format=\(format)")
        buffers = 0; seconds = 0; writtenSeconds = 0; peak = 0; nonzero = false; levelSupported = true
    }

    func stop() {
        report()
        lock.lock()
        stopped = true
        lock.unlock()
        timer?.cancel()
        if let context { Diagnostics.event("audio.monitor.stop", context) }
    }
}
