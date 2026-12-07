import AppKit
import MokaCore
import WebKit
import MokaEditor

/// Locates bundled web assets (markdown-it, mermaid, highlight.js) in the app bundle or the repo (dev builds).
enum WebAssets {
    static var directory: URL? {
        var dirs: [URL] = []
        if let r = Bundle.main.resourceURL { dirs.append(r.appendingPathComponent("Web")) }
        dirs.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Web"))
        return dirs.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("markdown-preview.html").path) }
    }
}

/// Rendered Markdown (GitHub-flavoured + Mermaid diagrams + highlighted code), PhpStorm-style preview pane.
@MainActor
final class MarkdownPreviewView: NSView, WKNavigationDelegate {
    var onOpenLocalFile: ((String) -> Void)?
    private let web: WKWebView
    private var loaded = false
    private var pending: (text: String, baseDir: String)?
    private var renderTask: Task<Void, Never>?

    override init(frame: NSRect) {
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        web = WKWebView(frame: frame, configuration: config)
        super.init(frame: frame)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        web.translatesAutoresizingMaskIntoConstraints = false
        addSubview(web)
        NSLayoutConstraint.activate([web.topAnchor.constraint(equalTo: topAnchor), web.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     web.leadingAnchor.constraint(equalTo: leadingAnchor), web.trailingAnchor.constraint(equalTo: trailingAnchor)])
        if let dir = WebAssets.directory {
            web.loadFileURL(dir.appendingPathComponent("markdown-preview.html"), allowingReadAccessTo: URL(fileURLWithPath: "/"))
        } else {
            web.loadHTMLString("<p style='font-family:-apple-system;color:gray;padding:20px'>Markdown preview assets not found.</p>", baseURL: nil)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Debounced render of `text`; relative links and images resolve against `baseDir`.
    func render(_ text: String, baseDir: String, immediately: Bool = false) {
        pending = (text, baseDir)
        guard loaded else { return }
        renderTask?.cancel()
        renderTask = Task { [weak self] in
            if !immediately { try? await Task.sleep(nanoseconds: 250_000_000) }
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func flush() {
        guard let p = pending else { return }
        let b64 = Data(p.text.utf8).base64EncodedString()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let base = URL(fileURLWithPath: p.baseDir, isDirectory: true).absoluteString
        web.evaluateJavaScript("render('\(b64)', \(dark), '\(base.replacingOccurrences(of: "'", with: "\\'"))')", completionHandler: nil)
    }

    /// PNG of the rendered page (tests / automation).
    func snapshotPNG(_ done: @escaping (Data?) -> Void) {
        web.takeSnapshot(with: nil) { img, _ in
            guard let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { done(nil); return }
            done(rep.representation(using: .png, properties: [:]))
        }
    }

    func scroll(toFraction f: CGFloat) {
        guard loaded else { return }
        web.evaluateJavaScript("scrollToFraction(\(max(0, min(1, f))))", completionHandler: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        flush()
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        flush()
    }

    /// Links: web URLs open in the browser, local files (e.g. other .md docs) open in the IDE.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard action.navigationType == .linkActivated, let url = action.request.url else { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        if url.isFileURL {
            if url.fragment != nil, url.path == webView.url?.path { return }   // in-page anchor
            onOpenLocalFile?(url.path)
        } else if ["http", "https", "mailto"].contains(url.scheme ?? "") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Editor | Split | Preview for Markdown documents, like PhpStorm's Markdown editor.
@MainActor
final class MarkdownDocumentView: NSView, NSSplitViewDelegate {
    enum Mode: Int { case editor = 0, split = 1, preview = 2 }
    let editor: CodeEditorView
    let preview = MarkdownPreviewView()
    private let split = ThemedSplitView()
    private let modeControl = NSSegmentedControl()
    private let path: String
    var mode: Mode { didSet { applyMode(); UserDefaults.standard.set(mode.rawValue, forKey: "IDEmMarkdownMode") } }

    init(editor: CodeEditorView, path: String) {
        self.editor = editor
        self.path = path
        self.mode = Mode(rawValue: UserDefaults.standard.object(forKey: "IDEmMarkdownMode") as? Int ?? 1) ?? .split
        super.init(frame: .zero)
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.translatesAutoresizingMaskIntoConstraints = false
        editor.translatesAutoresizingMaskIntoConstraints = true
        split.addArrangedSubview(editor)
        split.addArrangedSubview(preview)
        addSubview(split)

        modeControl.segmentCount = 3
        for (i, (symbol, tip)) in [("doc.plaintext", "Editor only"), ("rectangle.split.2x1", "Editor and Preview"), ("eye", "Preview only")].enumerated() {
            modeControl.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: tip), forSegment: i)
            modeControl.setToolTip(tip, forSegment: i)
            modeControl.setWidth(28, forSegment: i)
        }
        modeControl.segmentStyle = .roundRect
        modeControl.controlSize = .small
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        addSubview(modeControl)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: topAnchor), split.bottomAnchor.constraint(equalTo: bottomAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor), split.trailingAnchor.constraint(equalTo: trailingAnchor),
            modeControl.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            modeControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
        ])
        preview.onOpenLocalFile = { [weak self] p in self?.onOpenLocalFile?(p) }
        NotificationCenter.default.addObserver(self, selector: #selector(editorScrolled), name: NSView.boundsDidChangeNotification,
                                               object: editor.textView.enclosingScrollView?.contentView)
        applyMode()
        refresh(immediately: true)
    }
    required init?(coder: NSCoder) { fatalError() }

    var onOpenLocalFile: ((String) -> Void)?

    func refresh(immediately: Bool = false) {
        guard mode != .editor else { return }
        preview.render(editor.text, baseDir: (path as NSString).deletingLastPathComponent, immediately: immediately)
    }

    @objc private func modeChanged() { mode = Mode(rawValue: modeControl.selectedSegment) ?? .split }

    private func applyMode() {
        modeControl.selectedSegment = mode.rawValue
        editor.isHidden = mode == .preview
        preview.isHidden = mode == .editor
        split.adjustSubviews()
        if mode == .split {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.split.bounds.width > 0 else { return }
                self.split.setPosition(self.split.bounds.width / 2, ofDividerAt: 0)
            }
        }
        refresh(immediately: true)
    }

    /// Keeps the preview roughly in step with the editor's scroll position.
    @objc private func editorScrolled() {
        guard mode == .split, let sv = editor.textView.enclosingScrollView else { return }
        let docH = editor.textView.frame.height - sv.contentView.bounds.height
        guard docH > 0 else { return }
        preview.scroll(toFraction: sv.contentView.bounds.origin.y / docH)
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat { 200 }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat { splitView.bounds.width - 200 }
}
