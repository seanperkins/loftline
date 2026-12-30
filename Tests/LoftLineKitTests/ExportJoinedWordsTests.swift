import CADCore
import CAMCore
import Foundation
import PostCore
import Testing
@testable import LoftLineKit

/// GRBL drops spaces and a mid-line `/` before reading words, so a template line the post editor never saw (a post file) still
/// fails the export when it joins into M01 or G90.1.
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
        for line in ["M0 1", "M0/1", "G90 .1"] {
            var post = BuiltInPosts.genericGRBLInch
            post.id += "-custom-1"
            post.preamble.append(line)
            post = try PostProfile.fromJSON(post.toJSON())
            let r = GCodeExporter.export(project: project, toolpaths: toolpaths, profile: post, jobName: "Sign",
                                         expected: .notChecked(because: "test"))
            #expect(r.hasErrors, "\(line): \(r.issues)")
        }
    }
}
