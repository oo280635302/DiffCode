import XCTest
@testable import DifKit

/// Any folder can be a project: a repository gets the Git tools, a plain folder gets files, editor, search,
/// terminal and agents, and nothing in it runs Git (or writes to it).
@MainActor
final class PlainFolderProjectTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = LSPURI.canonicalFileURL(FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-plain-\(UUID().uuidString)", isDirectory: true))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String, in base: URL? = nil) throws {
        let url = (base ?? root).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func git(_ args: [String], in dir: URL) async throws {
        _ = try await Git.run(args, in: dir)
    }

    private func makePlainFolder() throws -> URL {
        let folder = root.appendingPathComponent("plain", isDirectory: true)
        try write("src/main.go", "package main // hello needle\n", in: folder)
        try write("build/out.txt", "needle in build\n", in: folder)
        try write("notes.md", "a needle here\n", in: folder)
        try write(".gitignore", "build/\n", in: folder)
        return folder
    }

    private func listing(_ folder: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
    }

    func testProjectRootsTakeAnyFolder() async throws {
        let plain = try makePlainFolder()
        let roots = await Git.projectRoots(for: plain)
        XCTAssertEqual(roots.map(\.standardizedFileURL.path), [plain.standardizedFileURL.path])
        let plainRoot = await Git.plainFolderRoot(in: roots)
        XCTAssertNotNil(plainRoot)

        // A folder holding repositories still stands for those repositories, as before.
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let repo = workspace.appendingPathComponent("app", isDirectory: true)
        try write("README.md", "x\n", in: repo)
        try await git(["init", "-q"], in: repo)
        let workspaceRoots = await Git.projectRoots(for: workspace)
        XCTAssertEqual(workspaceRoots.map { LSPURI.canonicalFileURL($0).path }, [LSPURI.canonicalFileURL(repo).path])
        let workspacePlainRoot = await Git.plainFolderRoot(in: workspaceRoots)
        XCTAssertNil(workspacePlainRoot)
    }

    func testPlainFolderListingHonoursGitignoreAndWritesNothing() async throws {
        let plain = try makePlainFolder()
        let before = try listing(plain)

        let files = Set(await Git.listFiles(in: plain))
        XCTAssertEqual(files, [".gitignore", "notes.md", "src/main.go"])
        let all = Set(await Git.listFiles(in: plain, includeIgnored: true))
        XCTAssertTrue(all.contains("build/out.txt"), "the tree shows ignored files too, as in a repository")

        let state = HitCollector()
        try await Git.grep("needle", options: GrepOptions(), in: plain, limit: 100) { state.add($0) }
        XCTAssertEqual(Set(state.hits.map(\.path)), ["notes.md", "src/main.go"])

        XCTAssertEqual(try listing(plain), before, "nothing is written in the folder (no .git, no index)")
    }

    func testPlainFolderProjectHasOnlyFilesAndTurnsIntoRepositoryOnGitInit() async throws {
        let plain = try makePlainFolder()
        let project = Project(url: plain)
        await project.refreshAndWait()
        XCTAssertFalse(project.isGitRepository)
        XCTAssertNil(project.errorMessage, "no git error for a plain folder")
        XCTAssertEqual(project.tab, .files)
        XCTAssertTrue(project.changes.isEmpty)
        project.tab = .log
        XCTAssertEqual(project.tab, .files, "Changes / Groups / Log need a repository")

        try await git(["init", "-q"], in: plain)
        await project.refreshAndWait()
        XCTAssertTrue(project.isGitRepository)
        XCTAssertFalse(project.changes.isEmpty, "untracked files show up once it is a repository")
        project.tab = .changes
        XCTAssertEqual(project.tab, .changes)
    }

    func testCanonicalCommonDirKeyTerminatesForBridgedNSURLOutsideGit() async throws {
        let plain = try makePlainFolder()
        // `NSOpenPanel` and drag-and-drop deliver bridged `NSURL`s whose `deletingLastPathComponent()`
        // at "/" yields "/.."; walking ancestors on a non-Git folder must still terminate cleanly.
        let bridgedPlain = NSURL(fileURLWithPath: plain.path, isDirectory: true) as URL
        let plainKey = Git.canonicalCommonDirKey(for: bridgedPlain)
        XCTAssertEqual(plainKey, plain.standardizedFileURL.resolvingSymlinksInPath().path)

        let bridgedRoot = NSURL(fileURLWithPath: "/", isDirectory: true) as URL
        XCTAssertEqual(Git.canonicalCommonDirKey(for: bridgedRoot), "/")

        // Inside a Git repository (and its nested subdirectories), a bridged NSURL still resolves to `.git`.
        try await git(["init", "-q"], in: plain)
        let nested = plain.appendingPathComponent("src", isDirectory: true)
        let bridgedNested = NSURL(fileURLWithPath: nested.path, isDirectory: true) as URL
        let expectedGitDir = plain.appendingPathComponent(".git").standardizedFileURL.resolvingSymlinksInPath().path
        XCTAssertEqual(Git.canonicalCommonDirKey(for: bridgedNested), expectedGitDir)
    }
}

private final class HitCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [GrepHit] = []
    var hits: [GrepHit] { lock.lock(); defer { lock.unlock() }; return collected }
    func add(_ new: [GrepHit]) { lock.lock(); collected += new; lock.unlock() }
}
