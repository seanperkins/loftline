import CADCore
import CAMCore
import Foundation
import PostCore
import Testing
@testable import LoftLineKit

/// GRBL drops spaces, a mid-line `/`, real-time characters (`?`, `~`, `!`) and bytes from 0x80 up before reading words, so a
/// template line the post editor never saw (a post file) still fails the export when it joins into M01 or G90.1.
@Suite struct ExportJoinedWordsTests {
    @Test func joinedWordsFailTheExport() throws {
        let url = try #require(SampleProjects.url(for: SampleProjects.sign))
        let project = try LoftLineProject.decode(from: Data(contentsOf: url))
        var results: [UUID: ToolpathResult] = [:]
        for op in project.operations {
            results[op.id] = ToolpathCalculator.calculate(op, project: project, library: ToolLibrary.seeded, designRevision: 0,
                                                          rapidRate: BuiltInPosts.genericGRBLInch.rapidRate)
        }
        let toolpaths = GCodeExporter.toolpaths(scope: .all, operations: project.operations, results: results, groupByTool: false)
        let stops = ["M0 1", "M0/1", "M0?1", "M0~1", "M0!1", "M0(note)\u{0301}1"]
        let others = ["G90 .1", "G90?.1", "(Done!\u{FE0F})", "(\u{26A0}\u{FE0F})"]
        let cases = (stops + others).map { ($0, false) } + stops.map { ($0, true) }
        for (line, inToolChange) in cases {
            var post = BuiltInPosts.genericGRBLInch
            post.id += "-custom-1"
            if inToolChange { post.toolChange = ["M5", line] } else { post.preamble.append(line) }
            post = try PostProfile.fromJSON(post.toJSON())
            let r = GCodeExporter.export(project: project, toolpaths: toolpaths, profile: post, jobName: "Sign",
                                         expected: .notChecked(because: "test"))
            // A post the build or the editor's sample refuses writes no program at all.
            let refused = r.text == nil && r.errorMessage != nil
            #expect(r.hasErrors || refused, "\(line) in tool change \(inToolChange): \(r.issues) \(r.errorMessage ?? "")")
        }
    }
}
