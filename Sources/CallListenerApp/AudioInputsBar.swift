import SwiftUI

struct AudioInputsBar: View {
    @EnvironmentObject private var transcriber: SpeechTranscriber

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Label("Микрофон", systemImage: "mic")
                        .fixedSize()
                    microphonePicker
                }
                .frame(height: 24)
                meter(for: .me, title: "Микрофон")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .frame(height: 38)

            VStack(alignment: .leading, spacing: 6) {
                Label("Звонок", systemImage: "speaker.wave.2")
                    .frame(height: 24)
                    .help("Системный звук Mac")
                meter(for: .them, title: "Звонок")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 22)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var microphonePicker: some View {
        let defaultName = transcriber.selectedMicrophoneID == nil
            ? (transcriber.activeMicrophone ?? transcriber.defaultMicrophone)?.name
            : transcriber.defaultMicrophone?.name

        return Picker("Устройство микрофона", selection: $transcriber.selectedMicrophoneID) {
            Text(defaultName.map { "По умолчанию · \($0)" } ?? "По умолчанию").tag(nil as String?)
            ForEach(transcriber.microphones) { device in
                Text(device.name).tag(Optional(device.id))
            }
            if let selectedID = transcriber.selectedMicrophoneID, transcriber.selectedMicrophone == nil {
                Text(transcriber.activeMicrophone?.name ?? "Устройство недоступно").tag(Optional(selectedID))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .lineLimit(1)
        .frame(maxWidth: .infinity)
        .disabled(transcriber.isActive)
        .help("Вход для следующего сеанса в режиме «Микрофон» или «Оба»")
    }

    @ViewBuilder
    private func meter(for speaker: TranscriptSpeaker, title: String) -> some View {
        if transcriber.isActive || transcriber.isPreviewVisible {
            TimelineView(.periodic(from: .now, by: 0.05)) { _ in
                AudioLevelMeter(title: title, level: transcriber.inputLevel(for: speaker))
            }
        } else {
            AudioLevelMeter(title: title, level: transcriber.inputLevel(for: speaker))
        }
    }
}

private struct AudioLevelMeter: View {
    let title: String
    let level: AudioInputLevel

    private var status: String {
        switch level {
        case .off: return "Выкл."
        case .connecting: return "Подключаю…"
        case .noData: return "Нет данных"
        case .silence: return "Тишина"
        case .unknown: return "Уровень неизвестен"
        case .unavailable: return "Нет устройства"
        case .permissionRequired: return "Нужен доступ"
        case .captureUnavailable: return "Вход недоступен"
        case .signal: return "Есть сигнал"
        }
    }

    private let segmentCount = 16

    private func color(for segment: Int) -> Color {
        guard case let .signal(fraction) = level, Double(segment) < fraction * Double(segmentCount) else {
            return .secondary.opacity(0.18)
        }
        switch segment {
        case 15: return .red
        case 12...14: return .orange
        default: return .green
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(0..<segmentCount, id: \.self) { segment in
                    Capsule().fill(color(for: segment))
                }
            }
            .frame(height: 8)
            .accessibilityHidden(true)

            Text(status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .trailing)
                .accessibilityLabel(Text("\(title) · \(status)"))
        }
    }
}
