import AppKit
import SwiftUI
import Translation

@MainActor
final class NotesModel: ObservableObject {
    struct Caption: Identifiable {
        let id: Int
        let source: AudioSource
        let time: Date
        let english: String
        var russian: String?
        var translationFailed = false
    }

    enum Phase: Equatable {
        case idle, preparing, listening, stopping
    }

    private static let english = Locale.Language(identifier: "en-US")
    private static let russian = Locale.Language(identifier: "ru-RU")
    private static let folderKey = "notesSaveFolder"

    @Published private(set) var phase = Phase.idle
    @Published private(set) var failure: String?
    @Published private(set) var captions: [Caption] = []
    @Published private(set) var partials: [AudioSource: String] = [:]
    @Published private(set) var translationSetup: TranslationSession.Configuration?
    @Published private(set) var folderPath = UserDefaults.standard.string(forKey: folderKey) ?? ""
    @Published private(set) var isSaving = false
    @Published private(set) var saved = false
    @Published var showConfiguration = false
    @Published var showUnsaved = false
    @Published var showSave = false
    @Published var exportTitle = ""
    @Published private(set) var saveFailure: String?
    @Published private var recording: RecordedTake?

    private var capture: CallAudio?
    private var runID: UUID?
    private var translateInput: AsyncStream<Caption>.Continuation?
    private var translator: Task<Void, Never>?

    var hasUnsavedTake: Bool { recording != nil && !saved }
    var canSave: Bool { phase == .idle && hasUnsavedTake && !isSaving }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Save Folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if !folderPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        }
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        folderPath = folder.path
        UserDefaults.standard.set(folder.path, forKey: Self.folderKey)
    }

    func start() async {
        guard phase == .idle, !isSaving else { return }
        phase = .preparing
        failure = nil
        let languageStatus = await LanguageAvailability().status(from: Self.english, to: Self.russian)
        switch languageStatus {
        case .installed:
            await startCapture()
        case .supported:
            translationSetup = .init(source: Self.english, target: Self.russian)
        case .unsupported:
            failToStart("The required Apple Translation language pair is unavailable on this Mac.")
        @unknown default:
            failToStart("Could not check Apple Translation.")
        }
    }

    func completeTranslationSetup(error: String?) async {
        guard phase == .preparing, translationSetup != nil else { return }
        if let error { failToStart(error) }
        else { await startCapture() }
        translationSetup = nil
    }

    private func startCapture() async {
        let id = UUID()
        runID = id
        do {
            try await AppleSpeech.prepare()
            let jobs = AsyncStream<Caption>.makeStream()
            translateInput = jobs.continuation
            translator = Task { [weak self] in
                let session = TranslationSession(installedSource: Self.english, target: Self.russian)
                for await caption in jobs.stream {
                    do {
                        let translated = try await session.translate(caption.english)
                        self?.setTranslation(translated.targetText, for: caption.id, run: id)
                    } catch {
                        self?.setTranslation(nil, for: caption.id, run: id)
                    }
                }
            }

            capture = try await CallAudio.start { [weak self] update in
                self?.receive(update, run: id)
            } failure: { [weak self] error in
                Task { @MainActor [weak self] in
                    await self?.handleCaptureError(error, run: id)
                }
            }
            recording = nil
            saved = false
            exportTitle = ""
            saveFailure = nil
            captions.removeAll()
            partials.removeAll()
            phase = .listening
            if failure != nil { await stop(flush: false) }
        } catch {
            translateInput?.finish()
            await translator?.value
            translateInput = nil
            translator = nil
            failToStart(CaptureError.message(for: error))
        }
    }

    func stop(flush: Bool = true) async {
        guard phase == .listening else { return }
        phase = .stopping
        let stopped = await capture?.stop(flush: flush)
        capture = nil
        partials.removeAll()
        translateInput?.finish()
        await translator?.value
        translateInput = nil
        translator = nil
        runID = nil
        if let stopped, !stopped.tracks.isEmpty {
            recording = stopped
        } else if failure == nil {
            failure = RecordingError.noAudio.localizedDescription
        }
        phase = .idle
    }

    func requestSave() {
        guard canSave else { return }
        saveFailure = nil
        showSave = true
    }

    func save() async {
        guard canSave, let recording, !folderPath.isEmpty else { return }
        guard let encoder = Bundle.main.url(forAuxiliaryExecutable: "lame") else {
            saveFailure = RecordingError.missingEncoder.localizedDescription
            return
        }
        isSaving = true
        saveFailure = nil
        let folder = URL(fileURLWithPath: folderPath, isDirectory: true)
        let title = exportTitle
        let transcript = transcriptText(startedAt: recording.startedAt)
        defer { isSaving = false }
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try recording.save(to: folder, title: title, transcript: transcript, encoder: encoder)
            }.value
            saved = true
            self.recording = nil
            showSave = false
        } catch {
            saveFailure = "Could not save the files. \(error.localizedDescription)"
        }
    }

    private func transcriptText(startedAt: Date) -> String {
        let date = startedAt.formatted(.dateTime.year().month().day().hour().minute().second().timeZone())
        var blocks = ["Notes — \(date)"]
        for record in captions {
            let elapsed = max(0, Int(record.time.timeIntervalSince(startedAt)))
            let time = String(format: "%02d:%02d:%02d", elapsed / 3600, (elapsed / 60) % 60, elapsed % 60)
            let translation = record.russian ?? (record.translationFailed ? "Translation unavailable." : "")
            blocks.append(["[\(time)] \(record.source.rawValue)", record.english, translation]
                .filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private func receive(_ update: SpeechUpdate, run: UUID) {
        guard run == runID, phase == .listening || phase == .stopping else { return }
        let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if update.isFinal {
            partials[update.source] = nil
            guard !text.isEmpty else { return }
            let caption = Caption(id: captions.count, source: update.source, time: .now, english: text)
            captions.append(caption)
            translateInput?.yield(caption)
        } else {
            partials[update.source] = text.isEmpty ? nil : text
        }
    }

    private func setTranslation(_ text: String?, for captionID: Int, run: UUID) {
        guard run == runID, captions.indices.contains(captionID) else { return }
        captions[captionID].russian = text
        captions[captionID].translationFailed = text == nil
    }

    private func handleCaptureError(_ error: Error, run: UUID) async {
        guard run == runID, phase == .preparing || phase == .listening else { return }
        failure = CaptureError.message(for: error)
        if phase == .listening { await stop(flush: false) }
    }

    private func failToStart(_ reason: String) {
        runID = nil
        phase = .idle
        failure = reason
    }
}

struct NotesView: View {
    @StateObject private var model = NotesModel()
    @Environment(\.openURL) private var openURL
    private let translationColor = Color(red: 0.68, green: 0.90, blue: 0.72)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
            if let failure = model.failure { errorBanner(failure) }
            Divider()
            transcript
        }
        .frame(minWidth: 480, minHeight: 340)
        .preferredColorScheme(.dark)
        .translationTask(model.translationSetup, action: Self.prepareTranslation(for: model))
        .sheet(isPresented: $model.showConfiguration) { configuration }
        .sheet(isPresented: $model.showSave) { saveSheet }
        .alert("Unsaved note", isPresented: $model.showUnsaved) {
            Button("Cancel", role: .cancel) {}
            Button("Discard and Start", role: .destructive) { Task { await model.start() } }
        } message: {
            Text("Save this note before starting another, or discard it.")
        }
    }

    private nonisolated static func prepareTranslation(for model: NotesModel)
        -> @Sendable (TranslationSession) async -> Void {
        { session in
            do {
                try await session.prepareTranslation()
                await model.completeTranslationSetup(error: nil)
            } catch {
                await model.completeTranslationSetup(error: error.localizedDescription)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button(model.phase == .listening ? "Stop" : "Start") {
                if model.phase == .listening {
                    Task { await model.stop() }
                } else if model.hasUnsavedTake {
                    model.showUnsaved = true
                } else {
                    Task { await model.start() }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isSaving || model.phase == .preparing || model.phase == .stopping)

            Button(model.saved ? "Saved" : "Save", action: model.requestSave)
            .disabled(!model.canSave)

            if model.isSaving || model.phase == .preparing || model.phase == .stopping {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button("Configuration", systemImage: "gearshape") { model.showConfiguration = true }
                .disabled(model.isSaving)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Configuration").font(.title2.weight(.semibold))
            Text("Save Folder").font(.headline)
            HStack(alignment: .top) {
                Text(model.folderPath.isEmpty ? "No folder selected" : model.folderPath)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Choose Folder…") { model.chooseFolder() }
            }
            HStack {
                Spacer()
                Button("Done") { model.showConfiguration = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 450)
    }

    private var saveSheet: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Save Note").font(.title2.weight(.semibold))
            TextField("Title (optional)", text: $model.exportTitle)
                .textFieldStyle(.roundedBorder)
                .disabled(model.isSaving)
            HStack {
                Text(model.folderPath.isEmpty ? "No folder selected" : model.folderPath)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.folderPath.isEmpty {
                    Button("Choose Folder…") { model.chooseFolder() }.disabled(model.isSaving)
                }
            }
            if let error = model.saveFailure {
                Text(error).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                if model.isSaving { ProgressView().controlSize(.small) }
                Button("Cancel") { model.showSave = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isSaving)
                Button("Save") { Task { await model.save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.folderPath.isEmpty || !model.canSave)
            }
        }
        .padding(22)
        .frame(width: 450)
        .interactiveDismissDisabled(model.isSaving)
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(message)
            if model.phase == .idle, model.failure != nil, !model.hasUnsavedTake {
                HStack {
                    Button("System Audio Settings") { openSettings("Privacy_ScreenCapture") }
                    Button("Microphone Settings") { openSettings("Privacy_Microphone") }
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.orange.opacity(0.14))
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 15) {
                    if model.captions.isEmpty && model.partials.isEmpty && model.phase == .idle {
                        Text("Click Start to take notes.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(model.captions) { caption in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(caption.source.rawValue).font(.caption).foregroundStyle(.secondary)
                            Text(caption.english).foregroundStyle(.white)
                            if let russian = caption.russian {
                                Text(russian).foregroundStyle(translationColor)
                            } else if caption.translationFailed {
                                Text("Translation unavailable.").foregroundStyle(.secondary)
                            }
                        }
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                    ForEach(AudioSource.allCases, id: \.self) { source in
                        if let text = model.partials[source] {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(source.rawValue).font(.caption).foregroundStyle(.secondary)
                                Text(text).font(.body).foregroundStyle(.white)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Color.clear.frame(height: 1).id("latest")
                }
                .padding(19)
            }
            .background(Color(red: 0.105, green: 0.111, blue: 0.116))
            .onChange(of: model.captions.count) { _, _ in scroll.scrollTo("latest", anchor: .bottom) }
            .onChange(of: model.partials) { _, _ in scroll.scrollTo("latest", anchor: .bottom) }
        }
    }

    private func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            openURL(url)
        }
    }
}

@main
struct NotesApp: App {
    var body: some Scene {
        Window("Notes", id: "notes") {
            NotesView()
        }
        .defaultSize(width: 665, height: 490)
    }
}
