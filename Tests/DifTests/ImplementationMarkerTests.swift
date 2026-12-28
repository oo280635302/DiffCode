import XCTest
@testable import DifKit

final class ImplementationMarkerTests: XCTestCase {
    private let source = [
        "package battle",                                                        // 0
        "",                                                                      // 1
        "// Op is the battle op handler. func (x *Fake) Nope() {}",              // 2
        "type Op interface {",                                                   // 3
        "\tAIOp(rid int64, op int) (code int)",                                  // 4
        "\tfmt.Stringer",                                                        // 5
        "}",                                                                     // 6
        "",                                                                      // 7
        "type Empty interface{}",                                                // 8
        "type Inline interface{ Close() error }",                                // 9
        "",                                                                      // 10
        "type EventKMCatchOnlineBattle struct {",                                // 11
        "\tname string `json:\"func (x) y(\"`",                                   // 12
        "}",                                                                     // 13
        "",                                                                      // 14
        "func (p *EventKMCatchOnlineBattle) AIOp(rid int64, op int) (code int) {", // 15
        "\tf := func() {}",                                                      // 16
        "\treturn 0",                                                            // 17
        "}",                                                                     // 18
        "",                                                                      // 19
        "func NewEventKMCatchBattleElem() *EventKMCatchOnlineBattle { return nil }", // 20
        "func (s Set[T]) Has(v T) bool { return false }",                        // 21
        "type Set[T comparable] map[T]struct{}",                                 // 22
        "type Buf [4]byte",                                                      // 23
        "type Alias = EventKMCatchOnlineBattle",                                 // 24
        "type (",                                                                // 25
        "\tReader interface {",                                                  // 26
        "\t\tRead(p []byte) (int, error)",                                       // 27
        "\t}",                                                                   // 28
        "\tpoint struct {",                                                      // 29
        "\t\tx, y int",                                                          // 30
        "\t}",                                                                   // 31
        "\tID int64",                                                            // 32
        ")",                                                                     // 33
        "/*",                                                                    // 34
        "func (q *Q) Hidden() {}",                                               // 35
        "*/",                                                                    // 36
    ]

    private func find(_ candidates: [GoImplementationCandidate], _ name: String) -> GoImplementationCandidate? {
        candidates.first { $0.name == name }
    }

    func testScannerFindsGoLandDecoratedDeclarations() {
        let c = GoImplementationScanner.candidates(in: source)

        let op = find(c, "Op")
        XCTAssertEqual(op?.kind, .interfaceType)
        XCTAssertEqual(op?.line, 3)
        XCTAssertEqual(op?.column, 5)

        let ifaceMethod = c.first { $0.kind == .interfaceMethod && $0.name == "AIOp" }
        XCTAssertEqual(ifaceMethod?.line, 4)
        XCTAssertEqual(ifaceMethod?.column, 1)
        XCTAssertEqual(ifaceMethod?.container, "Op")
        XCTAssertNil(find(c, "fmt"), "embedded interfaces are not methods")
        XCTAssertNil(find(c, "Stringer"))

        XCTAssertNil(find(c, "Empty"), "interface{} decorates nothing")
        XCTAssertEqual(find(c, "Inline")?.kind, .interfaceType)

        XCTAssertEqual(find(c, "EventKMCatchOnlineBattle")?.kind, .concreteType)
        XCTAssertEqual(find(c, "EventKMCatchOnlineBattle")?.line, 11)

        let method = c.first { $0.kind == .method && $0.name == "AIOp" }
        XCTAssertEqual(method?.line, 15)
        XCTAssertEqual(method?.column, 35)
        XCTAssertEqual(method?.direction, .implements)
        XCTAssertEqual(ifaceMethod?.direction, .implementedBy)

        XCTAssertNil(find(c, "NewEventKMCatchBattleElem"), "plain functions implement nothing")
        XCTAssertEqual(find(c, "Has")?.kind, .method, "generic receivers")
        XCTAssertEqual(find(c, "Set")?.kind, .concreteType, "type parameters are skipped")
        XCTAssertEqual(find(c, "Buf")?.kind, .concreteType, "array types are not type parameters")
        XCTAssertNil(find(c, "Alias"), "aliases have no implementations of their own")

        XCTAssertEqual(find(c, "Reader")?.kind, .interfaceType, "type ( … ) groups")
        XCTAssertEqual(c.first { $0.kind == .interfaceMethod && $0.name == "Read" }?.container, "Reader")
        XCTAssertEqual(find(c, "point")?.kind, .concreteType)
        XCTAssertNil(find(c, "x"), "struct fields inside a group are not specs")
        XCTAssertEqual(find(c, "ID")?.kind, .concreteType)

        XCTAssertNil(find(c, "Nope"), "comments never count")
        XCTAssertNil(find(c, "Hidden"), "block comments never count")
        XCTAssertNil(find(c, "y"), "string literals never count")
        XCTAssertEqual(c.filter { $0.kind == .method }.count, 2)
    }

    func testSignatureSurvivesLineMovesButNotEdits() {
        let before = GoImplementationScanner.candidates(in: source)
        let moved = GoImplementationScanner.candidates(in: ["// new header", ""] + source)
        let edited = GoImplementationScanner.candidates(
            in: source.map { $0.replacingOccurrences(of: "AIOp(rid int64, op int) (code int) {", with: "AIOp(rid int64) (code int) {") })

        let m0 = before.first { $0.kind == .method && $0.name == "AIOp" }!
        let m1 = moved.first { $0.kind == .method && $0.name == "AIOp" }!
        let m2 = edited.first { $0.kind == .method && $0.name == "AIOp" }!
        XCTAssertEqual(m1.line, m0.line + 2)
        XCTAssertEqual(m0.signature, m1.signature)
        XCTAssertNotEqual(m0.signature, m2.signature)
        // Same method name in an interface and on a type never share a cached answer.
        let i0 = before.first { $0.kind == .interfaceMethod && $0.name == "AIOp" }!
        XCTAssertNotEqual(i0.signature, m0.signature)
    }

    func testTargetCountExcludesTheDeclarationItself() {
        let file = LSPURI.canonicalFileURL(URL(fileURLWithPath: "/tmp/battle/op.go"))
        let candidate = GoImplementationScanner.candidates(in: source).first { $0.kind == .method && $0.name == "AIOp" }!
        func loc(_ path: String, _ line: Int) -> LSPLocation {
            LSPLocation(uri: LSPURI.uri(from: URL(fileURLWithPath: path)),
                        range: LSPRange(start: LSPPosition(line: line, character: 1), end: LSPPosition(line: line, character: 5)))
        }
        let count = ViewerModel.implementationTargetCount(
            [loc("/tmp/battle/op.go", 15), loc("/tmp/battle/op.go", 4), loc("/tmp/battle/base.go", 9)],
            excluding: candidate, in: file)
        XCTAssertEqual(count, 2)
    }

    func testTooltipsAreBilingualAndCountAware() {
        func marker(_ kind: GoImplementationCandidate.Kind, _ count: Int) -> ImplementationMarker {
            ImplementationMarker(direction: kind == .method || kind == .concreteType ? .implements : .implementedBy,
                                 kind: kind, line: 0, column: 0, name: "X", count: count, lineText: "")
        }
        XCTAssertFalse(CodeCanvasView.implementationTooltip(for: marker(.method, 1)).isEmpty)
        XCTAssertTrue(CodeCanvasView.implementationTooltip(for: marker(.interfaceMethod, 3)).contains("3"))
        XCTAssertTrue(CodeCanvasView.implementationTooltip(for: marker(.concreteType, 2)).contains("2"))
    }
}
