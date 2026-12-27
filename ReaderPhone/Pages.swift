import PDFKit
import SwiftUI
import WebKit

struct Pages: View {
    let library: Library
    let book: Volume
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var height
    @State private var surface = ReadingSurface()
    @State private var editing: ReaderAnnotation?
    @State private var finding = false
    @State private var seeingMarks = false
    @State private var chatting = false
    @State private var prompt: HighlightQuestionDraft?
    @State private var rotationFailed = false
    @State private var missingSelection = false
    @State private var jumpID = UUID()
    @State private var index: Int
    @State private var offset: Int
    @State private var document: PDFDocument?
    @AppStorage("readerFontSize") private var size = 20
    private var count: Int { book.epub?.spine.count ?? document?.pageCount ?? 0 }

    init(library: Library, book: Volume) {
        self.library = library
        self.book = book
        let place = library.destination ?? library.places[book.id]?.locator
        if let epub = book.epub {
            _index = State(initialValue: epub.spine.firstIndex { $0.id == place?.resourceID } ?? 0)
            _offset = State(initialValue: place?.position ?? 0)
        } else if book.text != nil {
            _index = State(initialValue: 0)
            _offset = State(initialValue: place?.position ?? 0)
        } else {
            let pdf = PDFDocument(url: book.url)
            _document = State(initialValue: pdf)
            _index = State(initialValue: min(max(0, Int(place?.resourceID.dropFirst(5) ?? "") ?? place?.position ?? 0), max(0, (pdf?.pageCount ?? 1) - 1)))
            _offset = State(initialValue: 0)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down").frame(width: 44, height: 44)
                }.accessibilityLabel("Library")
                Text(book.file.title).font(QuietReaderTypography.content(size: 15, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
                if height == .compact { navigation }
                Button {
                    BookOrientation.set(height == .compact ? .portrait : .landscape) { rotationFailed = true }
                } label: {
                    Image(systemName: "rotate.right")
                        .frame(width: 36, height: 44)
                }.accessibilityLabel(height == .compact ? "Read in portrait" : "Read in landscape")
                Button { Task { await capture(asking: false) } } label: {
                    Image(systemName: "highlighter").frame(width: 36, height: 44)
                }.accessibilityLabel("Highlight selection")
                Button { Task { await capture(asking: true) } } label: {
                    Image(systemName: "bubble.left").frame(width: 36, height: 44)
                }.accessibilityLabel("Ask Reader")
                Menu {
                    Button("Automatic rotation") { BookOrientation.set(.allButUpsideDown) }
                    Button("Find in book") { finding = true }
                    Button("Kept passages") { seeingMarks = true }
                    if !book.file.pdf {
                        Stepper("Text size: \(size)", value: $size, in: 14...32, step: 2)
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 36, height: 44) }
                .accessibilityLabel("Reading options")
            }.padding(.horizontal, 8)
            if let epub = book.epub {
                let chapter = index
                EPUBChapter(surface: surface, marks: currentMarks, publication: epub, index: chapter, offset: offset, size: size) { position, fraction in
                    guard index == chapter else { return }
                    offset = position
                    record(position, fraction)
                }.id("\(index)-\(size)-\(jumpID)")
            } else if let text = book.text {
                Chapter(surface: surface, marks: currentMarks, root: text.rootDirectory, url: text.documentURL, offset: offset, size: size) { position, fraction in
                    offset = position
                    record(position, fraction)
                }.id("\(size)-\(jumpID)")
            } else if let document, count > 0 {
                FixedPage(document: document, index: index, surface: surface, marks: currentMarks)
                    .simultaneousGesture(DragGesture(minimumDistance: 50).onEnded { gesture in
                        let d = gesture.translation
                        if surface.pdf?.currentSelection == nil, abs(d.width) > 2 * abs(d.height) { move(index + (d.width < 0 ? 1 : -1)) }
                    })
            } else {
                ContentUnavailableView("Cannot open this PDF", systemImage: "doc")
            }
            if height != .compact { navigation }
        }
        .background(QuietReaderColor.paper.ignoresSafeArea())
        .foregroundStyle(QuietReaderColor.ink)
        .onAppear {
            if let locator = library.destination {
                library.destination = nil
                jump(to: locator)
            } else if library.places[book.id] == nil && (count > 0 || book.text != nil) {
                record(0, 0)
            }
        }
        .onChange(of: library.resumeRevision) {
            guard let place = library.places[book.id]?.locator else { return }
            if let epub = book.epub {
                guard let section = epub.spine.firstIndex(where: { $0.id == place.resourceID }) else { return }
                index = section
            } else if book.file.pdf {
                guard let page = Int(place.resourceID.dropFirst(5)), (0..<count).contains(page) else { return }
                index = page
                return
            }
            offset = place.position
            jumpID = UUID()
        }
        .onChange(of: index) { installSelectionActions() }
        .onAppear { installSelectionActions() }
        .onDisappear { surface.onSelection = nil }
        .alert("Could not rotate this book", isPresented: $rotationFailed) { Button("OK") {} }
        .alert("Select a passage first", isPresented: $missingSelection) {
            Button("OK") {}
        } message: { Text("Press and hold a word, drag the selection handles, then tap the highlighter.") }
        .sheet(item: $editing) { MarkEditor(library: library, mark: $0) }
        .sheet(isPresented: $chatting) { PhoneChat(library: library, source: prompt, volume: book, page: book.file.pdf ? index + 1 : nil) }
        .sheet(isPresented: $finding) {
            BookSearch(book: book) { locator in
                jump(to: locator)
                finding = false
            }
        }
        .sheet(isPresented: $seeingMarks) {
            NavigationStack {
                ScrollView {
                    KeptList(library: library, marks: bookMarks) { mark in
                        jump(to: mark.locator)
                        seeingMarks = false
                    }.padding()
                }.navigationTitle("Kept").toolbar { Button("Done") { seeingMarks = false } }
            }
        }
        .sheet(isPresented: $jumping) {
            NavigationStack {
                List(0..<count, id: \.self) { item in
                    Button {
                        move(item)
                        jumping = false
                    } label: {
                        HStack {
                            Text(label(item))
                            Spacer()
                            if index == item { Image(systemName: "checkmark") }
                        }
                    }
                }.navigationTitle(book.file.pdf ? "Pages" : "Contents")
            }
        }
    }

    private func jump(to locator: ReaderLocator) {
        if let document, book.file.pdf {
            let target = Int(locator.resourceID.dropFirst(5)) ?? 0
            move(target)
            guard let page = document.page(at: target), let text = page.string,
                  let exact = locator.textAnchor?.exact, !exact.isEmpty else { return }
            let start = text.index(text.startIndex, offsetBy: min(max(0, locator.position), text.count))
            guard let range = text.range(of: exact, options: .caseInsensitive, range: start..<text.endIndex)
                    ?? text.range(of: exact, options: .caseInsensitive),
                  let selection = page.selection(for: NSRange(range, in: text)) else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                guard index == target else { return }
                surface.pdf?.setCurrentSelection(selection, animate: false)
                surface.pdf?.go(to: selection.bounds(for: page), on: page)
            }
        } else {
            index = book.epub?.spine.firstIndex { $0.id == locator.resourceID } ?? 0
            offset = locator.position
            jumpID = UUID()
            record(offset, locator.progression)
        }
    }

    private var bookMarks: [ReaderAnnotation] {
        library.notebook.highlights.filter { $0.publicationFingerprint == book.fingerprint }
    }

    private var currentMarks: [ReaderAnnotation] {
        let id = book.epub?.spine[index].id ?? (book.file.pdf ? "page-\(index)" : "text")
        return bookMarks.filter { $0.locator.resourceID == id }
    }

    private func installSelectionActions() {
        surface.onSelection = { asking in Task { await capture(asking: asking) } }
    }

    private func capture(asking: Bool) async {
        let selection = await surface.passage(book: book, index: index, allowPage: asking)
        if asking {
            prompt = selection.map {
                HighlightQuestionDraft(publicationID: book.id, publicationTitle: book.file.title,
                    publicationAuthor: book.epub?.author ?? "", publicationFormat: book.file.format ?? .pdf,
                    selection: $0, context: ReaderSelectionContext(before: "", after: ""))
            }
            chatting = true
        } else if let selection {
            editing = ReaderAnnotation(publicationFingerprint: book.fingerprint, locator: selection.locator,
                                       selectedText: selection.selectedText)
        } else { missingSelection = true }
    }

    @ViewBuilder private var navigation: some View {
        if book.text != nil {
            Text(library.places[book.id]?.progress ?? 0, format: .percent.precision(.fractionLength(0)))
                .font(.caption).padding()
        } else {
            HStack {
                Button { move(index - 1) } label: { Image(systemName: "arrow.left").frame(width: 48, height: 48) }
                    .disabled(index == 0).accessibilityLabel("Previous")
                if height != .compact { Spacer() }
                if count > 0 {
                    Button { jumping = true } label: {
                        Text("\(book.file.pdf ? "Page" : "Section") \(index + 1) of \(count)")
                            .font(.subheadline.monospacedDigit()).padding(10)
                    }
                }
                if height != .compact { Spacer() }
                Button { move(index + 1) } label: { Image(systemName: "arrow.right").frame(width: 48, height: 48) }
                    .disabled(index + 1 >= count).accessibilityLabel("Next")
            }.padding(.horizontal, height == .compact ? 0 : 16)
        }
    }

    @State private var jumping = false

    private func label(_ item: Int) -> String {
        guard let epub = book.epub else { return "Page \(item + 1)" }
        return epub.tableOfContents.first { $0.resourceID == epub.spine[item].id }?.title ?? "Section \(item + 1)"
    }

    private func move(_ target: Int) {
        guard target >= 0, target < count, target != index else { return }
        index = target
        offset = 0
        record(0, 0)
    }

    private func record(_ position: Int, _ fraction: Double) {
        if let epub = book.epub {
            library.record(book, resource: epub.spine[index].id, position: position, fraction: fraction,
                           progress: PublicationFormat.epub.progress(index: index, count: count, progression: fraction))
        } else if book.text != nil {
            library.record(book, resource: "text", position: position, fraction: fraction, progress: fraction)
        } else {
            let progress = PublicationFormat.pdf.progress(index: index, count: count, progression: 0)
            library.record(book, resource: "page-\(index)", position: index, fraction: progress, progress: progress)
        }
    }
}

private struct FixedPage: UIViewRepresentable {
    let document: PDFDocument
    let index: Int

    let surface: ReadingSurface
    let marks: [ReaderAnnotation]

    func makeUIView(context: Context) -> PhonePDFView {
        let view = PhonePDFView()
        view.surface = surface
        surface.pdf = view
        view.displayMode = .singlePage
        view.backgroundColor = UIColor(QuietReaderColor.paper)
        view.document = document
        view.autoScales = false
        return view
    }

    func updateUIView(_ view: PhonePDFView, context: Context) {
        if let page = document.page(at: index) { view.show(page, marks: marks) }
    }
}

private struct EPUBChapter: View {
    let surface: ReadingSurface
    let marks: [ReaderAnnotation]
    let publication: EPUBPublication
    let index: Int
    let offset: Int
    let size: Int
    let onScroll: (Int, Double) -> Void
    @State private var url: URL?
    @State private var failure: String?

    var body: some View {
        Group {
            if let url {
                Chapter(surface: surface, marks: marks, root: publication.rootDirectory, url: url, offset: offset, size: size, onScroll: onScroll)
            } else if let failure {
                ContentUnavailableView("Could not open section", systemImage: "book.closed", description: Text(failure))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            let book = publication
            let section = index
            do {
                url = try await Task.detached {
                    try EPUBContinuousDocumentBuilder.build(publication: book, chapter: section)
                }.value
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct Chapter: UIViewRepresentable {
    let surface: ReadingSurface
    let marks: [ReaderAnnotation]
    let root: URL
    let url: URL
    let offset: Int
    let size: Int
    let onScroll: (Int, Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let view = PhoneTextView(frame: .zero, configuration: config)
        view.surface = surface
        view.navigationDelegate = context.coordinator
        view.scrollView.delegate = context.coordinator
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isOpaque = false
        view.backgroundColor = UIColor(QuietReaderColor.paper)
        surface.web = view
        context.coordinator.view = view
        view.loadFileURL(url, allowingReadAccessTo: root)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        if context.coordinator.chapter.marks != marks { ReadingSurface.paint(marks, in: view) }
        context.coordinator.chapter = self
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, UIScrollViewDelegate {
        var chapter: Chapter
        weak var view: WKWebView?
        init(_ chapter: Chapter) { self.chapter = chapter }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.isFileURL == true && action.request.url?.standardizedFileURL.path == chapter.url.standardizedFileURL.path ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ReadingSurface.paint(chapter.marks, in: webView)
            webView.evaluateJavaScript("""
            (() => {
              const meta = document.createElementNS('http://www.w3.org/1999/xhtml','meta');
              meta.name='viewport'; meta.content='width=device-width, initial-scale=1';
              document.head.append(meta);
              const style = document.createElementNS('http://www.w3.org/1999/xhtml','style');
              style.textContent = 'html,body {background:#fff!important;color:#1d1d1f!important} body {margin:22px!important;font:\(chapter.size)px/1.65 Georgia!important} p {font:inherit!important} img,svg {max-width:100%!important;height:auto!important}';
              document.head.append(style);
              let remaining = \(max(0, chapter.offset));
              if (!remaining) return;
              const walker = document.createTreeWalker(document.querySelector('.reader-resource') || document.body, NodeFilter.SHOW_TEXT);
              while (walker.nextNode()) {
                const node = walker.currentNode;
                if (remaining > node.length) { remaining -= node.length; continue; }
                const range = document.createRange();
                range.setStart(node,remaining); range.collapse(true);
                window.scrollBy(0,range.getBoundingClientRect().top - innerHeight/4);
                break;
              }
            })()
            """)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { capture() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { capture() }
        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { capture() }

        private func capture() {
            view?.evaluateJavaScript("""
            (() => {
              const caret = document.caretRangeFromPoint(innerWidth/2, innerHeight/4);
              const root = document.querySelector('.reader-resource') || document.body;
              if (!caret || !root.contains(caret.startContainer)) return null;
              const range = document.createRange();
              range.selectNodeContents(root);
              range.setEnd(caret.startContainer, caret.startOffset);
              return [range.toString().length, scrollY / Math.max(1,document.documentElement.scrollHeight-innerHeight)];
            })()
            """) { [weak self] result, _ in
                guard let pair = result as? [NSNumber], pair.count == 2 else { return }
                self?.chapter.onScroll(pair[0].intValue, min(1, max(0, pair[1].doubleValue)))
            }
        }
    }
}
