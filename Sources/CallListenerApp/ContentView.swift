import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var transcriber: SpeechTranscriber
    @State private var showsVocabulary = false
    @State private var showsTranscriptPath = false
    @FocusState private var focusedSessionID: RecordingSession.ID?

    private let sidebarWidth: CGFloat = 236

    var body: some View {
        VStack(spacing: 0) {
            header
            StudioRule()

            HStack(spacing: 0) {
                sessionsSidebar

                Rectangle()
                    .fill(Studio.line)
                    .frame(width: 1)
                    .accessibilityHidden(true)

                VStack(spacing: 0) {
                    AudioInputsBar()
                    StudioRule()

                    if let session = transcriber.selectedSession {
                        detail(for: session)
                    } else {
                        emptyLibrary
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(Studio.ink)
        .background(Studio.canvas.ignoresSafeArea())
        .tint(Studio.accent)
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
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                StudioMark()

                VStack(alignment: .leading, spacing: 4) {
                    Text("Созвон")
                        .font(.system(size: 19, weight: .semibold))
                        .tracking(-0.5)
                    status
                }
            }
            .padding(.leading, 20)
            .padding(.trailing, 10)
            .frame(width: sidebarWidth, alignment: .leading)

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Picker("Источник записи", selection: $transcriber.selectedAudioSource) {
                    ForEach(AudioSource.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 184)
                .disabled(transcriber.isActive)
                .help("Источник записи")

                Picker("Язык распознавания", selection: $transcriber.selectedLanguage) {
                    ForEach(SpeechLanguage.allCases) { language in
                        Text(language.title).tag(language)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 98)
                .disabled(transcriber.isActive)
                .help("Язык распознавания")

                recordButton
            }
            .padding(.horizontal, 18)
        }
        .frame(height: 62)
    }

    private var status: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(transcriber.isActive ? Studio.accent : transcriber.canStart ? Studio.signal : Studio.warning)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(transcriber.statusText)
                .font(.system(size: 11))
                .foregroundStyle(transcriber.isActive ? Studio.accent : Studio.muted)
                .lineLimit(2)
                .help(transcriber.statusText)
        }
    }

    private var recordButton: some View {
        Button {
            showsVocabulary = false
            showsTranscriptPath = false
            transcriber.toggleListening()
        } label: {
            Label(
                transcriber.isActive ? "Остановить" : "Начать запись",
                systemImage: transcriber.isActive ? "stop.fill" : "record.circle"
            )
            .font(.system(size: 13, weight: .semibold))
            .fixedSize()
            .frame(minWidth: 119)
        }
        .buttonStyle(StudioRecordButtonStyle())
        .keyboardShortcut(.space, modifiers: [.command])
        .disabled(!transcriber.canStart && !transcriber.isActive)
    }

    private var sessionsSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Записи")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(transcriber.sessions.count, format: .number)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Studio.muted)
            }
            .padding(.horizontal, 20)
            .padding(.top, 21)
            .padding(.bottom, 12)

            if transcriber.sessions.isEmpty {
                Text("Пока нет записей")
                    .font(.system(size: 12))
                    .foregroundStyle(Studio.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                Spacer()
            } else {
                sessionList
            }

            StudioRule()
                .padding(.horizontal, 16)

            Button {
                showsVocabulary.toggle()
            } label: {
                HStack {
                    Label("Словарь", systemImage: "text.book.closed")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 4)
                .frame(height: 28)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Studio.muted)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .popover(isPresented: $showsVocabulary, arrowEdge: .trailing) {
                vocabularyEditor
            }
        }
        .frame(width: sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Studio.rail)
    }

    private var sessionList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(transcriber.sessions) { session in
                        let isSelected = session.id == transcriber.selectedSessionID

                        Button {
                            focusedSessionID = session.id
                            transcriber.selectedSessionID = session.id
                        } label: {
                            SessionRow(session: session, isActive: session.id == transcriber.activeSessionID)
                        }
                        .buttonStyle(StudioSessionButtonStyle(isSelected: isSelected))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .sessionKeyboardFocus()
                        .focused($focusedSessionID, equals: session.id)
                        .help(session.displayTranscript.isEmpty ? "Пока нет текста" : String(session.displayTranscript.prefix(160)))
                        .id(session.id)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
            }
            .accessibilityLabel("Записи")
            .onChange(of: transcriber.selectedSessionID) { id in
                if let id { proxy.scrollTo(id) }
            }
            .onMoveCommand { direction in
                guard direction == .up || direction == .down,
                      let index = transcriber.sessions.firstIndex(where: { $0.id == focusedSessionID }) else { return }
                let nextIndex = index + (direction == .up ? -1 : 1)
                guard transcriber.sessions.indices.contains(nextIndex) else { return }
                let nextID = transcriber.sessions[nextIndex].id
                proxy.scrollTo(nextID)
                focusedSessionID = nextID
                transcriber.selectedSessionID = nextID
            }
        }
    }

    private var vocabularyEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Словарь распознавания")
                .font(.headline)
            TextField("Имена и термины через запятую", text: $transcriber.vocabulary)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Имена и термины для распознавания")
                .onSubmit { showsVocabulary = false }
            Text("Подсказки применяются к новым записям и при уточнении через Whisper.")
                .font(.callout)
                .foregroundStyle(Studio.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(width: 320)
    }

    private var emptyLibrary: some View {
        VStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(Array([8.0, 14, 11, 23, 36, 27, 44, 58, 33, 18, 29, 42, 24, 13, 19, 10, 6].enumerated()), id: \.offset) { index, height in
                    Capsule()
                        .fill((5...11).contains(index) ? Studio.accent : Studio.line)
                        .frame(width: 3, height: height)
                }
            }
            .frame(height: 64)
            .accessibilityHidden(true)

            Text("Первая запись")
                .font(.system(size: 28, weight: .semibold))
                .tracking(-0.8)
                .accessibilityAddTraits(.isHeader)
            Text("Выберите источник звука и нажмите «Начать запись».")
                .font(.system(size: 13))
                .foregroundStyle(Studio.muted)
                .multilineTextAlignment(.center)
        }
        .padding(26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func detail(for session: RecordingSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sessionHeader(session)
                .padding(.bottom, 15)

            if session.id != transcriber.activeSessionID {
                audioPlayerBar
                    .padding(.bottom, 17)
            }

            transcriptToolbar
                .padding(.bottom, 8)

            StudioRule()
            transcriptArea
                .id(session.id)
            StudioRule()
            footer
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
    }

    private func sessionHeader(_ session: RecordingSession) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(Self.detailDateFormatter.string(from: session.createdAt))
                Text("· \(session.source.detailTitle) · \(session.language.title)")
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(Studio.muted)
            .lineLimit(1)

            HStack(spacing: 10) {
                TextField("Без названия", text: Binding(
                    get: { transcriber.selectedSession?.title ?? "" },
                    set: { transcriber.renameSelectedSession(to: $0) }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 30, weight: .semibold))
                .tracking(-0.9)
                .accessibilityLabel("Название записи")
                .help("Изменить название записи")

                if session.id == transcriber.activeSessionID {
                    TimelineView(.periodic(from: session.createdAt, by: 1)) { context in
                        Label(durationText(context.date.timeIntervalSince(session.createdAt)), systemImage: "record.circle.fill")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Studio.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(Studio.accentWash, in: Capsule())
                            .accessibilityLabel("Идёт запись")
                            .accessibilityValue(durationText(context.date.timeIntervalSince(session.createdAt)))
                    }
                    .fixedSize()
                }

                sessionActions
            }
        }
    }

    private var sessionActions: some View {
        Menu {
            Button("Открыть аудиофайл", systemImage: "arrow.up.forward.app") {
                transcriber.openSelectedAudio()
            }
            Button("Показать аудио в Finder", systemImage: "folder") {
                transcriber.revealSelectedAudioInFinder()
            }
            Button("Скопировать путь к аудио", systemImage: "link") {
                transcriber.copySelectedAudioPath()
            }

            Divider()

            Button("Путь к TXT…", systemImage: "doc.text") {
                showsTranscriptPath = true
            }
            .disabled(transcriber.selectedTranscriptPath.isEmpty)

            Button("Скопировать путь к TXT", systemImage: "doc.on.doc") {
                transcriber.copySelectedTranscriptPath()
            }
            .disabled(transcriber.selectedTranscriptPath.isEmpty)

            Divider()

            Button("Очистить расшифровку", systemImage: "trash", role: .destructive) {
                transcriber.clearTranscript()
            }
            .disabled(transcriber.transcript.isEmpty)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(Studio.well, in: RoundedRectangle(cornerRadius: 7))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(Studio.ink)
        .accessibilityLabel("Действия с записью")
        .help("Действия с записью")
        .popover(isPresented: $showsTranscriptPath, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Файл расшифровки")
                    .font(.headline)
                Text(verbatim: transcriber.selectedTranscriptPath)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Скопировать путь") { transcriber.copySelectedTranscriptPath() }
            }
            .padding(18)
            .frame(width: 360, alignment: .leading)
        }
    }

    private var audioPlayerBar: some View {
        let matches = transcriber.playbackMatchesSelectedAudio
        let isPlaying = matches && transcriber.isPlaying
        let position = matches ? transcriber.playbackCurrentTime : 0
        let duration = matches ? transcriber.playbackDuration : transcriber.selectedPlaybackDurationEstimate

        return HStack(spacing: 9) {
            Button {
                transcriber.togglePlayback()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Studio.accent)
                    .frame(width: 30, height: 30)
                    .background(Studio.accentWash, in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isPlaying ? "Пауза" : "Воспроизвести")
            .help(isPlaying ? "Пауза" : "Воспроизвести")
            .disabled(!transcriber.canPlaySelectedAudio)

            Text(durationText(position))
                .fixedSize()

            Slider(
                value: Binding(get: { position }, set: { transcriber.seekPlayback(to: $0) }),
                in: 0...max(duration, 0.1)
            )
            .accessibilityLabel("Позиция воспроизведения")
            .accessibilityValue(durationText(position))
            .disabled(!transcriber.canPlaySelectedAudio)

            Text(durationText(duration))
                .fixedSize()

            if transcriber.canSelectMixedPlaybackAudio {
                Picker("Дорожки", selection: $transcriber.selectedPlaybackAudioMode) {
                    ForEach(PlaybackAudioMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 112)
                .help("Воспроизводить собеседника или оба голоса")
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(Studio.muted)
        .padding(.vertical, 7)
        .padding(.horizontal, 9)
        .background(Studio.well, in: RoundedRectangle(cornerRadius: 10))
    }

    private var transcriptToolbar: some View {
        HStack(spacing: 9) {
            Text("Расшифровка")
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            if transcriber.selectedSession?.hasWhisperTranscript == true {
                Picker("Версия расшифровки", selection: Binding(
                    get: { transcriber.selectedTranscriptKind },
                    set: { kind in
                        if kind != transcriber.selectedTranscriptKind {
                            transcriber.toggleTranscriptKind()
                        }
                    }
                )) {
                    Text("Live").tag(TranscriptKind.live)
                    Text("Whisper").tag(TranscriptKind.whisper)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 110)
            }

            Button {
                transcriber.runWhisperOnSelectedSession()
            } label: {
                Label(transcriber.isWhisperRunning ? "Обработка…" : "Уточнить Whisper", systemImage: "waveform.badge.magnifyingglass")
                    .fixedSize()
            }
            .controlSize(.small)
            .disabled(!transcriber.canRunWhisper)
            .help(transcriber.isWhisperConfigured
                ? "Перераспознать запись через Whisper"
                : "Whisper не настроен. Запустите Scripts/setup_whisper.sh")
        }
    }

    @ViewBuilder
    private var transcriptArea: some View {
        if transcriber.showsSplitTranscript {
            let counterpart = transcriber.counterpartTranscript
            let own = transcriber.ownTranscript
            if counterpart.isEmpty && own.isEmpty && !transcriber.transcript.isEmpty {
                transcriptText(transcriber.transcript, placeholder: "Текст появится здесь")
            } else {
                GeometryReader { geometry in
                    let ownHeight = min(228, max(0, geometry.size.height - 1) * 0.45)

                    VStack(spacing: 0) {
                        speakerPane("Собеседник", icon: "speaker.wave.2", accent: Studio.signal,
                                    background: Studio.signalWash, text: counterpart)
                            .frame(maxHeight: .infinity)
                        StudioRule()
                        speakerPane("Мои фразы", icon: "mic", accent: Studio.accent,
                                    background: Studio.accentWash, text: own)
                            .frame(height: ownHeight)
                    }
                }
            }
        } else {
            transcriptText(transcriber.transcript, placeholder: "Текст появится здесь")
        }
    }

    private func speakerPane(_ title: String, icon: String, accent: Color, background: Color, text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(accent)
                    .frame(width: 24, height: 24)
                    .background(background, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.top, 7)

            transcriptText(text, placeholder: "Пока нет текста", topPadding: 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func transcriptText(_ text: String, placeholder: String, topPadding: CGFloat = 12) -> some View {
        ScrollView {
            Text(text.isEmpty ? placeholder : text)
                .font(.system(size: text.isEmpty ? 13 : 15))
                .foregroundStyle(text.isEmpty ? Studio.muted : Studio.ink)
                .lineSpacing(5)
                .textSelection(.enabled)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, topPadding)
                .padding(.bottom, 10)
                .padding(.trailing, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Text(transcriber.wordCountText)
                .fixedSize()

            if !transcriber.whisperStatus.isEmpty {
                if transcriber.isWhisperRunning {
                    ProgressView().controlSize(.small)
                }
                Text(transcriber.whisperStatus)
                    .lineLimit(1)
                    .help(transcriber.whisperStatus)
            }

            Spacer(minLength: 0)

            Button {
                transcriber.copyTranscript()
            } label: {
                Label(transcriber.copyButtonTitle, systemImage: "doc.on.doc")
                    .fixedSize()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(transcriber.transcript.isEmpty)
        }
        .font(.system(size: 12))
        .foregroundStyle(Studio.muted)
        .padding(.vertical, 10)
    }

    private static let detailDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        return formatter
    }()
}

private struct SessionRow: View {
    let session: RecordingSession
    let isActive: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: isActive ? "record.circle.fill" : session.source.symbol)
                .font(.system(size: 13, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isActive ? Studio.accent : Studio.muted)
                .frame(width: 23)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(session.title.isEmpty ? "Без названия" : session.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("\(Self.rowDateFormatter.string(from: session.createdAt)) · \(isActive ? "запись" : durationText(session.durationSeconds))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Studio.muted)
                    .lineLimit(1)
                    .accessibilityLabel("\(session.source.detailTitle), \(Self.rowDateFormatter.string(from: session.createdAt)), \(isActive ? "идёт запись" : durationText(session.durationSeconds))")
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private static let rowDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM, HH:mm"
        return formatter
    }()
}

private extension AudioSource {
    var symbol: String {
        switch self {
        case .callAndMicrophone: return "waveform"
        case .callAudio: return "speaker.wave.2"
        case .microphone: return "mic"
        }
    }

    var detailTitle: String {
        self == .callAndMicrophone ? "Звонок + микрофон" : title
    }
}

private extension View {
    @ViewBuilder
    func sessionKeyboardFocus() -> some View {
        if #available(macOS 14, *) {
            focusable(interactions: [.activate, .edit])
        } else {
            focusable()
        }
    }
}

private func durationText(_ seconds: TimeInterval) -> String {
    TranscriptSegment.timecode(for: max(0, seconds))
}
