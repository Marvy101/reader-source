import SwiftUI
import UniformTypeIdentifiers

struct KeptList: View {
    let library: Library
    let marks: [ReaderAnnotation]
    let jump: (ReaderAnnotation) -> Void
    @State private var editing: ReaderAnnotation?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if marks.isEmpty {
                ContentUnavailableView("No highlights", systemImage: "highlighter", description: Text("Select text in a book, then tap the highlighter."))
            }
            ForEach(marks) { mark in
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Circle().fill(mark.highlightColor.swiftUIColor).frame(width: 11, height: 11)
                        Text(library.files.first { $0.sha256 == mark.publicationFingerprint }?.title ?? "Highlight")
                            .font(QuietReaderTypography.appVoice(size: 15)).foregroundStyle(.secondary)
                        Spacer()
                        Button { editing = mark } label: { Image(systemName: "square.and.pencil").padding(8) }
                            .accessibilityLabel("Edit note")
                    }
                    Button { jump(mark) } label: {
                        Text(mark.selectedText).font(.custom("Georgia", size: 18)).lineSpacing(5)
                            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let note = mark.note { Text(note).foregroundStyle(.secondary).textSelection(.enabled) }
                    Divider()
                }
            }
        }.sheet(item: $editing) { MarkEditor(library: library, mark: $0) }
    }
}

struct MarkEditor: View {
    let library: Library
    let mark: ReaderAnnotation
    @State private var color: ReaderHighlightColor
    @State private var note: String
    @Environment(\.dismiss) private var dismiss

    init(library: Library, mark: ReaderAnnotation) {
        self.library = library
        self.mark = mark
        _color = State(initialValue: mark.highlightColor)
        _note = State(initialValue: mark.note ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(mark.selectedText).font(.custom("Georgia", size: 18)).lineSpacing(5)
                        .background(color.swiftUIColor.opacity(0.45))
                    HStack {
                        ForEach(ReaderHighlightColor.allCases, id: \.self) { choice in
                            Button { color = choice } label: {
                                Circle().fill(choice.swiftUIColor).frame(width: 36, height: 36)
                                    .overlay { if choice == color { Image(systemName: "checkmark") } }
                            }.accessibilityLabel(choice.displayName)
                        }
                    }
                    TextField("Add a note", text: $note, axis: .vertical).lineLimit(4...14)
                }.padding().frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Highlight").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        library.keep(ReaderAnnotation(id: mark.id, publicationFingerprint: mark.publicationFingerprint,
                            locator: mark.locator, selectedText: mark.selectedText, note: note.isEmpty ? nil : note,
                            notePlacement: mark.notePlacement, highlightColor: color, createdAt: mark.createdAt, updatedAt: .now))
                        dismiss()
                    }
                }
            }
        }
    }
}

struct PhoneChat: View {
    let library: Library
    @State private var id: UUID
    let volume: Volume?
    let page: Int?
    @State private var preparing = false
    @State private var assistant: ReaderAssistantSession
    @State private var attaching = false
    @State private var signingIn = false
    @Environment(\.dismiss) private var dismiss

    init(library: Library, thread: PhoneThread? = nil, source: HighlightQuestionDraft? = nil, volume: Volume? = nil, page: Int? = nil) {
        self.volume = volume
        self.page = page
        self.library = library
        _id = State(initialValue: thread?.id ?? UUID())
        _assistant = State(initialValue: thread.map { ReaderAssistantSession(snapshot: $0.snapshot) } ?? ReaderAssistantSession(source: source))
    }

    var body: some View {
        @Bindable var assistant = assistant
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if let source = assistant.source {
                                Text(source.publicationTitle).font(QuietReaderTypography.appVoice(size: 16))
                                Text(source.selection.selectedText).lineLimit(5).foregroundStyle(.secondary)
                                    .padding(.leading, 12).overlay(alignment: .leading) { Rectangle().fill(QuietReaderColor.hairline).frame(width: 2) }
                            }
                            ForEach(assistant.messages) { message in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(message.role == .reader ? "you" : "reader").font(QuietReaderTypography.appVoice(size: 14)).foregroundStyle(.secondary)
                                    Text(message.displayText).textSelection(.enabled).lineSpacing(5)
                                    if let label = message.evidenceLabel { Text(label).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                            if assistant.isAnswering { ProgressView() }
                            if let error = assistant.errorMessage { Text(error).foregroundStyle(.red) }
                            Color.clear.frame(height: 1).id("end")
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.onChange(of: assistant.messages.last?.text) { proxy.scrollTo("end") }
                }
                if library.session == nil {
                    Button("Sign in to ask Reader") { signingIn = true }.padding()
                } else {
                    if let volume {
                        Menu {
                            if let source = assistant.source {
                                Button("selection") { assistant.attachSelection(source) }
                            }
                            ForEach(ReaderContextScope.userSelectableScopes, id: \.rawValue) { scope in
                                Button(scope.title) { prepare(volume, scope: scope) }
                            }
                        } label: {
                            Text(preparing ? "Preparing book…" : assistant.contextScopeLabel ?? "Choose book context")
                                .font(.caption)
                        }.disabled(preparing || assistant.isAnswering)
                    }
                    ForEach(assistant.pendingAttachments) { file in
                        Button { assistant.removeAttachment(file.id) } label: { Label(file.filename, systemImage: "xmark.circle") }
                    }
                    HStack {
                        Button { attaching = true } label: { Image(systemName: "paperclip") }.accessibilityLabel("Attach file")
                        TextField("Ask Reader", text: $assistant.draftQuestion, axis: .vertical).lineLimit(1...5)
                        if assistant.isAnswering {
                            Button("Stop") { assistant.stopAnswering() }
                        } else {
                            Button { assistant.send(using: library.account) } label: {
                                Image(systemName: "arrow.up.circle.fill").font(.title)
                            }.accessibilityLabel("Send").disabled(!assistant.canSend || preparing)
                        }
                    }.padding()
                }
            }
            .navigationTitle(assistant.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .sheet(isPresented: $signingIn) { Account(library: library) }
        .fileImporter(isPresented: $attaching, allowedContentTypes: [.image, .pdf, .plainText], allowsMultipleSelection: true) {
            if let files = try? $0.get() { assistant.addAttachments(from: files) }
        }
        .onAppear {
            let owner = library.session?.user.id
            let session = assistant
            let threadID = id
            session.onStateChanged = { [weak session, weak library] in
                guard let session else { return }
                library?.storeChat(threadID, snapshot: session.snapshot, owner: owner)
            }
        }
        .onChange(of: library.threads.first { $0.id == id }?.snapshot) { _, value in
            if let value { assistant.receive(value) }
        }
        .onChange(of: library.session?.user.id) { dismiss() }
        .onDisappear { if assistant.isAnswering { assistant.stopAnswering() } }
    }

    private func prepare(_ volume: Volume, scope: ReaderContextScope) {
        preparing = true
        let marks = library.notebook.highlights.filter { $0.publicationFingerprint == volume.fingerprint }
        let progress = library.places[volume.id]?.progress ?? 0
        let currentPage = page
        Task {
            defer { preparing = false }
            let snapshot = await Task.detached {
                volume.makeIndex().knowledge(id: volume.id, title: volume.file.title, author: volume.epub?.author ?? "",
                    format: volume.file.format ?? .pdf, progress: progress, page: currentPage, annotations: marks)
            }.value
            if let snapshot {
                assistant.attachBookKnowledge(snapshot)
                assistant.setContextScope(scope)
            } else {
                assistant.errorMessage = "No searchable text was found in this book."
            }
        }
    }
}
