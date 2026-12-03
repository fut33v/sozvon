import SwiftUI

struct AudioInputsBar: View {
    @EnvironmentObject private var transcriber: SpeechTranscriber

    var body: some View {
        HStack(spacing: 16) {
            channel(title: "Микрофон", icon: "mic", speaker: .me) {
                microphonePicker
            }

            Rectangle()
                .fill(Studio.line)
                .frame(width: 1, height: 34)
                .accessibilityHidden(true)

            channel(title: "Звук звонка", icon: "speaker.wave.2", speaker: .them) {
                EmptyView()
            }
            .help("Системный звук Mac")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 11)
        .background(transcriber.isListening ? Studio.accentWash : Studio.well)
    }

    private func channel<Accessory: View>(
        title: String,
        icon: String,
        speaker: TranscriptSpeaker,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Label(title, systemImage: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize()
                Spacer(minLength: 0)
                accessory()
            }
            .frame(height: 22)

            meter(for: speaker, title: title)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var microphonePicker: some View {
        let defaultName = transcriber.selectedMicrophoneID == nil
            ? (transcriber.activeMicrophone ?? transcriber.defaultMicrophone)?.name
            : transcriber.defaultMicrophone?.name
        let displayedName = transcriber.activeMicrophone?.name ?? transcriber.selectedMicrophone?.name
            ?? (transcriber.selectedMicrophoneID == nil ? "По умолчанию" : "Устройство недоступно")

        return Menu {
            Picker("Устройство микрофона", selection: $transcriber.selectedMicrophoneID) {
                Text(defaultName.map { "По умолчанию · \($0)" } ?? "По умолчанию").tag(nil as String?)
                ForEach(transcriber.microphones) { device in
                    Text(device.name).tag(Optional(device.id))
                }
                if let selectedID = transcriber.selectedMicrophoneID, transcriber.selectedMicrophone == nil {
                    Text(transcriber.activeMicrophone?.name ?? "Устройство недоступно").tag(Optional(selectedID))
                }
            }
        } label: {
            Text(displayedName)
                .font(.system(size: 11))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .tint(Studio.muted)
        .frame(maxWidth: 168, alignment: .trailing)
        .accessibilityLabel("Устройство микрофона")
        .accessibilityValue(displayedName)
        .disabled(transcriber.isActive)
        .help("Микрофон для следующей записи: \(displayedName)")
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

    private let segmentCount = 18

    private var status: String {
        switch level {
        case .off: return "Выкл."
        case .connecting: return "Подключение"
        case .noData: return "Нет данных"
        case .silence: return "Тишина"
        case .unknown: return "Уровень неизвестен"
        case .unavailable: return "Нет устройства"
        case .permissionRequired: return "Нужен доступ"
        case .captureUnavailable: return "Вход недоступен"
        case .signal: return "Есть сигнал"
        }
    }

    private var statusColor: Color {
        switch level {
        case .signal: return Studio.signal
        case .permissionRequired, .unavailable, .captureUnavailable, .noData: return Studio.warning
        default: return Studio.muted
        }
    }

    private func color(for segment: Int) -> Color {
        guard case let .signal(fraction) = level, Double(segment) < fraction * Double(segmentCount) else {
            return Studio.muted.opacity(0.20)
        }
        switch segment {
        case 17: return Studio.accent
        case 14...16: return Studio.warning
        default: return Studio.signal
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(0..<segmentCount, id: \.self) { segment in
                    RoundedRectangle(cornerRadius: 1.5).fill(color(for: segment))
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)

            Text(status)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(statusColor)
                .lineLimit(1)
                .frame(width: 100, alignment: .trailing)
                .accessibilityLabel("\(title) · \(status)")
        }
        .frame(height: 15)
    }
}
