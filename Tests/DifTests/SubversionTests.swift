import XCTest
@testable import DifKit

/// Subversion working copies are managed like Git repositories: Changes (status vs BASE), diff, commit, rollback,
/// update and the log, end to end against a real `file://` repository made with `svnadmin`.
@MainActor
final class SubversionTests: XCTestCase {
    private var root: URL!
    private var repo: URL!
    private var wc: URL!

    override func setUp() async throws {
        try XCTSkipUnless(SVN.isAvailable, "svn is not installed")
        root = LSPURI.canonicalFileURL(FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-svn-\(UUID().uuidString)", isDirectory: true))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        repo = root.appendingPathComponent("repo")
        try tool("svnadmin", ["create", repo.path])
        let seed = root.appendingPathComponent("seed")
        try write("trunk/src/main.go", "package main\n\nfunc main() {\n\tprintln(\"hello\")\n}\n", in: seed)
        try write("trunk/old.txt", "old\n", in: seed)
        try write("trunk/gone.txt", "gone\n", in: seed)
        _ = try await SVN.run(["import", "-q", "-m", "initial import", seed.path, "file://\(repo.path)"], in: root)
        wc = root.appendingPathComponent("workspace/proj")
        try FileManager.default.createDirectory(at: wc.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await SVN.run(["checkout", "-q", "file://\(repo.path)/trunk", wc.path], in: root)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func tool(_ name: String, _ args: [String]) throws {
        let path = (SVN.executable.map { ($0 as NSString).deletingLastPathComponent } ?? "/opt/homebrew/bin") + "/" + name
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
    }

    private func write(_ path: String, _ text: String, in base: URL) throws {
        let url = base.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func testWorkingCopiesBecomeSubversionProjects() async throws {
        let fromSub = await Git.projectRoots(for: wc.appendingPathComponent("src"))
        XCTAssertEqual(fromSub.map { LSPURI.canonicalFileURL($0).path }, [LSPURI.canonicalFileURL(wc).path])
        let fromWorkspace = await Git.projectRoots(for: wc.deletingLastPathComponent())
        XCTAssertEqual(fromWorkspace.map { LSPURI.canonicalFileURL($0).path }, [LSPURI.canonicalFileURL(wc).path])
        let kind = await Git.projectVCS(of: wc)
        XCTAssertEqual(kind, .svn)
        let plain = await Git.plainFolderRoot(in: fromSub)
        XCTAssertNil(plain)
        XCTAssertNil(SVN.workingCopyRoot(containing: root), "walking up from outside a working copy ends at /")
    }

    func testStatusDiffCommitLogRollbackAndUpdate() async throws {
        try write("src/main.go", "package main\n\nfunc main() {\n\tprintln(\"hello, svn\")\n}\n", in: wc)
        try write("newdir/deep/new.go", "package deep\n", in: wc)
        _ = try await SVN.run(["rm", "-q", "old.txt"], in: wc)
        try FileManager.default.removeItem(at: wc.appendingPathComponent("gone.txt"))

        let project = Project(url: wc)
        await project.refreshAndWait()
        XCTAssertEqual(project.vcs, .svn)
        XCTAssertNil(project.errorMessage)
        XCTAssertEqual(project.status.branch, "trunk")
        XCTAssertEqual(project.status.headOID, "r1")
        let kinds = Dictionary(uniqueKeysWithValues: project.changes.map { ($0.path, $0.kind) })
        XCTAssertEqual(kinds["src/main.go"], .modified)
        XCTAssertEqual(kinds["old.txt"], .deleted)
        XCTAssertEqual(kinds["gone.txt"], .deleted)
        XCTAssertEqual(kinds["newdir/deep/new.go"], .untracked)
        project.tab = .groups
        XCTAssertEqual(project.tab, .changes, "AI groups are Git's")
        project.tab = .log
        XCTAssertEqual(project.tab, .log)

        let modified = try XCTUnwrap(project.changes.first { $0.path == "src/main.go" })
        let doc = await DiffLoader.load(project.request(for: modified, ignoreWhitespace: false))
        XCTAssertEqual(doc.leftTitle, "BASE")
        XCTAssertTrue(doc.left.lines.contains("\tprintln(\"hello\")"))
        XCTAssertTrue(doc.right.lines.contains("\tprintln(\"hello, svn\")"))
        XCTAssertEqual(doc.hunks.count, 1)

        let result = try await SVN.commit(message: "second\n\nbody line", changes: project.changes, in: wc)
        XCTAssertEqual(result.revision, "2")
        await project.refreshAndWait()
        XCTAssertTrue(project.changes.isEmpty)

        let commits = try await SVN.log(in: wc, skip: 0, limit: 10)
        XCTAssertEqual(commits.map(\.hash), ["2", "1"])
        XCTAssertEqual(commits.first?.subject, "second")
        XCTAssertEqual(commits.first?.body, "body line")
        let files = try await SVN.commitFiles(revisions: ["2"], in: wc)
        XCTAssertEqual(Set(files.map(\.path)), ["src/main.go", "newdir/deep/new.go", "old.txt", "gone.txt"])
        let fileChange = try XCTUnwrap(files.first { $0.path == "src/main.go" })
        let request = try XCTUnwrap(project.request(for: fileChange, in: [commits[0]], ignoreWhitespace: false))
        let revisionDoc = await DiffLoader.load(request)
        XCTAssertEqual(revisionDoc.leftTitle, "r1")
        XCTAssertEqual(revisionDoc.rightTitle, "r2")

        try write("src/main.go", "edited\n", in: wc)
        await project.refreshAndWait()
        let edited = try XCTUnwrap(project.changes.first)
        let rolled = try await WorkingTree.rollbackSubversion([edited], in: wc)
        XCTAssertNil(rolled.failure)
        XCTAssertEqual(try String(contentsOf: wc.appendingPathComponent("src/main.go"), encoding: .utf8).contains("hello, svn"), true)
        _ = await WorkingTree.undo(rolled.record)
        XCTAssertEqual(try String(contentsOf: wc.appendingPathComponent("src/main.go"), encoding: .utf8), "edited\n")
        try await SVN.revert(["src/main.go"], in: wc)

        let summary = try await SVN.update(in: wc)
        XCTAssertTrue(summary.contains("revision 2"), summary)
        await project.refreshAndWait()
        XCTAssertEqual(project.status.headOID, "r2")
    }

    func testParsersAndMessages() {
        XCTAssertEqual(SVN.parseCommittedRevision("Sending a\nCommitted revision 42.\n"), "42")
        XCTAssertNil(SVN.parseCommittedRevision("nothing"))
        let info = SVN.Info(url: "file:///r/trunk", relativeURL: "^/branches/x", repositoryRoot: "file:///r", revision: "7")
        XCTAssertEqual(info.location, "branches/x")
        XCTAssertEqual(info.repositoryPath, "/branches/x")
        XCTAssertFalse(Project.subversionUnsupportedMessage.isEmpty)
        XCTAssertTrue(ProjectVCS.svn.allows(.log) && !ProjectVCS.svn.allows(.groups) && ProjectVCS.none.allows(.files))
    }
}
