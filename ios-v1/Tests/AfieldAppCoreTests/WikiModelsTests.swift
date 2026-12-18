import Foundation
import Testing
@testable import AfieldAppCore

@Suite struct WikiModelsTests {
    @Test func linkParserMatchesTheConnectorContract() {
        let text = [
            "[[Beta|shown alias]] [[Gamma#Heading]]",
            "[[./Alpha.md]] [[alpha]] [[Base\\Path\\Note.md]]",
            "inline `[[CodeSpan]]` text ``x `[[InnerTick]]` y`` [[AfterSpan]]",
            "```",
            "[[Fenced]]",
            "```",
            "~~~",
            "[[TildeFenced]]",
            "~~~",
            "[[StillHere]]",
            "[[\u{0301}X]]",
            "`\u{0301}tick`",
        ].joined(separator: "\n")
        let refs = WikiLinkParser.targets(in: text)
        #expect(refs.map(\.raw) == [
            "Beta",
            "Gamma",
            "./Alpha.md",
            "Base\\Path\\Note.md",
            "AfterSpan",
            "StillHere",
        ])
        #expect(refs.map(\.normalized) == [
            "beta",
            "gamma",
            "alpha",
            "base/path/note",
            "afterspan",
            "stillhere",
        ])
        #expect(WikiLinkParser.targets(in: "[[\u{0301}X]]").isEmpty)
    }

    @Test func graphBuilderResolvesPathsTitlesBacklinksAndHub() {
        let notes = [
            WikiNoteSummary(path: "A.md", title: "A", modified: Date(timeIntervalSince1970: 100), size: 10),
            WikiNoteSummary(path: "Folder/B.md", title: "B", modified: Date(timeIntervalSince1970: 200), size: 20),
            WikiNoteSummary(path: "Folder/C.md", title: "C", modified: Date(timeIntervalSince1970: 300), size: 30),
        ]
        let links: [String: [String]] = [
            "A.md": ["B", "Folder/C", "Missing", "A", "a.md"],
            "Folder/B.md": ["A", "Folder/C"],
            "Folder/C.md": ["A", "B"],
        ]
        let graph = WikiGraphBuilder.build(notes: notes, links: links, truncated: true)
        #expect(graph.nodes.map(\.path) == ["A.md", "Folder/B.md", "Folder/C.md"])
        #expect(graph.nodes.map(\.topic) == ["", "Folder", "Folder"])
        #expect(graph.nodes.map(\.outbound) == [[1, 2], [0, 2], [0, 1]])
        #expect(graph.nodes.map(\.inbound) == [[1, 2], [0, 2], [0, 1]])
        #expect(graph.nodes.map(\.degree) == [2, 2, 2])
        #expect(graph.edges.map(\.id) == ["0-1", "0-2", "1-2"])
        #expect(graph.topics == ["", "Folder"])
        #expect(graph.hub == 0)
        #expect(graph.truncated)
        #expect(graph.inboundNodes(for: "Folder/C.md").map(\.path) == ["A.md", "Folder/B.md"])
        #expect(graph.inboundNodes(for: "Missing.md").isEmpty)
        #expect(graph.backlinks[0] == [1, 2])
    }

    @Test func treeIncludesEmptyFoldersAndAggregatesCounts() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let t3 = Date(timeIntervalSince1970: 300)
        let notes = [
            WikiNoteSummary(path: "A.md", title: "A", modified: t1, size: 1),
            WikiNoteSummary(path: "Folder/B.md", title: "B", modified: t2, size: 2),
            WikiNoteSummary(path: "Folder/Deep/C.md", title: "C", modified: t3, size: 3),
        ]
        let nodes = WikiTree.nodes(
            notes: notes,
            base: "",
            sort: .nameAscending,
            directories: ["Empty"]
        )
        #expect(nodes.map(\.path) == ["Empty", "Folder"])
        let empty = nodes[0]
        #expect(empty.notes.isEmpty)
        #expect(empty.children.isEmpty)
        #expect(empty.noteCount == 0)
        #expect(empty.folderCount == 0)
        let folder = nodes[1]
        #expect(folder.notes.map(\.path) == ["Folder/B.md"])
        #expect(folder.children.map(\.path) == ["Folder/Deep"])
        #expect(folder.noteCount == 2)
        #expect(folder.folderCount == 1)
        #expect(folder.latestModified == t3)

        let newest = WikiTree.nodes(
            notes: notes,
            base: "",
            sort: .modifiedNewest,
            directories: ["Empty"]
        )
        #expect(newest.map(\.path) == ["Folder", "Empty"])
    }
}
