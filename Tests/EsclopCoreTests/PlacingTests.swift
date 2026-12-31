// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import EsclopCore

@Suite struct PlacingTests {
    private func newFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-placing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Someone saves over a file, as editors do, just as `work` replaces or removes it. Their
    /// save is there afterwards, and nothing else is left in the folder.
    private func keepsASave(during work: (Occupant, URL) -> Void) throws {
        let folder = try newFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("photo.png"), staged = folder.appendingPathComponent(".staged"), save = folder.appendingPathComponent(".save")
        for round in 0..<600 {
            try Data("source".utf8).write(to: file)
            try Data("result".utf8).write(to: staged)
            try Data("their edit".utf8).write(to: save)
            // Before the save: the version L'Esclop worked on.
            let there = Occupant(file)
            let ready = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                ready.signal()
                usleep(UInt32(round % 60))
                rename(save.path, file.path)
                done.signal()
            }
            ready.wait()
            work(there, staged)
            done.wait()
            try #require(try String(contentsOf: file, encoding: .utf8) == "their edit", "round \(round)")
            try? FileManager.default.removeItem(at: staged)
            try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["photo.png"])
        }
    }

    @Test func aSaveDuringTheSwapIsKept() throws {
        try keepsASave { there, staged in _ = try? there.replace(with: staged) }
    }

    @Test func aSaveDuringARemovalIsKept() throws {
        try keepsASave { there, _ in Occupant.withdraw(there.version, at: there.url) }
    }

    /// The names used on the way to a file are never too long for it.
    @Test func theLongestNameWorks() throws {
        let folder = try newFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.png"), long = folder.appendingPathComponent(String(repeating: "A", count: 251) + ".png")
        try Data("a".utf8).write(to: file)
        let copy = try MadeFile.copy(of: file, to: long)
        try Data("b".utf8).write(to: file)
        #expect(try Occupant(long).replace(with: file) != copy.version)
        #expect(try String(contentsOf: long, encoding: .utf8) == "b")
        Occupant.withdraw(FileVersion(long), at: long)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    /// What is asked for while it is not there is no later file at its path.
    @Test func aMissingFileIsNoLaterOne() throws {
        let folder = try newFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.png"), asked = FileVersion.asked(file)
        try Data("a".utf8).write(to: file)
        #expect(throws: EsclopError.changedMeanwhile) { try asked.checkStillThere(file) }
        #expect(FileVersion.asked(file) == FileVersion(file))
    }
    /// Two files put under one free name at the same moment: one lands, the other is refused.
    /// Looking first and then renaming, as `moveItem` does, loses one of them nearly every time.
    @Test func aNameTakenMeanwhileIsNeverReplaced() throws {
        let folder = try newFolder()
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
        let folder = try newFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.PNG")
        try Data("a".utf8).write(to: file)
        try FileManager.default.moveToFree(file, to: folder.appendingPathComponent("a.png"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["a.png"])
    }
}
