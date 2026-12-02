import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var transcriber: SpeechTranscriber

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            AudioInputsBar()

            Divider()

            HStack(spacing: 0) {
                sessionsSidebar

                Divider()

                detailPane
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay {
            if transcriber.isListening {
                Rectangle()
                    .fill(Color.red.opacity(0.19))
                    .overlay { Rectangle().strokeBorder(.red.opacity(0.7), lineWidth: 2) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onAppear { transcriber.setPreviewVisible(true) }
        .onDisappear { transcriber.setPreviewVisible(false) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard (notification.object as? NSWindow)?.canBecomeMain == true else { return }
            transcriber.setPreviewVisible(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { notification in
            guard let window = notification.object as? NSWindow, window.isVisible, !window.isMiniaturized else { return }
            transcriber.setPreviewVisible(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in
            transcriber.setPreviewVisible(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in
            transcriber.setPreviewVisible(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            transcriber.setPreviewVisible(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            let hasVisibleWindow = NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }
            transcriber.setPreviewVisible(hasVisibleWindow)
        }
        .onChange(of: transcriber.selectedMicrophone) { _ in
            transcriber.refreshAudioPreview()
        }
        .onChange(of: transcriber.selectedAudioSource) { _ in
            transcriber.refreshPermissionStatus()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("СОЗВОН")
                    .font(.system(size: 22, weight: .semibold))
                    .fixedSize()
                Text(transcriber.statusText)
                    .font(.system(size: 13))
                    .foregroundStyle(transcriber.statusColor)
                    .lineLimit(1)
                    .help(transcriber.statusText)
            }

            Spacer()

            Picker("Источник", selection: $transcriber.selectedAudioSource) {
                ForEach(AudioSource.allCases) { source in
                    Text(source.title).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .disabled(transcriber.isActive)

            Picker("Язык", selection: $transcriber.selectedLanguage) {
                ForEach(SpeechLanguage.allCases) { language in
                    Text(language.title).tag(language)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 114)
            .disabled(transcriber.isActive)

            Button {
                transcriber.toggleListening()
            } label: {
                Label(
                    transcriber.isActive ? "Остановить" : "Слушать",
                    systemImage: transcriber.isActive ? "stop.fill" : "waveform"
                )
                .frame(minWidth: 112)
            }
            .keyboardShortcut(.space, modifiers: [.command])
            .buttonStyle(.borderedProminent)
            .tint(transcriber.isListening ? .red : .accentColor)
            .disabled(!transcriber.canStart && !transcriber.isActive)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
    }

    private var sessionsSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Сеансы")
                    .font(.system(size: 14, weight: .semibold))

                Spacer()

                Text("\(transcriber.sessions.count)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if transcriber.sessions.isEmpty {
                Spacer()

                Text("Нет сеансов")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                Spacer()
            } else {
                List(selection: $transcriber.selectedSessionID) {
                    ForEach(transcriber.sessions) { session in
                        SessionRow(
                            session: session,
                            isActive: session.id == transcriber.activeSessionID
                        )
                        .tag(session.id)
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .frame(width: 264)
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            selectedSessionHeader

            Divider()

            audioPlayerBar

            Divider()

            transcriptFileBar

            Divider()

            whisperBar

            Divider()

            transcriptArea

            Divider()

            footer
        }
    }

    private var selectedSessionHeader: some View {
        HStack(spacing: 12) {
            if let session = transcriber.selectedSession {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(
                        "Название",
                        text: Binding(
                            get: { transcriber.selectedSession?.title ?? "" },
                            set: { transcriber.renameSelectedSession(to: $0) }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 20, weight: .semibold))

                    HStack(spacing: 8) {
                        Text(session.source.title)
                        Text(session.language.title)
                        Text(Self.shortDateFormatter.string(from: session.createdAt))
                        Text(Self.durationText(for: session, isActive: session.id == transcriber.activeSessionID))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }

                Spacer()

                if session.id == transcriber.activeSessionID {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(.red)
                            .frame(width: 8, height: 8)
                        Text("Запись")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                }
            } else {
                Text("Нет выбранного сеанса")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer()
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
    }

    private var audioPlayerBar: some View {
        HStack(spacing: 12) {
            Button {
                transcriber.togglePlayback()
            } label: {
                Image(systemName: selectedSessionIsPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .help(selectedSessionIsPlaying ? "Пауза" : "Воспроизвести")
            .disabled(!transcriber.canPlaySelectedAudio)

            if transcriber.canSelectMixedPlaybackAudio {
                Picker("", selection: $transcriber.selectedPlaybackAudioMode) {
                    ForEach(PlaybackAudioMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 164)
                .help("Что воспроизводить: только собеседника или оба голоса")
            }

            Text(Self.durationText(for: transcriber.playbackCurrentTime))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { selectedSessionMatchesPlayback ? transcriber.playbackCurrentTime : 0 },
                    set: { transcriber.seekPlayback(to: $0) }
                ),
                in: 0...max(selectedSessionMatchesPlayback ? transcriber.playbackDuration : selectedSessionDuration, 0.1)
            )
            .disabled(!transcriber.canPlaySelectedAudio)

            Text(Self.durationText(for: selectedSessionMatchesPlayback ? transcriber.playbackDuration : selectedSessionDuration))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)

            Button {
                transcriber.openSelectedAudio()
            } label: {
                Image(systemName: "arrow.up.forward.app")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .help("Открыть файл")
            .disabled(transcriber.selectedSession == nil)

            Button {
                transcriber.revealSelectedAudioInFinder()
            } label: {
                Image(systemName: "folder")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .help("Показать в Finder")
            .disabled(transcriber.selectedSession == nil)

            Button {
                transcriber.copySelectedAudioPath()
            } label: {
                Image(systemName: "link")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .help("Скопировать путь")
            .disabled(transcriber.selectedSession == nil)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var transcriptFileBar: some View {
        HStack(spacing: 10) {
            Label("TXT сеанса", systemImage: "doc.text")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            Text(transcriber.selectedTranscriptPath.isEmpty ? "Нет выбранного сеанса" : transcriber.selectedTranscriptPath)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(transcriber.selectedTranscriptPath.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                }

            Button {
                transcriber.copySelectedTranscriptPath()
            } label: {
                Image(systemName: "doc.on.doc")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .help("Скопировать путь к txt")
            .disabled(transcriber.selectedTranscriptPath.isEmpty)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var whisperBar: some View {
        HStack(spacing: 10) {
            Label("Словарь", systemImage: "text.book.closed")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(
                "Имена, термины, названия проектов через запятую",
                text: $transcriber.vocabulary
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .frame(minWidth: 100)
            .help("Подсказки распознавалке: имена коллег, жаргон, названия. Применяются к новым сеансам и к Whisper.")

            Divider()
                .frame(height: 20)

            if transcriber.selectedSession?.hasWhisperTranscript == true {
                Picker("", selection: Binding(
                    get: { transcriber.selectedTranscriptKind },
                    set: { _ in transcriber.toggleTranscriptKind() }
                )) {
                    Text("Live").tag(TranscriptKind.live)
                    Text("Whisper").tag(TranscriptKind.whisper)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 148)
            }

            Button {
                transcriber.runWhisperOnSelectedSession()
            } label: {
                Label(
                    transcriber.isWhisperRunning ? "Считаю…" : "Уточнить Whisper",
                    systemImage: "wand.and.stars"
                )
            }
            .disabled(!transcriber.canRunWhisper)
            .help(
                transcriber.isWhisperConfigured
                    ? "Перераспознать запись локально через whisper.cpp"
                    : "Whisper не настроен — запустите Scripts/setup_whisper.sh"
            )

            if !transcriber.whisperStatus.isEmpty {
                Text(transcriber.whisperStatus)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var transcriptArea: some View {
        ZStack(alignment: .topLeading) {
            if transcriber.showsSplitTranscript {
                splitTranscriptArea
            } else {
                combinedTranscriptArea
            }

            if transcriber.isActive && transcriber.selectedSessionID == transcriber.activeSessionID {
                HStack(spacing: 6) {
                    Circle()
                        .fill(.red)
                        .frame(width: 8, height: 8)
                    Text("Live")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .topTrailing)
            }
        }
    }

    private var combinedTranscriptArea: some View {
        ScrollView {
            Text(transcriber.transcript.isEmpty ? "Текст появится здесь" : transcriber.transcript)
                .font(.system(size: 17, design: .rounded))
                .foregroundStyle(transcriber.transcript.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(24)
        }
    }

    private var splitTranscriptArea: some View {
        GeometryReader { geometry in
            // Keep both speakers visible even when the transcript area is short.
            let ownPaneHeight = min(190, max(0, geometry.size.height - 1) * 0.4)

            VStack(spacing: 0) {
                transcriptPane(
                    title: "Собеседник",
                    systemImage: "speaker.wave.2",
                    text: transcriber.counterpartTranscript,
                    emptyText: "Текст собеседника появится здесь"
                )
                .frame(maxHeight: .infinity)

                Divider()

                transcriptPane(
                    title: "Мои фразы",
                    systemImage: "mic",
                    text: transcriber.ownTranscript,
                    emptyText: "Мои фразы появятся здесь"
                )
                .frame(height: ownPaneHeight)
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    private func transcriptPane(
        title: String,
        systemImage: String,
        text: String,
        emptyText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(title, systemImage: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.top, 14)
            .padding(.bottom, 8)

            ScrollView {
                Text(text.isEmpty ? emptyText : text)
                    .font(.system(size: 16, design: .rounded))
                    .foregroundStyle(text.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 18)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                transcriber.clearTranscript()
            } label: {
                Label("Очистить", systemImage: "trash")
            }
            .disabled(transcriber.transcript.isEmpty)

            Spacer()

            Text(transcriber.wordCountText)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            Button {
                transcriber.copyTranscript()
            } label: {
                Label(transcriber.copyButtonTitle, systemImage: "doc.on.doc")
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(transcriber.transcript.isEmpty)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private var selectedSessionIsPlaying: Bool {
        selectedSessionMatchesPlayback && transcriber.isPlaying
    }

    private var selectedSessionMatchesPlayback: Bool {
        transcriber.playbackMatchesSelectedAudio
    }

    private var selectedSessionDuration: TimeInterval {
        transcriber.selectedPlaybackDurationEstimate
    }

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        return formatter
    }()

    private static func durationText(for session: RecordingSession, isActive: Bool) -> String {
        if isActive {
            return "идет запись"
        }

        return durationText(for: session.durationSeconds)
    }

    private static func durationText(for seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds.rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return "\(minutes):\(String(format: "%02d", seconds))"
    }
}

private struct SessionRow: View {
    let session: RecordingSession
    let isActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(session.title.isEmpty ? "Без названия" : session.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                Spacer()

                if isActive {
                    Circle()
                        .fill(.red)
                        .frame(width: 7, height: 7)
                }
            }

            Text("\(Self.rowDateFormatter.string(from: session.createdAt)) · \(session.source.title) · \(durationText)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Text(session.transcript.isEmpty ? "Пока нет текста" : session.transcript)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 5)
    }

    private var durationText: String {
        if isActive {
            return "запись"
        }

        let totalSeconds = max(0, Int(session.durationSeconds.rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return "\(minutes):\(String(format: "%02d", seconds))"
    }

    private static let rowDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM HH:mm"
        return formatter
    }()
}
