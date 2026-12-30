import CADCore
import CAMCore
import Foundation
import PostCore
import Testing
@testable import LoftLineKit

/// GRBL drops spaces, a mid-line `/` and its real-time characters (`?`, `~`, `!`) before reading words, so a template line the
/// post editor never saw (a post file) still fails the export when it joins into M01 or G90.1.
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
        let lines = ["M0 1", "M0/1", "G90 .1", "M0?1", "M0~1", "M0!1", "G90?.1"]
        for (line, inToolChange) in lines.map({ ($0, false) }) + lines.filter({ $0.hasPrefix("M0") }).map({ ($0, true) }) {
            var post = BuiltInPosts.genericGRBLInch
            post.id += "-custom-1"
            if inToolChange { post.toolChange = ["M5", line] } else { post.preamble.append(line) }
            post = try PostProfile.fromJSON(post.toJSON())
            let r = GCodeExporter.export(project: project, toolpaths: toolpaths, profile: post, jobName: "Sign",
                                         expected: .notChecked(because: "test"))
            // A stop the editor's sample does not find refuses the program outright: no text to write.
            let refused = r.text == nil && r.errorMessage?.contains("two-tool sample") == true
            #expect(r.hasErrors || refused, "\(line) in tool change \(inToolChange): \(r.issues) \(r.errorMessage ?? "")")
        }
    }
}
