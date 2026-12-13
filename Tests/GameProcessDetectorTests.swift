import Foundation
import Darwin

enum GameProcessDetectorTests {
    static func run() throws -> Int {
        var checks = 0
        func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
            guard value() else { throw LauncherFailure(message) }
            checks += 1
        }
        let path = "/Volumes/Game SSD/Firestorm/_midnight_/World of Warcraft.app/Contents/MacOS/World of Warcraft"
        func candidate(_ executable: String = path, pid: pid_t = 123, status: UInt32 = UInt32(SRUN)) -> GameProcessDetector.Snapshot {
            .init(pid: pid, executablePath: executable, status: status)
        }
        try expect(GameProcessDetector.isGame(candidate()), "A live game executable is recognized without a window")
        try expect(GameProcessDetector.isGame(candidate(path.replacingOccurrences(of: "World of Warcraft.app", with: "World of Warcraft Classic.app"))), "Another genuine WoW copy retains the stopped-game guard")
        try expect(GameProcessDetector.isGame(candidate(status: UInt32(SSTOP))), "A stopped game still owns its files")
        try expect(!GameProcessDetector.isGame(candidate(status: UInt32(SZOMB))), "A zombie no longer blocks client operations")
        try expect(!GameProcessDetector.isGame(candidate(status: 0)), "An invalid process state is ignored")
        try expect(!GameProcessDetector.isGame(candidate(pid: 0)), "PID zero is not a game")
        try expect(!GameProcessDetector.isGame(candidate(pid: -1)), "Negative PIDs are ignored")
        for other in ["/bin/zsh", "/usr/bin/open", "/usr/bin/pgrep", "/Applications/Code.app/Contents/MacOS/Electron",
                      path + " Helper", path + ".old", "/tmp/World of Warcraft", "World of Warcraft",
                      path.replacingOccurrences(of: "/MacOS/", with: "/Resources/"), path + "\0suffix"] {
            try expect(!GameProcessDetector.isGame(candidate(other)), "Only the actual game executable matches: \(other)")
        }
        let snapshots: [pid_t: GameProcessDetector.Snapshot] = [
            1: candidate(pid: 1), 2: candidate("/bin/zsh", pid: 2),
            3: candidate(pid: 3, status: UInt32(SZOMB)), 4: candidate(pid: 99),
        ]
        let found = GameProcessDetector.matchingPIDs([4, 2, 1, 1, 3, 5, -1, 0], inspect: { snapshots[$0] })
        try expect(found == [1], "Duplicates, exited/missing processes and reused or mismatched PIDs cannot block launch")
        try expect(GameProcessDetector.matchingPIDs([1, 2], inspect: { _ in nil }).isEmpty,
                   "A failed process lookup does not manufacture a running game")

        // A real headless fixture tests the OS lookup, rather than trusting a
        // Workspace name or command-line string. It never launches WoW.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("firestorm-process-tests-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let executable = root.appendingPathComponent("World of Warcraft.app/Contents/MacOS/World of Warcraft")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        let game = Process()
        game.executableURL = executable
        game.arguments = ["30"]
        try game.run()
        defer { if game.isRunning { game.terminate(); game.waitUntilExit() } }
        try expect(GameProcessDetector.matchingPIDs([game.processIdentifier]) == [game.processIdentifier],
                   "The OS lookup recognizes a real headless game-shaped executable")
        game.terminate()
        game.waitUntilExit()
        try expect(GameProcessDetector.matchingPIDs([game.processIdentifier]).isEmpty,
                   "An exited process immediately stops blocking the launcher")

        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sh")
        unrelated.arguments = ["-c", "read -r ignored", executable.path]
        let input = Pipe()
        unrelated.standardInput = input
        try unrelated.run()
        defer {
            try? input.fileHandleForWriting.close()
            if unrelated.isRunning { unrelated.terminate(); unrelated.waitUntilExit() }
        }
        try expect(GameProcessDetector.matchingPIDs([unrelated.processIdentifier]).isEmpty,
                   "A live shell with the exact WoW path in its arguments is not a game")
        return checks
    }
}
