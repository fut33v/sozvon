import Foundation

struct AudioCaptureHealth {
    let lastBuffer: TimeInterval?
    let lastNonzero: TimeInterval?
    let measuresSilence: Bool
}

struct SystemAudioRecovery {
    enum Reason: String {
        case routeChanged = "route_changed"
        case noBuffers = "no_buffers"
        case digitalSilence = "digital_silence"
        case streamStopped = "stream_stopped"
    }

    let startedAt: TimeInterval
    private var routeChangedAt: TimeInterval?
    private var streamFailed = false
    private var lastAttempt = -TimeInterval.infinity
    private var lastSilenceProbe = -TimeInterval.infinity
    private var transportAttempts = 0

    mutating func noteRouteChange(at now: TimeInterval) {
        routeChangedAt = now
    }

    mutating func noteStreamFailure() {
        streamFailed = true
    }

    mutating func pendingReason(at now: TimeInterval, health: AudioCaptureHealth) -> Reason? {
        let lastBuffer = health.lastBuffer ?? startedAt
        if health.lastBuffer != nil, lastBuffer >= lastAttempt { transportAttempts = 0 }
        let retryDelay = min(30, pow(2, Double(transportAttempts + 1)))
        guard now - lastAttempt >= retryDelay else { return nil }

        if streamFailed { return .streamStopped }
        if now - lastBuffer >= 4 { return .noBuffers }
        if let routeChangedAt {
            return now - routeChangedAt >= 0.5 ? .routeChanged : nil
        }
        let lastSound = health.lastNonzero ?? startedAt
        if health.measuresSilence, now - lastSound >= 15, lastSound > lastSilenceProbe {
            return .digitalSilence
        }
        return nil
    }

    mutating func didAttempt(_ reason: Reason, at now: TimeInterval) {
        lastAttempt = now
        routeChangedAt = nil
        streamFailed = false
        switch reason {
        case .noBuffers, .streamStopped:
            transportAttempts = min(transportAttempts + 1, 4)
        case .digitalSilence:
            lastSilenceProbe = now
        case .routeChanged:
            break
        }
    }
}
