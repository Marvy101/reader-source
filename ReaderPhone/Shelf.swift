import SwiftUI
import Combine
import EventKit
import UserNotifications
import PDFKit
import UniformTypeIdentifiers

@main
struct ReaderPhone: App {
    @UIApplicationDelegateAdaptor(BookOrientation.self) private var orientation
    @State private var library = Library()
    @Environment(\.scenePhase) private var phase

    init() {
        UNUserNotificationCenter.current().delegate = ReadingReminders.shared
    }

    var body: some Scene {
        WindowGroup {
            Shelf(library: library)
                .preferredColorScheme(.light)
                .tint(QuietReaderColor.ink)
                .task { await library.sync() }
                .task {
                    RoadArrivals.shared.attach(library)
                    #if READER_PERSONAL_REMINDERS
                    await ReadingReminders.shared.startPersonalReminders(library)
                    #endif
                    await ReadingReminders.shared.refreshTrips(library)
                    RoadArrivals.shared.offerPersonalSetup()
                }
                .onChange(of: ReadingReminders.shared.enabled) { _, _ in RoadArrivals.shared.refresh() }
                .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
                    Task { await ReadingReminders.shared.refreshTrips(library) }
                }
                .onChange(of: ReadingReminders.shared.requestedBook, initial: true) { _, id in
                    guard let id, let file = library.files.first(where: { $0.id == id }) else { return }
                    ReadingReminders.shared.requestedBook = nil
                    if library.volume?.id != id {
                        Task { await library.open(file) }
                    }
                }
                .onChange(of: library.session?.user.id) { _, _ in ReadingReminders.shared.cancel() }
                .onReceive(Timer.publish(every: 8, on: .main, in: .common).autoconnect()) { _ in
                    if phase == .active {
                        Task {
                            if library.volume == nil && Date.now.timeIntervalSince(library.synced ?? .distantPast) >= 30 {
                                await library.sync()
                            } else {
                                await library.refreshPositions()
                            }
                        }
                    }
                }
                .task(id: library.session?.user.id) { await library.account.followChats() }
                .onChange(of: library.account.chats.paused) { wasPaused, paused in
                    if wasPaused && !paused { Task { await library.sync() } }
                }
                .onChange(of: phase) {
                    if phase == .active {
                        RoadArrivals.shared.refresh()
                        Task {
                            await ReadingReminders.shared.refreshTrips(library)
                            RoadArrivals.shared.offerPersonalSetup()
                        }
                    }
                    if phase == .background {
                        Task { await ReadingReminders.shared.schedule(library) }
                    }
                    if phase != .inactive { Task { await library.sync() } }
                }
        }
    }
}

struct Shelf: View {
    @Bindable var library: Library
    @State private var account = false
    @State private var importing = false
    @State private var addingPaper = false
    @State private var stagedPaper: URL?
    @State private var query = ""
    @State private var section = "everything"
    @State private var thread: PhoneThread?
    @State private var newChat = false

    private var filtered: [ReaderLibraryFile] {
        library.recentFiles.filter { file in
            guard query.isEmpty || file.title.localizedCaseInsensitiveContains(query) else { return false }
            let progress = library.places[file.id]?.progress ?? 0
            switch section {
            case "reading": return progress > 0 && progress < 0.995
            case "papers": return library.isPaper(file)
            case "finished": return progress >= 0.995
            default: return true
            }
        }
    }

    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(["everything", "reading", "papers", "finished", "kept", "ai"], id: \.self) { item in
                    QuietActionWord(title: item, size: 14, isSelected: section == item) {
                        section = item
                        query = ""
                    }.frame(minHeight: 42)
                }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 20) {
            if library.account.chats.paused {
                Text("Chat sync paused. Saved conversations are available offline.").font(.callout)
            }
            Button { newChat = true } label: { Label("New conversation", systemImage: "square.and.pencil") }
            ForEach(library.threads.filter { thread in
                query.isEmpty || thread.snapshot.messages.contains { $0.text.localizedCaseInsensitiveContains(query) }
            }) { item in
                Button { thread = item } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(item.snapshot.source?.publicationTitle ?? item.snapshot.generatedTitle ?? "Chat")
                            .font(QuietReaderTypography.appVoice(size: 15)).foregroundStyle(.secondary)
                        Text(item.snapshot.messages.first?.text ?? item.snapshot.draftQuestion)
                            .font(.headline).lineLimit(2)
                        Text(item.snapshot.messages.last?.text ?? "").foregroundStyle(.secondary).lineLimit(3)
                    }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
            }
        }
    }
    private var recent: ReaderLibraryFile? {
        library.files.filter { library.places[$0.id] != nil }.max {
            (library.places[$0.id]?.lastOpenedAt ?? .distantPast) <
            (library.places[$1.id]?.lastOpenedAt ?? .distantPast)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    #if DEBUG
                    if let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, name != "Reader" {
                        Text(name).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    #endif
                    HStack {
                        Text("reader").font(QuietReaderTypography.appVoice(size: 34))
                        Spacer()
                        if library.busy { ProgressView() }
                        Menu {
                            Button("Add paper from link", systemImage: "link") { addingPaper = true }
                            Button("Import from Files", systemImage: "folder") { importing = true }
                        } label: {
                            Image(systemName: "plus").frame(width: 40, height: 44)
                        }.accessibilityLabel("Import book")
                        Button { account = true } label: {
                            QuietAccountMarkView(mark: library.account.accountMark).frame(width: 40, height: 44)
                        }.accessibilityLabel("Account")
                    }
                    if let error = library.error {
                        Text(error).font(.callout).foregroundStyle(.red)
                    }
                    tabs
                    TextField("Search " + section, text: $query).padding(12)
                        .background(QuietReaderColor.highlight, in: RoundedRectangle(cornerRadius: 12))
                    if section == "ai" {
                        history
                    } else if section == "kept" {
                        KeptList(library: library, marks: library.notebook.highlights.filter {
                            query.isEmpty || $0.selectedText.localizedCaseInsensitiveContains(query) ||
                            ($0.note ?? "").localizedCaseInsensitiveContains(query)
                        }) { mark in
                            if let file = library.files.first(where: { $0.sha256 == mark.publicationFingerprint }) {
                                Task { await library.open(file, at: mark.locator) }
                            } else { library.error = "This book is unavailable." }
                        }
                    } else if library.files.isEmpty {
                        VStack(spacing: 20) {
                            Image(systemName: "books.vertical").font(.system(size: 54, weight: .thin))
                            Text("A place for your books").font(.system(.title, design: .serif))
                            Text(library.session == nil ? "Sign in to continue reading, or open a PDF, EPUB or TXT from Files on this iPhone." : "Open a PDF, EPUB or TXT from Files to add it to Reader.")
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                            Button("Open a book") { importing = true }
                                .foregroundStyle(QuietReaderColor.paper).buttonStyle(.borderedProminent).controlSize(.large)
                        }.padding(28).frame(maxWidth: .infinity).padding(.vertical, 50)
                    } else {
                        if let book = recent, query.isEmpty, section == "everything" {
                            Button { open(book) } label: {
                                HStack(spacing: 20) {
                                    Cover(file: book, url: library.url(book)).frame(width: 102)
                                    VStack(alignment: .leading, spacing: 12) {
                                        QuietVoiceText(text: "continue reading", size: 16, color: QuietReaderColor.voice)
                                        Text(book.title).font(QuietReaderTypography.content(size: 21, weight: .medium)).lineLimit(3)
                                        if let place = library.places[book.id] {
                                            ProgressView(value: place.progress).tint(QuietReaderColor.progress)
                                            Text(book.pdf ? "Page \(place.locator.position + 1)" : place.progress.formatted(.percent.precision(.fractionLength(0))))
                                                .font(.caption)
                                        }
                                    }
                                }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Divider()
                        }
                        if filtered.isEmpty { ContentUnavailableView.search(text: query) }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 24)], spacing: 28) {
                            ForEach(filtered) { file in
                                Button { open(file) } label: {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Cover(file: file, url: library.url(file))
                                        Text(file.title).font(QuietReaderTypography.content(size: 16, weight: .medium)).lineLimit(2, reservesSpace: true)
                                        HStack {
                                            Text(file.format?.displayName ?? "")
                                            Spacer()
                                            if !FileManager.default.fileExists(atPath: library.url(file).path) {
                                                Image(systemName: "icloud.and.arrow.down")
                                            } else if let state = library.places[file.id] {
                                                Text(state.progress, format: .percent.precision(.fractionLength(0)))
                                            }
                                        }.font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    if library.session == nil {
                        Button("Sync with your Mac") { account = true }.font(QuietReaderTypography.appVoice(size: 16))
                    } else if let date = library.synced {
                        Text("Synced at \(date.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(16).disabled(library.busy)
            }
            .refreshable { await library.sync() }
            .background(QuietReaderColor.paper.ignoresSafeArea())
            .foregroundStyle(QuietReaderColor.ink)
            .sheet(item: $thread) { PhoneChat(library: library, thread: $0) }
            .sheet(isPresented: $newChat) { PhoneChat(library: library) }
            .sheet(isPresented: $account) { Account(library: library) }
            .sheet(isPresented: $addingPaper, onDismiss: {
                guard let file = stagedPaper else { return }
                stagedPaper = nil
                Task {
                    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                    await library.add(file)
                }
            }) {
                PaperLinkSheet(signedIn: library.session != nil) { stagedPaper = $0 }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf, .epub, .plainText]) { result in
                do {
                    let url = try result.get()
                    Task { await library.add(url) }
                } catch { library.error = error.localizedDescription }
            }
            .fullScreenCover(item: $library.volume, onDismiss: {
                BookOrientation.set(.allButUpsideDown)
                Task { await library.sync() }
            }) {
                Pages(library: library, book: $0)
            }
        }
    }

    private func open(_ file: ReaderLibraryFile) { Task { await library.open(file) } }
}

struct Account: View {
    let library: Library
    @State private var email = ""
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                NavigationLink("Reading reminders") { ReminderSettings(library: library) }
                if let session = library.session {
                    Text(session.user.email ?? "Signed in")
                    Button("Sync now") { Task { await library.sync() } }
                    if !library.localChats.isEmpty {
                        Section {
                            Button("Copy local chats into this account on this iPhone") { library.copyLocalChats() }
                        } footer: {
                            Text("Copies conversations saved while signed out. Chat history stays on this device.")
                        }
                    }
                    Button("Sign out", role: .destructive) { library.signOut(); dismiss() }
                } else {
                    Section("Use your Reader account") {
                        TextField("Email", text: $email).keyboardType(.emailAddress)
                            .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Password", text: $password).textContentType(.password)
                        Button("Sign in") {
                            Task {
                                await library.signIn(email.trimmingCharacters(in: .whitespaces), password)
                                if library.session != nil { dismiss() }
                            }
                        }.disabled(email.isEmpty || password.isEmpty)
                    }
                    Text("Books opened while signed out stay on this iPhone. Imports while signed in are uploaded to Reader.")
                }
                if library.busy { ProgressView() }
                if let error = library.error { Text(error).foregroundStyle(.red) }
            }.disabled(library.busy || library.syncing).navigationTitle("Account")
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct Cover: View {
    let file: ReaderLibraryFile
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Rectangle().fill([QuietReaderColor.ink, Color.indigo, .brown, .teal][Int(file.id.uuid.0) % 4].gradient)
            .aspectRatio(0.69, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "sparkle").font(.caption)
                        Text(file.title).font(.system(.title3, design: .serif)).lineLimit(5)
                        Rectangle().frame(width: 34, height: 1)
                    }.padding(12).foregroundStyle(QuietReaderColor.paper).multilineTextAlignment(.center)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 5)
            .task(id: FileManager.default.fileExists(atPath: url.path)) {
                let pdf = file.pdf
                guard file.format != .plainText else { return }
                image = await Task.detached(priority: .utility) {
                    guard FileManager.default.fileExists(atPath: url.path) else { return nil as UIImage? }
                    if pdf {
                        return PDFDocument(url: url)?.page(at: 0)?.thumbnail(of: CGSize(width: 320, height: 480), for: .mediaBox)
                    }
                    guard let cover = try? EPUBPublicationLoader.load(from: url).coverURL else { return nil }
                    return UIImage(contentsOfFile: cover.path)
                }.value
            }
    }
}
