import Foundation

/// Subversion working copies, driven through the `svn` command line: enough for DiffCode to show and manage a
/// checkout the way it does a Git repository — status as the Changes list, BASE (the pristine copy, offline) against
/// the working copy as the diff, commit, revert, update, and the log with each revision's files.
///
/// Read-only operations never take the working copy lock; only commit, revert and update (all user-initiated) write.
enum SVN {
    struct Failure: Error, LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }
    }

    /// The revision `svn` reads the pristine copy at: what the Changes list compares the working copy with.
    static let baseRevision = "BASE"

    // MARK: - Executable

    /// Where `svn` usually lives; a GUI app does not inherit the shell's PATH, so it is looked for directly.
    static let candidates = ["/opt/homebrew/bin/svn", "/usr/local/bin/svn", "/opt/local/bin/svn", "/usr/bin/svn"]

    static var executable: String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isAvailable: Bool { executable != nil }

    static var missingMessage: String {
        L("The svn command was not found · install it with `brew install subversion`",
          "未找到 svn 命令 · 请先安装：`brew install subversion`")
    }

    // MARK: - Working copies (no svn needed)

    /// True when `url` is the top of a working copy (Subversion 1.7+ keeps one `.svn` there).
    static func isWorkingCopyRoot(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.appendingPathComponent(".svn").path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// The working copy `url` is in, walking up to its `.svn`.
    static func workingCopyRoot(containing url: URL) -> URL? {
        // By path: `deletingLastPathComponent()` of "/" is "/..", which would never stop.
        var path = url.standardizedFileURL.path
        while !path.isEmpty {
            let candidate = URL(fileURLWithPath: path, isDirectory: true)
            if isWorkingCopyRoot(candidate) { return candidate.standardizedFileURL }
            if path == "/" { return nil }
            path = (path as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// Working copies directly inside a plain folder (two levels down at most, hidden folders skipped).
    static func nestedWorkingCopies(in directory: URL, depth: Int = 2) -> [URL] {
        guard depth > 0,
              let children = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var found: [URL] = []
        for child in children.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
            guard (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            if isWorkingCopyRoot(child) {
                found.append(child.standardizedFileURL)
            } else {
                found += nestedWorkingCopies(in: child, depth: depth - 1)
            }
        }
        return found
    }

    // MARK: - Running svn

    /// Runs `svn` (always non-interactive, so a password prompt fails instead of hanging) and returns stdout.
    static func run(_ args: [String], in dir: URL) async throws -> Data {
        guard let executable else { throw Failure(message: missingMessage) }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                // Right after the subcommand: after a `--` it would be taken for a path.
                p.arguments = args.isEmpty ? ["--non-interactive"] : [args[0], "--non-interactive"] + args.dropFirst()
                p.currentDirectoryURL = dir
                var environment = ProcessInfo.processInfo.environment
                environment["LC_ALL"] = "en_US.UTF-8"
                environment["LANG"] = "en_US.UTF-8"
                p.environment = environment
                p.standardInput = FileHandle.nullDevice
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                do { try p.run() } catch { cont.resume(throwing: error); return }
                final class Box: @unchecked Sendable { var data = Data() }
                let errBox = Box()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errBox.data = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                if p.terminationStatus == 0 {
                    cont.resume(returning: data)
                } else {
                    let message = String(decoding: errBox.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    cont.resume(throwing: Failure(message: message.isEmpty ? "svn exited with \(p.terminationStatus)" : message))
                }
            }
        }
    }

    static func runString(_ args: [String], in dir: URL) async throws -> String {
        String(decoding: try await run(args, in: dir), as: UTF8.self)
    }

    // MARK: - Info

    struct Info: Equatable, Sendable {
        /// The working copy's URL, e.g. `https://svn.example.com/repo/trunk`.
        var url: String
        /// Relative to the repository root, e.g. `^/trunk`.
        var relativeURL: String
        var repositoryRoot: String
        var revision: String

        /// What stands for a branch: `trunk`, `branches/x`.
        var location: String {
            var path = relativeURL
            if path.hasPrefix("^/") { path.removeFirst(2) } else if path.hasPrefix("^") { path.removeFirst() }
            return path.isEmpty ? "/" : path
        }

        /// The working copy's path in the repository, as `svn log -v` names paths: `/trunk`.
        var repositoryPath: String {
            var path = relativeURL
            if path.hasPrefix("^") { path.removeFirst() }
            if !path.hasPrefix("/") { path = "/" + path }
            return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
    }

    private final class InfoCache: @unchecked Sendable {
        private let lock = NSLock()
        private var byRoot: [String: Info] = [:]

        func value(for key: String) -> Info? {
            lock.lock()
            defer { lock.unlock() }
            return byRoot[key]
        }

        func store(_ info: Info, for key: String) {
            lock.lock()
            byRoot[key] = info
            lock.unlock()
        }
    }
    private static let infoCache = InfoCache()

    /// `svn info` of the working copy root (cached; the revision is refreshed with `refresh: true`).
    static func info(of root: URL, refresh: Bool = false) async -> Info? {
        let key = root.standardizedFileURL.path
        if !refresh, let hit = infoCache.value(for: key) { return hit }
        guard let data = try? await run(["info", "--xml", "--depth", "empty", "."], in: root),
              let info = parseInfo(data) else { return nil }
        infoCache.store(info, for: key)
        return info
    }

    static func parseInfo(_ data: Data) -> Info? {
        let tree = XMLTree.parse(data)
        guard let entry = tree?.first("entry") else { return nil }
        let url = entry.first("url")?.text ?? ""
        let root = entry.first("repository")?.first("root")?.text ?? ""
        var relative = entry.first("relative-url")?.text ?? ""
        if relative.isEmpty, url.hasPrefix(root) { relative = "^" + url.dropFirst(root.count) }
        guard !url.isEmpty else { return nil }
        return Info(url: url, relativeURL: relative, repositoryRoot: root, revision: entry.attributes["revision"] ?? "")
    }

    // MARK: - Status

    /// The working copy's status as a `RepoStatus`: the branch is the location (`trunk`), the head is `r<revision>`.
    static func status(in root: URL) async throws -> RepoStatus {
        async let infoResult = info(of: root, refresh: true)
        let data = try await run(["status", "--xml", "--ignore-externals"], in: root)
        var status = RepoStatus()
        status.changes = parseStatus(data, root: root)
        if let info = await infoResult {
            status.branch = info.location
            status.headOID = info.revision.isEmpty ? nil : "r\(info.revision)"
        }
        return status
    }

    /// Unversioned files listed at most per unversioned folder (`svn status` names the folder only).
    static let unversionedFolderFileLimit = 5000

    static func parseStatus(_ data: Data, root: URL) -> [FileChange] {
        guard let tree = XMLTree.parse(data) else { return [] }
        let fm = FileManager.default
        struct Raw { var path: String; var item: String; var props: String; var treeConflict: Bool }
        var raws: [Raw] = []
        for target in tree.all("target") {
            for entry in target.all("entry") {
                guard var path = entry.attributes["path"], let wc = entry.first("wc-status") else { continue }
                if path.hasPrefix("./") { path.removeFirst(2) }
                if path == "." || path.isEmpty { continue }
                raws.append(Raw(path: path, item: wc.attributes["item"] ?? "normal",
                                props: wc.attributes["props"] ?? "none",
                                treeConflict: wc.attributes["tree-conflicted"] == "true"))
            }
        }
        let allPaths = raws.map(\.path)
        var changes: [FileChange] = []
        for raw in raws {
            let url = root.appendingPathComponent(raw.path)
            var isDirectory: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            let kind: FileChange.Kind?
            if raw.treeConflict || raw.item == "conflicted" || raw.props == "conflicted" || raw.item == "obstructed" {
                kind = .conflicted
            } else {
                switch raw.item {
                case "modified", "replaced", "merged": kind = .modified
                case "added": kind = .added
                case "deleted", "missing": kind = .deleted
                case "unversioned": kind = .untracked
                case "normal": kind = raw.props == "modified" ? .modified : nil
                default: kind = nil // ignored, external, incomplete, none
                }
            }
            guard let kind else { continue }
            if exists, isDirectory.boolValue {
                // A folder: its files are what the list shows. Unversioned folders are named alone by svn.
                if kind == .untracked {
                    changes += unversionedFiles(in: url, root: root)
                }
                continue
            }
            // A deleted folder is listed with its files; the files are enough.
            if kind == .deleted, allPaths.contains(where: { $0.hasPrefix(raw.path + "/") }) { continue }
            changes.append(FileChange(path: raw.path, oldPath: nil, kind: kind))
        }
        var seen = Set<String>()
        changes = changes.filter { seen.insert($0.path).inserted }
        changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return changes
    }

    private static func unversionedFiles(in folder: URL, root: URL) -> [FileChange] {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsPackageDescendants]) else { return [] }
        let prefix = root.standardizedFileURL.path.hasSuffix("/") ? root.standardizedFileURL.path : root.standardizedFileURL.path + "/"
        var files: [FileChange] = []
        while let url = enumerator.nextObject() as? URL {
            if url.lastPathComponent == ".svn" || url.lastPathComponent == ".git" { enumerator.skipDescendants(); continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            files.append(FileChange(path: String(path.dropFirst(prefix.count)), oldPath: nil, kind: .untracked))
            if files.count >= unversionedFolderFileLimit { break }
        }
        return files
    }

    // MARK: - Contents

    /// The file at `rev`: `BASE` reads the pristine copy (offline); a revision number reads the repository at it.
    static func blob(rev: String, path: String, in root: URL) async -> Data? {
        if rev == baseRevision || rev == "HEAD" {
            return try? await run(["cat", "--", "\(path)@BASE"], in: root)
        }
        guard Int(rev) != nil, let info = await info(of: root) else { return nil }
        let escaped = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return try? await run(["cat", "--", "\(info.url)/\(escaped)@\(rev)"], in: root)
    }

    // MARK: - Commit

    struct CommitResult: Equatable, Sendable {
        var revision: String
        var fileCount: Int
    }

    /// Commits whole files: unversioned ones are added first (with any unversioned folders above them), and files
    /// gone from disk are scheduled for deletion. `--depth empty` keeps a folder that is committed because a new file
    /// is in it from taking anything else along.
    static func commit(message: String, changes: [FileChange], in root: URL) async throws -> CommitResult {
        guard !changes.isEmpty else { throw Failure(message: L("Tick the files to commit", "先勾选要提交的文件")) }
        let untracked = changes.filter { $0.kind == .untracked }.map(\.path)
        let deleted = changes.filter { $0.kind == .deleted }.map(\.path)
        if !untracked.isEmpty {
            _ = try await run(["add", "--parents", "--depth", "empty", "--"] + untracked.map { $0 + "@" }, in: root)
        }
        if !deleted.isEmpty {
            _ = try await run(["delete", "--force", "--"] + deleted.map { $0 + "@" }, in: root)
        }
        // Folders added above the new files go in too, or svn refuses their files.
        var targets = changes.map(\.path)
        let newFiles = changes.filter { $0.kind == .untracked || $0.kind == .added }.map(\.path)
        if !newFiles.isEmpty, let data = try? await run(["status", "--xml"], in: root), let tree = XMLTree.parse(data) {
            var addedFolders = Set<String>()
            for entry in tree.all("entry") {
                guard var path = entry.attributes["path"], entry.first("wc-status")?.attributes["item"] == "added" else { continue }
                if path.hasPrefix("./") { path.removeFirst(2) }
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDirectory),
                   isDirectory.boolValue { addedFolders.insert(path) }
            }
            let needed = addedFolders.filter { folder in newFiles.contains { $0.hasPrefix(folder + "/") } }
            targets += needed.sorted()
        }
        let output = try await runString(
            ["commit", "--depth", "empty", "--encoding", "UTF-8", "-m", message, "--"] + targets.map { $0 + "@" }, in: root)
        return CommitResult(revision: parseCommittedRevision(output) ?? "", fileCount: changes.count)
    }

    static func parseCommittedRevision(_ output: String) -> String? {
        guard let range = output.range(of: "Committed revision ") else { return nil }
        let digits = output[range.upperBound...].prefix { $0.isNumber }
        return digits.isEmpty ? nil : String(digits)
    }

    // MARK: - Revert / update

    static func revert(_ paths: [String], in root: URL) async throws {
        guard !paths.isEmpty else { return }
        _ = try await run(["revert", "--depth", "empty", "--"] + paths.map { $0 + "@" }, in: root)
    }

    /// `svn update`; conflicts are left for the Changes list (`--accept postpone`). Returns svn's last line.
    static func update(in root: URL) async throws -> String {
        let output = try await runString(["update", "--accept", "postpone"], in: root)
        return output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    }

    // MARK: - Log

    /// Revisions newest first, as `Commit`s: the hash is the revision number, the parent the one before it.
    /// The history of the working copy's location up to the server's HEAD (a plain `svn log` in a working copy stops at
    /// the root's BASE, which a commit does not move: what was just committed would be missing).
    static func log(in root: URL, skip: Int, limit: Int, query: String = "") async throws -> [Commit] {
        guard let info = await info(of: root) else { throw Failure(message: L("Not a Subversion working copy", "不是 SVN 工作副本")) }
        var args = ["log", "--xml", "-r", "HEAD:1", "--limit", String(skip + limit)]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { args += ["--search", trimmed] }
        args += ["--", info.url]
        let data = try await run(args, in: root)
        return Array(parseLog(data).map(\.commit).dropFirst(skip))
    }

    struct ChangedPath: Equatable, Sendable {
        var path: String
        var action: String
        var kind: String
        var copyFromPath: String?
    }

    static func parseLog(_ data: Data) -> [(commit: Commit, paths: [ChangedPath])] {
        guard let tree = XMLTree.parse(data) else { return [] }
        var result: [(Commit, [ChangedPath])] = []
        for entry in tree.all("logentry") {
            guard let rev = entry.attributes["revision"], let number = Int(rev) else { continue }
            let message = entry.first("msg")?.text ?? ""
            let lines = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let subject = lines.first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            let body = lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            var commit = Commit(hash: rev, parents: number > 1 ? [String(number - 1)] : [],
                                author: entry.first("author")?.text ?? "", email: "",
                                date: parseDate(entry.first("date")?.text ?? ""), refs: [],
                                subject: subject.isEmpty ? L("(no message)", "（无提交说明）") : subject)
            commit.body = body
            let paths = (entry.first("paths")?.all("path") ?? []).map {
                ChangedPath(path: $0.text, action: $0.attributes["action"] ?? "M", kind: $0.attributes["kind"] ?? "",
                            copyFromPath: $0.attributes["copyfrom-path"])
            }
            result.append((commit, paths))
        }
        return result
    }

    static func parseDate(_ text: String) -> Date {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text) ?? Date(timeIntervalSince1970: 0)
    }

    /// The files the given revisions changed inside this working copy's part of the repository, relative to its root.
    static func commitFiles(revisions: [String], in root: URL) async throws -> [FileChange] {
        guard let info = await info(of: root) else { throw Failure(message: L("Not a Subversion working copy", "不是 SVN 工作副本")) }
        let sorted = revisions.compactMap(Int.init).sorted()
        guard let oldest = sorted.first, let newest = sorted.last else { return [] }
        let data = try await run(["log", "--xml", "-v", "-r", "\(oldest):\(newest)", info.repositoryRoot], in: root)
        let wanted = Set(sorted.map(String.init))
        let prefix = info.repositoryPath == "/" ? "/" : info.repositoryPath + "/"
        func relative(_ path: String) -> String? {
            guard path.hasPrefix(prefix) else { return nil }
            let rel = String(path.dropFirst(prefix.count))
            return rel.isEmpty ? nil : rel
        }
        var byPath: [String: FileChange] = [:]
        var order: [String] = []
        for (commit, paths) in parseLog(data) where wanted.contains(commit.hash) {
            for changed in paths where changed.kind != "dir" {
                guard let rel = relative(changed.path) else { continue }
                var kind: FileChange.Kind
                switch changed.action {
                case "A": kind = .added
                case "D": kind = .deleted
                default: kind = .modified
                }
                let oldPath = changed.copyFromPath.flatMap(relative)
                if kind == .added, oldPath != nil { kind = .renamed }
                if let previous = byPath[rel] {
                    // Across several revisions: added then edited is still added; anything then deleted is deleted.
                    if previous.kind == .added, kind == .modified { kind = .added }
                    if previous.kind == .added, kind == .deleted { byPath.removeValue(forKey: rel); continue }
                } else {
                    order.append(rel)
                }
                byPath[rel] = FileChange(path: rel, oldPath: kind == .renamed ? oldPath : nil, kind: kind)
            }
        }
        return order.compactMap { byPath[$0] }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

// MARK: - Contents by repository kind

/// Reads a file at a revision from whatever the project is: a Subversion working copy (its root holds `.svn` and
/// no `.git`) through `svn cat`, otherwise git. `HEAD` in a working copy means its BASE.
enum RepositoryContent {
    static func isSubversion(_ root: URL) -> Bool {
        SVN.isWorkingCopyRoot(root) && !FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path)
    }

    static func blob(rev: String, path: String, in root: URL) async -> Data? {
        if isSubversion(root) { return await SVN.blob(rev: rev, path: path, in: root) }
        return await Git.blob(rev: rev, path: path, in: root)
    }

    /// How a revision is named in a diff's title: `r42` in Subversion, the short hash in git.
    static func title(_ rev: String, in root: URL) -> String {
        isSubversion(root) ? (Int(rev) != nil ? "r\(rev)" : rev) : String(rev.prefix(7))
    }
}

// MARK: - A small XML tree (svn's --xml output)

struct XMLTree {
    var name: String
    var attributes: [String: String]
    var text: String
    var children: [XMLTree]

    func first(_ name: String) -> XMLTree? {
        for child in children {
            if child.name == name { return child }
            if let found = child.first(name) { return found }
        }
        return nil
    }

    func all(_ name: String) -> [XMLTree] {
        var found: [XMLTree] = []
        for child in children {
            if child.name == name { found.append(child) } else { found += child.all(name) }
        }
        return found
    }

    static func parse(_ data: Data) -> XMLTree? {
        let builder = Builder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        guard parser.parse() else { return nil }
        return builder.stack.first
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var stack: [XMLTree] = [XMLTree(name: "#document", attributes: [:], text: "", children: [])]

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            stack.append(XMLTree(name: elementName, attributes: attributeDict, text: "", children: []))
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            guard stack.count > 1 else { return }
            let done = stack.removeLast()
            stack[stack.count - 1].children.append(done)
        }
    }
}
