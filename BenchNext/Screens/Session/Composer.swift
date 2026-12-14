import AVFoundation
import BenchKit
import PhotosUI
import Speech
import SwiftUI

/// The message box: text, pictures, files, slash commands, @ mentions,
/// shell mode (!), side questions (/btw), and hold to talk. Drafts are kept
/// per session until sent.
struct Composer: View {
    let mac: MacState
    let session: CompanionSession
    let project: CompanionProject
    @Environment(\.companionPalette) private var palette
    @State private var text = ""
    @State private var attachments: [Attachment] = []
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var dictation = Dictation()
    @FocusState private var focused: Bool
    @State private var saveTask: Task<Void, Never>?

    struct Attachment: Identifiable {
        let id = UUID()
        var name: String
        var data: Data
        var preview: UIImage?
    }

    static let maxAttachments = 4

    var body: some View {
        VStack(spacing: 8) {
            suggestions
            if !attachments.isEmpty { attachmentStrip }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    PhotosPicker(selection: $photoItems, maxSelectionCount: Self.maxAttachments - attachments.count, matching: .images) {
                        Label("Photos", systemImage: "photo")
                    }
                    Button { importing = true } label: { Label("Files", systemImage: "doc") }
                } label: {
                    Image(systemName: "plus").font(.body.weight(.semibold)).frame(width: 36, height: 36)
                        .foregroundStyle(palette.ink)
                        .background(palette.raised, in: Circle())
                }
                .disabled(attachments.count >= Self.maxAttachments)
                .accessibilityLabel("Attach")

                HStack(alignment: .bottom, spacing: 6) {
                    if isShell { Pill(text: "Shell", symbol: "terminal", tint: palette.accent).padding(.bottom, 7) }
                    TextField(placeholder, text: $text, axis: .vertical)
                        .lineLimit(1...8)
                        .focused($focused)
                        .padding(.vertical, 9)
                        .onSubmit(send)
                        .submitLabel(.return)
                }
                .padding(.horizontal, 12)
                .cardPlate(DK.Radius.field)
                .overlay(RoundedRectangle(cornerRadius: DK.Radius.field, style: .continuous).strokeBorder(palette.hairline))

                trailingButton
            }
        }
        .onAppear(perform: loadDraft)
        .onChange(of: text) { _, _ in saveDraftSoon() }
        .onChange(of: dictation.text) { _, said in
            guard !said.isEmpty else { return }
            text = dictation.prefix + said
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task { await addPhotos(items) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls.prefix(Self.maxAttachments - attachments.count) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), data.count < 20 << 20 {
                    attachments.append(Attachment(name: url.lastPathComponent, data: data, preview: UIImage(data: data)))
                }
            }
        }
        .onDrop(of: [.image], isTargeted: nil) { providers in
            for provider in providers.prefix(Self.maxAttachments - attachments.count) {
                _ = provider.loadDataRepresentation(for: .image) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        if let resized = await Self.resized(data) { attachments.append(resized) }
                    }
                }
            }
            return true
        }
    }

    private var placeholder: String {
        if !mac.isConnected { return "Message (sends when \(mac.name) is back)" }
        if !session.canReply { return session.replyProblem ?? "Can't reply here" }
        return session.activity == .working ? "Queue a message" : "Message"
    }

    private var isShell: Bool { text.hasPrefix("!") }
    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }

    @ViewBuilder
    private var trailingButton: some View {
        if canSend {
            Button(action: send) {
                Image(systemName: "arrow.up").font(.body.weight(.bold)).frame(width: 36, height: 36)
                    .foregroundStyle(palette.onAccent)
                    .background(palette.accent, in: Circle())
            }
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel(session.activity == .working ? "Queue" : "Send")
        } else if session.activity == .working {
            Button {
                mac.perform(.interrupt(sessionID: session.id), chat: session.id)
                Haptics.tap()
            } label: {
                Image(systemName: "stop.fill").font(.body).frame(width: 36, height: 36)
                    .foregroundStyle(.white)
                    .background(DK.error, in: Circle())
            }
            .keyboardShortcut(".", modifiers: .command)
            .accessibilityLabel("Stop")
        } else {
            TalkButton(dictation: dictation) { dictation.prefix = text.isEmpty ? "" : text + " " }
        }
    }

    // MARK: Suggestions

    @ViewBuilder
    private var suggestions: some View {
        let items = suggestionItems
        if !items.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items, id: \.insert) { item in
                        Button {
                            apply(item)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.symbol).foregroundStyle(palette.accent).frame(width: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                                    if let detail = item.detail {
                                        Text(detail).font(.caption).foregroundStyle(palette.inkMuted).lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            .cardPlate(DK.Radius.control)
            .overlay(RoundedRectangle(cornerRadius: DK.Radius.control, style: .continuous).strokeBorder(palette.hairline))
        }
    }

    private struct Suggestion {
        var symbol: String
        var title: String
        var detail: String?
        var insert: String
    }

    private var suggestionItems: [Suggestion] {
        if text.hasPrefix("/"), !text.contains(" ") {
            let typed = text.dropFirst().lowercased()
            var all = [Suggestion(symbol: "questionmark.bubble", title: "/btw", detail: "Ask a side question without adding it to the conversation", insert: "/btw ")]
            all += (mac.slashCommands[project.id] ?? []).map {
                Suggestion(symbol: "command", title: "/" + $0.name, detail: $0.description, insert: "/\($0.name) ")
            }
            return Array(all.filter { typed.isEmpty || $0.title.dropFirst().lowercased().hasPrefix(typed) }.prefix(20))
        }
        if let word = text.split(separator: " ", omittingEmptySubsequences: false).last, word.hasPrefix("@") {
            let typed = word.dropFirst().lowercased()
            let paths = mac.files[project.id]?.paths ?? []
            let matches = paths.lazy.filter { typed.isEmpty || $0.lowercased().contains(typed) }.prefix(12)
            return matches.map { Suggestion(symbol: "doc", title: ($0 as NSString).lastPathComponent, detail: $0, insert: $0) }
        }
        return []
    }

    private func apply(_ item: Suggestion) {
        if item.insert.hasPrefix("/") {
            text = item.insert
        } else {
            var words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            words[words.count - 1] = "@" + item.insert + " "
            text = words.joined(separator: " ")
        }
        Haptics.tap()
    }

    // MARK: Attachments

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if let preview = attachment.preview {
                                Image(uiImage: preview).resizable().scaledToFill()
                            } else {
                                VStack(spacing: 4) {
                                    Image(systemName: "doc").font(.title3)
                                    Text(attachment.name).font(.caption2).lineLimit(2)
                                }
                                .padding(6)
                                .foregroundStyle(palette.inkMuted)
                            }
                        }
                        .frame(width: 64, height: 64)
                        .background(palette.raised)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        Button {
                            attachments.removeAll { $0.id == attachment.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .offset(x: 6, y: -6)
                        .accessibilityLabel("Remove \(attachment.name)")
                    }
                }
            }
            .padding(.top, 6)
        }
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            guard attachments.count < Self.maxAttachments, let data = try? await item.loadTransferable(type: Data.self) else { continue }
            if let resized = await Self.resized(data) { attachments.append(resized) }
        }
    }

    /// A picture at most 2,048 points on its long side, as JPEG, made off
    /// the main thread.
    nonisolated static func resized(_ data: Data) async -> Attachment? {
        await Task.detached(priority: .userInitiated) {
            guard let image = UIImage(data: data) else { return nil }
            let longest = max(image.size.width, image.size.height)
            let scale = min(1, 2048 / max(longest, 1))
            let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            guard let jpeg = resized.jpegData(compressionQuality: 0.82) else { return nil }
            let preview = resized.preparingThumbnail(of: CGSize(width: 160, height: 160))
            return Attachment(name: "Photo-\(UUID().uuidString.prefix(6)).jpg", data: jpeg, preview: preview)
        }.value
    }

    // MARK: Sending

    private func send() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        if trimmed.hasPrefix("/btw ") {
            let question = String(trimmed.dropFirst(5))
            mac.perform(.askSideQuestion(sessionID: session.id, id: UUID(), question: question))
        } else if attachments.isEmpty {
            mac.perform(.reply(sessionID: session.id, text: trimmed), chat: session.id, text: trimmed)
        } else {
            let files = attachments.map { CompanionAttachment(name: $0.name, data: $0.data) }
            mac.perform(.replyWithAttachments(sessionID: session.id, text: trimmed, attachments: files), chat: session.id,
                        text: trimmed.isEmpty ? "\(files.count) attached" : trimmed)
        }
        text = ""
        attachments = []
        dictation.prefix = ""
        saveTask?.cancel()
        mac.database.save(draft: "", for: session.id)
        Haptics.tap()
    }

    private func loadDraft() {
        if text.isEmpty, let draft = mac.database.draft(for: session.id) { text = draft }
        if mac.slashCommands[project.id] == nil { mac.ask(.slashCommands(projectID: project.id)) }
        if mac.files[project.id] == nil { mac.ask(.watchFiles(projectID: project.id)) }
    }

    private func saveDraftSoon() {
        saveTask?.cancel()
        let text = text, id = session.id, database = mac.database
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            database.save(draft: text, for: id)
        }
    }
}

/// Hold to talk: listens while held, on this device, and puts the words in
/// the message box to check before sending.
struct TalkButton: View {
    let dictation: Dictation
    let willStart: () -> Void
    @Environment(\.companionPalette) private var palette
    @GestureState private var holding = false

    var body: some View {
        Image(systemName: dictation.isListening ? "waveform" : "mic.fill")
            .symbolEffect(.variableColor.iterative, isActive: dictation.isListening)
            .font(.body)
            .frame(width: 36, height: 36)
            .foregroundStyle(dictation.isListening ? palette.onAccent : palette.ink)
            .background(dictation.isListening ? palette.accent : palette.raised, in: Circle())
            .scaleEffect(holding ? 1.15 : 1)
            .animation(.snappy, value: holding)
            .gesture(
                LongPressGesture(minimumDuration: 0.15)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .updating($holding) { value, state, _ in
                        if case .second(true, _) = value { state = true }
                    }
                    .onChanged { value in
                        if case .second(true, _) = value, !dictation.isListening {
                            willStart()
                            Haptics.tap()
                            dictation.start()
                        }
                    }
                    .onEnded { _ in dictation.stop() }
            )
            .accessibilityLabel("Hold to talk")
            .accessibilityAction(named: dictation.isListening ? "Stop listening" : "Start listening") {
                if dictation.isListening { dictation.stop() } else { willStart(); dictation.start() }
            }
            .alert("Can't listen", isPresented: Binding(get: { dictation.problem != nil }, set: { if !$0 { dictation.problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(dictation.problem ?? "")
            }
    }
}

@MainActor
@Observable
final class Dictation {
    private(set) var isListening = false
    private(set) var text = ""
    var prefix = ""
    var problem: String?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?

    /// True from the press until the finger lifts. Asking for permission
    /// takes a while the first time, and by then the hold may be over.
    @ObservationIgnored private var isHeld = false

    func start() {
        guard !isListening, !isHeld else { return }
        isHeld = true
        problem = nil
        Task {
            guard await Self.speechAllowed(), await AVAudioApplication.requestRecordPermission() else {
                isHeld = false
                problem = "Allow the microphone and speech recognition for Workbench in Settings, then try again."
                return
            }
            if isHeld { begin() }
        }
    }

    private func begin() {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            isHeld = false
            problem = "Speech recognition isn't available right now."
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // On this device only: what you say never leaves the phone.
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.addsPunctuation = true
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // No microphone to hear (a call in progress, a simulator without
        // one): a tap with an empty format raises an exception.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            problem = "The microphone isn't available right now."
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            return
        }
        Self.tap(input, format: format, into: request)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            problem = "The microphone isn't available right now."
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            return
        }
        self.engine = engine
        self.request = request
        text = ""
        isListening = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let said = result?.bestTranscription.formattedString
            let finished = result?.isFinal == true || error != nil
            Task { @MainActor in
                guard let self else { return }
                if let said { self.text = said }
                if finished { self.finish() }
            }
        }
    }

    // The system calls these two back on its own threads. They're kept
    // off the main actor, since a closure made on it checks that it's
    // called there and stops the app when it isn't.

    private nonisolated static func speechAllowed() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private nonisolated static func tap(_ input: AVAudioInputNode, format: AVAudioFormat, into request: SFSpeechAudioBufferRecognitionRequest) {
        nonisolated(unsafe) let request = request
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
            request.append(buffer)
        }
    }

    func stop() {
        isHeld = false
        request?.endAudio()
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        isListening = false
    }

    private func finish() {
        stop()
        task = nil
        request = nil
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
