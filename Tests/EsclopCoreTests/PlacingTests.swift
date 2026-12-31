import Foundation
import Testing
@testable import EsclopCore

@Suite struct PlacingTests {
    /// Two files put under one free name at the same moment: one lands, the other is refused.
    /// Looking first and then renaming, as `moveItem` does, loses one of them nearly every time.
    @Test func aNameTakenMeanwhileIsNeverReplaced() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-placing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for round in 0..<200 {
            let target = folder.appendingPathComponent("\(round).png")
            let staged = (0..<2).map { folder.appendingPathComponent(".\(round)-\($0)") }
            for (index, file) in staged.enumerated() { try Data("\(index)".utf8).write(to: file) }
            let free = Occupant(target)
            DispatchQueue.concurrentPerform(iterations: 2) { _ = try? free.replace(with: staged[$0]) }
            let left = staged.filter { FileManager.default.fileExists(atPath: $0.path) }
            try #require(left.count == 1)
            #expect(try Data(contentsOf: target) != Data(contentsOf: left[0]))
        }
    }

    /// A rename that changes only capitals still works.
    @Test func onlyTheCapitalsMayChange() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-placing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.PNG")
        try Data("a".utf8).write(to: file)
        try FileManager.default.moveToFree(file, to: folder.appendingPathComponent("a.png"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["a.png"])
    }
}
