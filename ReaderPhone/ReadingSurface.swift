import PDFKit
import SwiftUI
import WebKit

@MainActor final class ReadingSurface {
    var onSelection: ((Bool) -> Void)?

    func addActions(to builder: any UIMenuBuilder) {
        guard builder.system == .context, let onSelection else { return }
        let menu = UIMenu(options: .displayInline, children: [
            UIAction(title: "Highlight", image: UIImage(systemName: "highlighter")) { _ in onSelection(false) },
            UIAction(title: "Ask Reader", image: UIImage(systemName: "bubble.left")) { _ in onSelection(true) }
        ])
        if builder.menu(for: .standardEdit) != nil {
            builder.insertSibling(menu, beforeMenu: .standardEdit)
        } else {
            builder.insertChild(menu, atStartOfMenu: .root)
        }
    }

    weak var pdf: PDFView?
    weak var web: WKWebView?

    func passage(book: Volume, index: Int, allowPage: Bool) async -> ReaderSelection? {
        if let pdf, let page = pdf.document?.page(at: index) {
            let selection = pdf.currentSelection
            let selected = selection?.pages.contains(page) == true ? selection?.string : nil
            guard let value = selected ?? (allowPage ? page.string : nil), !value.isEmpty else { return nil }
            let text = String(value.prefix(4000))
            let pageText = page.string ?? ""
            let offset = pageText.range(of: text).map {
                pageText.distance(from: pageText.startIndex, to: $0.lowerBound)
            } ?? 0
            let rects = (selection?.selectionsByLine() ?? []).compactMap { line -> ReaderRect? in
                guard line.pages.contains(page) else { return nil }
                let r = line.bounds(for: page)
                return ReaderRect(x: r.minX, y: r.minY, width: r.width, height: r.height)
            }
            return ReaderSelection(locator: ReaderLocator(publicationFingerprint: book.fingerprint, resourceID: "page-\(index)",
                position: offset, progression: Double(offset) / Double(max(1, pageText.count)),
                textAnchor: TextAnchor(exact: text, prefix: "", suffix: ""), rectangles: rects), selectedText: text)
        }
        guard let web else { return nil }
        let script = """
        (() => {
          const root = document.querySelector('.reader-resource') || document.body;
          const sel = getSelection();
          let p = 0, text = '';
          if (sel.rangeCount && !sel.isCollapsed && root.contains(sel.anchorNode)) {
            const r = sel.getRangeAt(0), before = document.createRange();
            before.selectNodeContents(root);
            before.setEnd(r.startContainer, r.startOffset);
            p = before.toString().length;
            text = r.toString();
          } else if (\(allowPage)) {
            const r = document.caretRangeFromPoint(innerWidth/2, 30);
            if (r && root.contains(r.startContainer)) {
              const before = document.createRange();
              before.selectNodeContents(root); before.setEnd(r.startContainer,r.startOffset);
              p = before.toString().length;
            }
            text = root.textContent.slice(p,p+3500);
          }
          return [text.slice(0,4000),p,scrollY/Math.max(1,document.documentElement.scrollHeight-innerHeight)];
        })()
        """
        guard let pair = try? await web.evaluateJavaScript(script) as? [Any], pair.count == 3,
              let text = pair.first as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let position = pair[1] as? Int else { return nil }
        return ReaderSelection(locator: ReaderLocator(publicationFingerprint: book.fingerprint,
            resourceID: book.epub?.spine[index].id ?? "text", position: position,
            progression: pair[2] as? Double ?? 0, textAnchor: TextAnchor(exact: text, prefix: "", suffix: "")), selectedText: text)
    }

    static func paint(_ marks: [ReaderAnnotation], in view: WKWebView) {
        let payload = marks.map { ["offset": String($0.locator.position), "text": $0.selectedText, "color": $0.highlightColor.rawValue] }
        guard let data = try? JSONEncoder().encode(payload), let json = String(data: data, encoding: .utf8) else { return }
        let rules = ReaderHighlightColor.allCases.map {
            "::highlight(\($0.rawValue)){background:rgba(\(Int($0.red * 255)),\(Int($0.green * 255)),\(Int($0.blue * 255)),.58)}"
        }.joined()
        view.evaluateJavaScript("""
        (() => {
          if (!window.CSS?.highlights) return;
          CSS.highlights.clear();
          const root = document.querySelector('.reader-resource') || document.body;
          if (!document.getElementById('reader-highlights')) {
            const style=document.createElement('style'); style.id='reader-highlights';
            style.textContent='\(rules)'; document.head.append(style);
          }
          const content=root.textContent;
          for (const mark of \(json)) {
            let start=Number(mark.offset);
            if (!content.startsWith(mark.text,start)) start=content.indexOf(mark.text);
            if (start<0) continue;
            const end=start+mark.text.length, walker=document.createTreeWalker(root,NodeFilter.SHOW_TEXT);
            let n=0, range=document.createRange();
            while(walker.nextNode()) {
              const node=walker.currentNode, next=n+node.length;
              if(start>=n && start<next) range.setStart(node,start-n);
              if(end<=next) {
                range.setEnd(node,end-n);
                if(!CSS.highlights.has(mark.color)) CSS.highlights.set(mark.color,new Highlight());
                CSS.highlights.get(mark.color).add(range); break;
              }
              n=next;
            }
          }
        })()
        """)
    }
}

final class PhonePDFView: PDFView {
    weak var surface: ReadingSurface?

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        if currentSelection?.string?.isEmpty == false { surface?.addActions(to: builder) }
    }

    private var lastSize = CGSize.zero
    private var rendered: [ReaderAnnotation] = []
    private var overlays: [PDFAnnotation] = []
    private weak var displayed: PDFPage?

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, bounds.size != lastSize, let page = displayed else { return }
        lastSize = bounds.size
        fit(page)
    }

    func show(_ page: PDFPage, marks: [ReaderAnnotation]) {
        if displayed !== page {
            overlays.forEach { $0.page?.removeAnnotation($0) }
            overlays = []
            rendered = []
            displayed = page
            go(to: page)
            fit(page)
        }
        guard rendered != marks else { return }
        rendered = marks
        overlays.forEach { $0.page?.removeAnnotation($0) }
        overlays = []
        for mark in marks {
            for rect in mark.locator.rectangles {
                let annotation = PDFAnnotation(bounds: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
                                               forType: .highlight, withProperties: nil)
                annotation.color = UIColor(mark.highlightColor.swiftUIColor).withAlphaComponent(0.55)
                page.addAnnotation(annotation)
                overlays.append(annotation)
            }
        }
    }

    private func fit(_ page: PDFPage) {
        let rect = page.bounds(for: displayBox)
        let width = page.rotation % 180 == 0 ? rect.width : rect.height
        guard width > 0, bounds.width > 0 else { return }
        let scale = bounds.width / width
        minScaleFactor = min(scale, max(0.1, scaleFactorForSizeToFit))
        maxScaleFactor = max(5, scale * 4)
        scaleFactor = scale
        go(to: CGRect(x: rect.minX, y: rect.maxY - 1, width: 1, height: 1), on: page)
    }
}

@MainActor
final class BookOrientation: NSObject, UIApplicationDelegate {
    static var mask: UIInterfaceOrientationMask = .allButUpsideDown

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.mask
    }

    static func set(_ requested: UIInterfaceOrientationMask, failure: @escaping @MainActor () -> Void = {}) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            mask = .allButUpsideDown
            return
        }
        mask = requested
        var controller = scene.keyWindow?.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: requested)) { _ in
            guard mask == requested else { return }
            mask = .allButUpsideDown
            failure()
        }
    }
}

final class PhoneTextView: WKWebView {
    weak var surface: ReadingSurface?

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        surface?.addActions(to: builder)
    }
}
