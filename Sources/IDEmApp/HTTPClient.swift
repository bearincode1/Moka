import AppKit
import IDEmCore

/// PhpStorm-compatible HTTP Client: `.http` / `.rest` files with requests separated by `###`,
/// `{{variables}}` from `http-client.env.json` (+ `http-client.private.env.json`) and `@name = value` declarations.
struct HTTPRequestSpec: Equatable {
    var method: String
    var url: String
    var headers: [(String, String)]
    var body: String?
    var name: String?

    static func == (a: HTTPRequestSpec, b: HTTPRequestSpec) -> Bool {
        a.method == b.method && a.url == b.url && a.body == b.body && a.name == b.name
            && a.headers.map { $0.0 + ":" + $0.1 } == b.headers.map { $0.0 + ":" + $0.1 }
    }
}

enum HTTPFile {
    static let methods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    /// Parses the request block containing `offset`.
    static func request(in text: String, at offset: Int, variables: [String: String]) -> HTTPRequestSpec? {
        let ns = text as NSString
        var vars = variables
        // File-level `@var = value`
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("@"), let eq = t.firstIndex(of: "=") {
                let k = t[t.index(after: t.startIndex)..<eq].trimmingCharacters(in: .whitespaces)
                vars[k] = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        // Find block boundaries (### separators).
        let before = ns.substring(to: min(offset, ns.length))
        let after = ns.substring(from: min(offset, ns.length))
        let startIdx = before.range(of: "\n###", options: .backwards).map { before.distance(from: before.startIndex, to: $0.upperBound) } ?? 0
        var block = (before as NSString).substring(from: min(startIdx, (before as NSString).length))
        if let end = after.range(of: "\n###") { block += after[..<end.lowerBound] } else { block += after }
        var lines = block.components(separatedBy: "\n")
        var name: String?
        if let first = lines.first, first.hasPrefix("###") || startIdx > 0 {
            let n = first.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces))
            if !n.isEmpty && !methods.contains(where: { n.hasPrefix($0 + " ") }) { name = n }
            if !methods.contains(where: { first.trimmingCharacters(in: .whitespaces).hasPrefix($0 + " ") }) { lines.removeFirst() }
        }
        // Skip comments / blanks / variable lines until the request line.
        while let l = lines.first, l.trimmingCharacters(in: .whitespaces).isEmpty || l.hasPrefix("#") || l.hasPrefix("//") || l.hasPrefix("@") {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("# @name ") { name = String(t.dropFirst(8)) }
            lines.removeFirst()
        }
        guard let requestLine = lines.first else { return nil }
        lines.removeFirst()
        var parts = substitute(requestLine, vars).split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if let last = parts.last, last.hasPrefix("HTTP/") { parts.removeLast() }
        guard !parts.isEmpty else { return nil }
        var method = "GET", url = parts.joined(separator: " ")
        if methods.contains(parts[0].uppercased()), parts.count >= 2 { method = parts[0].uppercased(); url = parts[1...].joined(separator: " ") }
        // Continuation lines of the URL (query params on following lines starting with ? or &)
        while let l = lines.first, let c = l.trimmingCharacters(in: .whitespaces).first, c == "?" || c == "&" {
            url += substitute(l.trimmingCharacters(in: .whitespaces), vars)
            lines.removeFirst()
        }
        var headers: [(String, String)] = []
        while let l = lines.first, !l.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
            if l.hasPrefix("#") || l.hasPrefix("//") { continue }
            guard let colon = l.firstIndex(of: ":") else { continue }
            headers.append((String(l[..<colon]).trimmingCharacters(in: .whitespaces),
                            substitute(String(l[l.index(after: colon)...]).trimmingCharacters(in: .whitespaces), vars)))
        }
        if !lines.isEmpty { lines.removeFirst() }
        // Response handler blocks `> {% ... %}` and redirects `>> file` are ignored.
        let bodyLines = lines.prefix { !$0.hasPrefix("> {%") && !$0.hasPrefix(">> ") }
        let body = substitute(bodyLines.joined(separator: "\n"), vars).trimmingCharacters(in: .whitespacesAndNewlines)
        return HTTPRequestSpec(method: method, url: url.trimmingCharacters(in: .whitespaces), headers: headers,
                               body: body.isEmpty ? nil : body, name: name)
    }

    static func substitute(_ s: String, _ vars: [String: String]) -> String {
        guard s.contains("{{") else { return s }
        var out = s
        for (k, v) in vars { out = out.replacingOccurrences(of: "{{\(k)}}", with: v).replacingOccurrences(of: "{{ \(k) }}", with: v) }
        out = out.replacingOccurrences(of: "{{$uuid}}", with: UUID().uuidString.lowercased())
        out = out.replacingOccurrences(of: "{{$timestamp}}", with: String(Int(Date().timeIntervalSince1970)))
        out = out.replacingOccurrences(of: "{{$randomInt}}", with: String(Int.random(in: 0..<1000)))
        return out
    }

    /// Environments from http-client.env.json (+ private), searched from the file's folder up to the root.
    static func environments(near path: String, root: String) -> [String: [String: String]] {
        var dir = (path as NSString).deletingLastPathComponent
        var result: [String: [String: String]] = [:]
        while true {
            for f in ["http-client.env.json", "http-client.private.env.json"] {
                if let d = FileManager.default.contents(atPath: dir + "/" + f),
                   let json = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] {
                    for (env, vals) in json {
                        for (k, v) in vals { result[env, default: [:]][k] = "\(v)" }
                    }
                }
            }
            if dir == root || dir == "/" || dir.isEmpty || !result.isEmpty { break }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return result
    }
}

extension ProjectWindowController {
    @objc func runHTTPRequest(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let envs = HTTPFile.environments(near: doc.path, root: current.path)
        let envName = UserDefaults.standard.string(forKey: "IDEmHTTPEnv:\(project.id)") ?? envs.keys.sorted().first
        if envs.count > 1, sender is NSMenuItem || envName == nil {
            // let the user pick the environment once; remembered per project
        }
        let vars = envName.flatMap { envs[$0] } ?? [:]
        guard let spec = HTTPFile.request(in: doc.text, at: doc.editor.selectedRange.location, variables: vars),
              let url = URL(string: spec.url) else {
            statusBar.progress.stringValue = "No HTTP request at cursor"
            NSSound.beep()
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = spec.method
        for (k, v) in spec.headers { req.addValue(v, forHTTPHeaderField: k) }
        req.httpBody = spec.body?.data(using: .utf8)
        statusBar.progress.stringValue = "\(spec.method) \(spec.url)…"
        statusBar.setBusy(true)
        let started = Date()
        Task {
            let resultText: String
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                let http = response as? HTTPURLResponse
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                var out = "\(spec.method) \(spec.url)\n\nHTTP \(http?.statusCode ?? 0) \(HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 0))  ·  \(ms) ms  ·  \(data.count) bytes\(envName.map { "  ·  env: \($0)" } ?? "")\n"
                for (k, v) in (http?.allHeaderFields ?? [:]).sorted(by: { "\($0.key)" < "\($1.key)" }) { out += "\(k): \(v)\n" }
                out += "\n"
                if let obj = try? JSONSerialization.jsonObject(with: data),
                   let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                    out += String(decoding: pretty, as: UTF8.self)
                } else {
                    out += String(decoding: data.prefix(2_000_000), as: UTF8.self)
                }
                resultText = out
            } catch {
                resultText = "\(spec.method) \(spec.url)\n\n✕ \(error.localizedDescription)"
            }
            statusBar.setBusy(false)
            statusBar.progress.stringValue = ""
            showHTTPResponse(resultText, title: spec.name ?? "\(spec.method) \(url.path)")
        }
    }

    @objc func selectHTTPEnvironment(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        let envs = HTTPFile.environments(near: doc.path, root: current.path)
        palette.showList(over: window, title: "HTTP Client environment", items: envs.keys.sorted().map { name in
            PaletteItem(title: name, subtitle: envs[name]!.keys.sorted().joined(separator: ", "), icon: "globe") { [weak self] in
                guard let self else { return }
                UserDefaults.standard.set(name, forKey: "IDEmHTTPEnv:\(self.project.id)")
                self.statusBar.progress.stringValue = "HTTP env: \(name)"
            }
        })
    }

    func showHTTPResponse(_ text: String, title: String) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "Response — \(title)"
        w.isReleasedWhenClosed = false
        let scroll = NSTextView.scrollableTextView()
        let tv = scroll.documentView as! NSTextView
        tv.isEditable = false
        tv.font = AppEnvironment.shared.editorFont
        tv.string = text
        tv.textContainerInset = NSSize(width: 8, height: 8)
        w.contentView = scroll
        if let parent = window {
            w.setFrameOrigin(NSPoint(x: parent.frame.maxX - 780, y: parent.frame.maxY - 660))
        }
        w.makeKeyAndOrderFront(nil)
        httpWindows.append(w)
        if httpWindows.count > 6 { httpWindows.removeFirst().close() }
    }
}
