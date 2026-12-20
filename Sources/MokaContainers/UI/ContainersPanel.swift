import AppKit
import MokaCore

/// "12m", "3h", "2d": how long ago `date` was. Empty when unknown.
func ageText(since date: Date?, now: Date = Date()) -> String {
    guard let date else { return "" }
    let s = max(0, Int(now.timeIntervalSince(date)))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

/// The Containers tool window: Kubernetes (context → namespace → pods) above, running Docker containers below.
/// Double-click or Return on a pod or container asks `onOpenShell` to open a shell in it.
@MainActor
public final class ContainersPanel: NSView {
    // MARK: State (read by tests)

    public private(set) var contexts: [String] = []
    public private(set) var selectedContext: String?
    public private(set) var namespaces: [String] = []
    public private(set) var namespaceIsFreeText = false
    public private(set) var selectedNamespace: String?
    public private(set) var visibleGroups: [PodGroup] = []
    public private(set) var dockerContainers: [DockerContainer] = []
    public private(set) var dockerContextName: String?
    /// Error, missing tool or empty-namespace text shown in place of the pod list.
    public private(set) var kubeMessage: String?
    public private(set) var dockerMessage: String?
    public private(set) var isProductionSelected = false
    /// A short note under the pod list (a pod that can't take a shell); the list stays.
    public private(set) var notice: String?

    public var onOpenShell: ((ShellTarget) -> Void)?
    /// Asks which container to open; the default pops a menu at the pod's row.
    var choosePresenter: ([String], @escaping (String) -> Void) -> Void = { _, _ in }

    private let kube: KubeClient
    private let docker: DockerClient
    private let memory: ContainersMemory
    private var pods: [KubePod] = []
    private var podFilter = ""
    private var kubeGeneration = 0
    private var dockerGeneration = 0
    private var kubeLoads = 0 { didSet { syncLoading() } }
    private var dockerLoads = 0 { didSet { syncLoading() } }

    // MARK: Views

    private let productionBar = NSView()
    private let kubeLoader = MokaLoadingView()
    private let dockerLoader = MokaLoadingView()
    private let contextPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let namespaceBox = NSComboBox()
    private let filterField = NSSearchField()
    private let podOutline = ReturnOutlineView()
    private let podScroll = NSScrollView()
    private let kubeMessageLabel = NSTextField(wrappingLabelWithString: "")
    private let noticeLabel = NSTextField(wrappingLabelWithString: "")
    private let dockerTitle = NSTextField(labelWithString: "Docker")
    private let dockerTable = ReturnTableView()
    private let dockerScroll = NSScrollView()
    private let dockerMessageLabel = NSTextField(wrappingLabelWithString: "")
    private var outlineItems: [GroupNode] = []
    private var themeObserver: NSObjectProtocol?

    public init(kube: KubeClient, docker: DockerClient, memory: ContainersMemory) {
        self.kube = kube
        self.docker = docker
        self.memory = memory
        super.init(frame: .zero)
        choosePresenter = { [weak self] names, choose in self?.popUpContainerMenu(names, choose) }
        buildLayout()
        themeObserver = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        render()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) } }

    // MARK: Loading

    /// Lists contexts (restoring the remembered one) and Docker containers, concurrently.
    public func reload() async {
        async let k: Void = reloadKube()
        async let d: Void = reloadDocker()
        _ = await (k, d)
    }

    func reloadKube() async {
        let g = bumpKube()
        kubeLoads += 1
        defer { kubeLoads -= 1 }
        do {
            let list = try await kube.contexts()
            guard g == kubeGeneration else { return }
            contexts = list
        } catch {
            guard g == kubeGeneration else { return }
            contexts = []; selectedContext = nil; namespaces = []; selectedNamespace = nil; pods = []
            kubeMessage = message(error)
            render()
            return
        }
        var pick = memory.context.flatMap { contexts.contains($0) ? $0 : nil }
        if pick == nil, let current = await kube.currentContext(), contexts.contains(current) { pick = current }
        guard g == kubeGeneration else { return }
        if let pick = pick ?? contexts.first {
            await selectContext(pick)
        } else {
            kubeMessage = "No contexts in your kubeconfig"
            render()
        }
    }

    public func selectContext(_ name: String) async {
        selectedContext = name
        memory.context = name
        isProductionSelected = isProductionContext(name)
        namespaces = []; selectedNamespace = nil; namespaceIsFreeText = false
        pods = []; kubeMessage = nil; notice = nil
        render()
        let g = bumpKube()
        kubeLoads += 1
        defer { kubeLoads -= 1 }
        do {
            let list = try await kube.namespaces(context: name)
            guard g == kubeGeneration else { return }
            namespaces = list
        } catch ContainersError.forbidden {
            guard g == kubeGeneration else { return }
            namespaceIsFreeText = true
        } catch {
            guard g == kubeGeneration else { return }
            kubeMessage = message(error)
            render()
            return
        }
        render()
        if let ns = memory.namespace(for: name), namespaceIsFreeText || namespaces.contains(ns) {
            await selectNamespace(ns)
        }
    }

    public func selectNamespace(_ name: String) async {
        let ns = name.trimmingCharacters(in: .whitespaces)
        guard let context = selectedContext, !ns.isEmpty else { return }
        selectedNamespace = ns
        memory.setNamespace(ns, for: context)
        kubeMessage = nil; notice = nil
        render()
        let g = bumpKube()
        kubeLoads += 1
        defer { kubeLoads -= 1 }
        do {
            let list = try await kube.pods(context: context, namespace: ns)
            guard g == kubeGeneration else { return }
            pods = list
            kubeMessage = list.isEmpty ? "No pods in \(ns)" : nil
        } catch {
            guard g == kubeGeneration else { return }
            pods = []
            kubeMessage = message(error)
        }
        render()
    }

    /// The tool window was opened again: pod names change on every deploy, so list the namespace's pods and the
    /// Docker containers again, keeping the rows on screen while they load. A Kubernetes side that failed or never
    /// got a context starts over.
    public func refreshOnShow() async {
        async let k: Void = refreshKubeOnShow()
        async let d: Void = reloadDocker()
        _ = await (k, d)
    }

    private func refreshKubeOnShow() async {
        if selectedContext == nil || (kubeMessage != nil && selectedNamespace == nil) {
            await reloadKube()
        } else if let ns = selectedNamespace {
            await selectNamespace(ns)
        }
    }

    func reloadDocker() async {
        dockerGeneration += 1
        let g = dockerGeneration
        dockerLoads += 1
        defer { dockerLoads -= 1 }
        let name = await docker.contextName()
        do {
            let list = try await docker.containers()
            guard g == dockerGeneration else { return }
            dockerContainers = list
            dockerMessage = list.isEmpty ? "No running containers" : nil
        } catch {
            guard g == dockerGeneration else { return }
            dockerContainers = []
            dockerMessage = message(error)
        }
        dockerContextName = name
        render()
    }

    private func bumpKube() -> Int { kubeGeneration += 1; return kubeGeneration }

    private func message(_ error: Error) -> String {
        (error as? ContainersError)?.message ?? error.localizedDescription
    }

    public func setPodFilter(_ text: String) {
        podFilter = text.trimmingCharacters(in: .whitespaces)
        render()
    }

    // MARK: Open Shell

    public func activatePod(named name: String) {
        guard let pod = pods.first(where: { $0.name == name }), let context = selectedContext else { return }
        notice = nil
        switch pod.shellChoice() {
        case .open(let container):
            onOpenShell?(.pod(context: context, namespace: pod.namespace.isEmpty ? (selectedNamespace ?? "") : pod.namespace,
                              pod: pod.name, container: container))
        case .choose(let names):
            choosePresenter(names) { [weak self] container in
                self?.onOpenShell?(.pod(context: context, namespace: pod.namespace.isEmpty ? (self?.selectedNamespace ?? "") : pod.namespace,
                                        pod: pod.name, container: container))
            }
        case .notRunning(let text):
            notice = text
        }
        render()
    }

    public func activateContainer(named name: String) {
        guard dockerContainers.contains(where: { $0.name == name }) else { return }
        onOpenShell?(.docker(container: name))
    }

    private func popUpContainerMenu(_ names: [String], _ choose: @escaping (String) -> Void) {
        let menu = NSMenu()
        let header = NSMenuItem(title: "Open Shell in…", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for n in names {
            menu.addItem(ClosureMenuItem(title: n) { choose(n) })
        }
        let row = podOutline.clickedRow >= 0 ? podOutline.clickedRow : podOutline.selectedRow
        let rect = row >= 0 ? podOutline.rect(ofRow: row) : podOutline.visibleRect
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 24, y: rect.maxY), in: podOutline)
    }

    // MARK: Layout

    private func buildLayout() {
        let kubeHeader = header("Kubernetes", loader: kubeLoader, action: #selector(refreshKubeTapped))
        productionBar.wantsLayer = true
        productionBar.translatesAutoresizingMaskIntoConstraints = false
        productionBar.heightAnchor.constraint(equalToConstant: 2).isActive = true

        contextPopup.target = self
        contextPopup.action = #selector(contextPicked)
        contextPopup.controlSize = .small
        contextPopup.font = UI.Font.monoUI(12)
        contextPopup.setAccessibilityLabel("Context")

        namespaceBox.completes = true
        namespaceBox.controlSize = .small
        namespaceBox.font = UI.Font.monoUI(12)
        namespaceBox.placeholderString = "Namespace"
        namespaceBox.target = self
        namespaceBox.action = #selector(namespacePicked)
        namespaceBox.setAccessibilityLabel("Namespace")

        filterField.placeholderString = "Filter pods…"
        filterField.controlSize = .small
        filterField.sendsSearchStringImmediately = true
        filterField.target = self
        filterField.action = #selector(filterChanged)

        let column = NSTableColumn(identifier: .init("pod"))
        column.resizingMask = .autoresizingMask
        podOutline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        podOutline.addTableColumn(column)
        podOutline.outlineTableColumn = column
        podOutline.headerView = nil
        podOutline.rowHeight = 22
        podOutline.style = .sourceList
        podOutline.backgroundColor = .clear
        podOutline.dataSource = self
        podOutline.delegate = self
        podOutline.target = self
        podOutline.doubleAction = #selector(podDoubleClicked)
        podOutline.onReturn = { [weak self] in self?.openSelectedPod() }
        podOutline.menu = shellMenu(#selector(openShellFromPodMenu))
        podOutline.setAccessibilityLabel("Pods")
        podScroll.documentView = podOutline
        podScroll.hasVerticalScroller = true
        podScroll.drawsBackground = false

        for l in [kubeMessageLabel, noticeLabel, dockerMessageLabel] { l.font = UI.Font.ui(13); l.isSelectable = true }

        let dockerHeader = header(nil, loader: dockerLoader, action: #selector(refreshDockerTapped), title: dockerTitle)
        let dcol = NSTableColumn(identifier: .init("container"))
        dockerTable.addTableColumn(dcol)
        dockerTable.headerView = nil
        dockerTable.rowHeight = 22
        dockerTable.backgroundColor = .clear
        dockerTable.dataSource = self
        dockerTable.delegate = self
        dockerTable.target = self
        dockerTable.doubleAction = #selector(containerDoubleClicked)
        dockerTable.onReturn = { [weak self] in self?.openSelectedContainer() }
        dockerTable.menu = shellMenu(#selector(openShellFromContainerMenu))
        dockerTable.setAccessibilityLabel("Docker containers")
        dockerScroll.documentView = dockerTable
        dockerScroll.hasVerticalScroller = true
        dockerScroll.drawsBackground = false

        let stack = NSStackView(views: [
            productionBar, kubeHeader, row("Context", contextPopup), row("Namespace", namespaceBox), filterField,
            podScroll, kubeMessageLabel, noticeLabel, separator(), dockerHeader, dockerScroll, dockerMessageLabel,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        for v in stack.arrangedSubviews {
            let inset: CGFloat = (v === productionBar || v === podScroll || v === dockerScroll) ? 0 : 10
            v.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: inset).isActive = true
            v.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -inset).isActive = true
        }
        podScroll.setContentHuggingPriority(.init(1), for: .vertical)
        podScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        let dh = dockerScroll.heightAnchor.constraint(equalToConstant: 150)
        dh.priority = .defaultHigh
        dh.isActive = true
    }

    private func header(_ text: String?, loader: MokaLoadingView, action: Selector, title: NSTextField? = nil) -> NSView {
        let label = title ?? NSTextField(labelWithString: text ?? "")
        label.font = FolioTool.sectionTitleFont()   // heading face 17, like every Folio section
        label.textColor = UI.dynamic { $0.text }
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        loader.translatesAutoresizingMaskIntoConstraints = false
        loader.widthAnchor.constraint(equalToConstant: 16).isActive = true
        loader.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let refresh = FolioIconButton(symbol: "arrow.clockwise", tip: "Refresh", target: self, action: action)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let h = NSStackView(views: [label, spacer, loader, refresh])
        h.orientation = .horizontal
        h.spacing = 6
        h.edgeInsets = NSEdgeInsets(top: 12, left: 0, bottom: 2, right: 0)
        return h
    }

    private func row(_ title: String, _ control: NSControl) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = UI.Font.ui(13)
        label.textColor = UI.dynamic { $0.secondaryText }
        label.widthAnchor.constraint(equalToConstant: 80).isActive = true
        control.setContentHuggingPriority(.init(1), for: .horizontal)
        let h = NSStackView(views: [label, control])
        h.orientation = .horizontal
        h.spacing = 6
        return h
    }

    private func separator() -> NSView {
        FolioHairline()
    }

    private func shellMenu(_ action: Selector) -> NSMenu {
        let m = NSMenu()
        let item = NSMenuItem(title: "Open Shell", action: action, keyEquivalent: "")
        item.target = self
        m.addItem(item)
        return m
    }

    // MARK: Rendering

    private func render() {
        let theme = ChromeTheme.current(for: self)
        visibleGroups = KubeParse.group(podFilter.isEmpty ? pods : pods.filter { $0.name.localizedCaseInsensitiveContains(podFilter) })

        productionBar.layer?.backgroundColor = UI.dynamic { $0.poppy }.cgColor
        productionBar.isHidden = !isProductionSelected

        contextPopup.removeAllItems()
        for c in contexts {
            contextPopup.addItem(withTitle: c)
            if isProductionContext(c) {
                contextPopup.lastItem?.attributedTitle = NSAttributedString(string: "● " + c, attributes: [
                    .foregroundColor: UI.dynamic { $0.poppy }, .font: UI.Font.ui(12),
                ])
            }
        }
        // By index: a production item's attributed title ("● name") replaces its plain title.
        contextPopup.selectItem(at: selectedContext.flatMap { contexts.firstIndex(of: $0) } ?? -1)
        contextPopup.isEnabled = !contexts.isEmpty
        contextPopup.toolTip = isProductionSelected ? "Production context" : selectedContext

        namespaceBox.removeAllItems()
        namespaceBox.addItems(withObjectValues: namespaces)
        namespaceBox.placeholderString = namespaceIsFreeText ? "Type a namespace and press Return" : "Namespace"
        if namespaceBox.currentEditor() == nil { namespaceBox.stringValue = selectedNamespace ?? "" }
        namespaceBox.isEnabled = selectedContext != nil

        kubeMessageLabel.stringValue = kubeMessage ?? ""
        kubeMessageLabel.textColor = theme.secondaryText
        kubeMessageLabel.isHidden = kubeMessage == nil
        podScroll.isHidden = kubeMessage != nil || selectedNamespace == nil
        filterField.isHidden = selectedNamespace == nil || kubeMessage != nil && pods.isEmpty
        noticeLabel.stringValue = notice ?? ""
        noticeLabel.textColor = UI.dynamic { $0.marigold }
        noticeLabel.isHidden = notice == nil

        outlineItems = visibleGroups.map { GroupNode(group: $0) }
        podOutline.reloadData()
        for item in outlineItems { podOutline.expandItem(item) }

        dockerTitle.stringValue = dockerContextName.map { "Docker · \($0)" } ?? "Docker"
        dockerMessageLabel.stringValue = dockerMessage ?? ""
        dockerMessageLabel.textColor = theme.secondaryText
        dockerMessageLabel.isHidden = dockerMessage == nil
        dockerScroll.isHidden = dockerContainers.isEmpty
        dockerTable.reloadData()
    }

    private func syncLoading() {
        for (loader, n) in [(kubeLoader, kubeLoads), (dockerLoader, dockerLoads)] {
            if n > 0 { loader.startAnimation(nil) } else { loader.stopAnimation(nil) }
        }
    }

    // MARK: Actions

    @objc private func refreshKubeTapped() { Task { await reloadKube() } }
    @objc private func refreshDockerTapped() { Task { await reloadDocker() } }

    @objc private func contextPicked() {
        guard let i = Optional(contextPopup.indexOfSelectedItem), contexts.indices.contains(i), contexts[i] != selectedContext else { return }
        let name = contexts[i]
        Task { await selectContext(name) }
    }

    @objc private func namespacePicked() {
        let ns = namespaceBox.stringValue.trimmingCharacters(in: .whitespaces)
        guard !ns.isEmpty, ns != selectedNamespace || kubeMessage != nil else { return }
        Task { await selectNamespace(ns) }
    }

    @objc private func filterChanged() { setPodFilter(filterField.stringValue) }

    @objc private func podDoubleClicked() {
        guard let node = podOutline.item(atRow: podOutline.clickedRow) as? PodNode else { return }
        activatePod(named: node.pod.name)
    }

    private func openSelectedPod() {
        guard let node = podOutline.item(atRow: podOutline.selectedRow) as? PodNode else { return }
        activatePod(named: node.pod.name)
    }

    @objc private func openShellFromPodMenu() {
        guard let node = podOutline.item(atRow: podOutline.clickedRow) as? PodNode else { return }
        activatePod(named: node.pod.name)
    }

    @objc private func containerDoubleClicked() {
        guard dockerContainers.indices.contains(dockerTable.clickedRow) else { return }
        activateContainer(named: dockerContainers[dockerTable.clickedRow].name)
    }

    private func openSelectedContainer() {
        guard dockerContainers.indices.contains(dockerTable.selectedRow) else { return }
        activateContainer(named: dockerContainers[dockerTable.selectedRow].name)
    }

    @objc private func openShellFromContainerMenu() { containerDoubleClicked() }
}

// MARK: - Outline and table

private final class GroupNode: NSObject {
    let group: PodGroup
    let children: [PodNode]
    init(group: PodGroup) { self.group = group; children = group.pods.map(PodNode.init) }
}

private final class PodNode: NSObject {
    let pod: KubePod
    init(pod: KubePod) { self.pod = pod }
}

extension ContainersPanel: NSOutlineViewDataSource, NSOutlineViewDelegate {
    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let g = item as? GroupNode { return g.children.count }
        return item == nil ? outlineItems.count : 0
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let g = item as? GroupNode { return g.children[index] }
        return outlineItems[index]
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is GroupNode }

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let theme = ChromeTheme.current(for: self)
        if let g = item as? GroupNode {
            return RowView(dot: nil, title: g.group.name, detail: "\(g.children.count)", theme: theme, bold: true)
        }
        guard let p = (item as? PodNode)?.pod else { return nil }
        let colour: NSColor = !p.isRunning ? (p.terminating || p.phase == "Pending" ? UI.dynamic { $0.marigold } : UI.dynamic { $0.poppy })
            : (p.statusText == "Running" && p.readyText.split(separator: "/").first == p.readyText.split(separator: "/").last
               ? UI.dynamic { $0.meadow } : UI.dynamic { $0.marigold })
        let detail = [p.statusText, p.readyText, ageText(since: p.startTime)].filter { !$0.isEmpty }.joined(separator: "  ")
        let row = RowView(dot: colour, title: p.name, detail: detail, theme: theme, bold: false)
        row.toolTip = "\(p.name)\n\(detail)\nDouble-click to open a shell"
        return row
    }
}

extension ContainersPanel: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int { dockerContainers.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let c = dockerContainers[row]
        let v = RowView(dot: UI.dynamic { $0.meadow }, title: c.name, detail: c.status, theme: ChromeTheme.current(for: self), bold: false)
        v.toolTip = "\(c.name)\n\(c.image)\n\(c.status)\nDouble-click to open a shell"
        return v
    }
}

/// A row: status dot, name (middle-truncated) and a secondary detail on the right.
private final class RowView: NSTableCellView {
    init(dot: NSColor?, title: String, detail: String, theme: ChromeTheme, bold: Bool) {
        super.init(frame: .zero)
        let name = NSTextField(labelWithString: title)
        // Pod and container names are identifiers: JetBrains Mono; status and age in muted mono.
        name.font = UI.Font.monoUI(12, bold ? .semibold : .regular)
        name.textColor = theme.text
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let info = NSTextField(labelWithString: detail)
        info.font = UI.Font.monoUI(11)
        info.textColor = theme.mutedText
        info.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        var views: [NSView] = []
        if let dot {
            let d = NSView()
            d.wantsLayer = true
            d.layer?.backgroundColor = dot.cgColor
            d.layer?.cornerRadius = 3.5
            d.translatesAutoresizingMaskIntoConstraints = false
            d.widthAnchor.constraint(equalToConstant: 7).isActive = true
            d.heightAnchor.constraint(equalToConstant: 7).isActive = true
            views.append(d)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        views += [name, spacer, info]
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        textField = name
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// An outline view that reports Return. Plain NSOutlineView: its one column follows the panel's width
/// (names truncate in the middle); OverflowOutlineView would pin the column at its default 100 pt.
final class ReturnOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn?() } else { super.keyDown(with: event) }
    }
}

/// A table view that reports Return.
final class ReturnTableView: NSTableView {
    var onReturn: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn?() } else { super.keyDown(with: event) }
    }
}

/// A menu item that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}
