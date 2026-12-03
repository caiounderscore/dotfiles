// Test driver for scripts/test-track.sh: runs the real FocusBreaks coordinator, socket server and
// recovery file in the directory given as argument 1, and executes one command per stdin line.
// It never touches the user's real FocusBreaks directory. Replies are one line each: "ok <phase> <deadline>".
//   clock <ISO8601>   set the coordinator clock      configure   load the daily plan
//   cmd <command>     send start|pause|resume|snooze|skip|status through the socket
//   repeat            resend the last request with the same request ID (the coordinator treats it as a duplicate)
//   due               fire the interval that is due at the current deadline
//   quit              stop the server (the recovery file stays on disk)
import Darwin
import Foundation

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func set(_ newValue: Date) { lock.withLock { date = newValue } }
    func now() -> Date { lock.withLock { date } }
}

private struct Fixture {
    let server: CoordinatorSocketServer
    let coordinator: SessionCoordinator
    let store: SessionStateStore
    let day: String

    // Same transport, coordinator and persistence the app runtime uses.
    func send(_ request: SessionRequest) async throws -> SessionSnapshot {
        async let serving: Void = server.serveOnce { request in
            let response = try await coordinator.handle(request)
            try store.save(SessionStateRecord(localDay: day, coordinator: await coordinator.exportState()))
            return response
        }
        let reply = try await CoordinatorSocketClient(socketURL: server.socketURL).send(request)
        try await serving
        return reply.snapshot
    }
}

@main
private struct Driver {
    static func main() async {
        do { try await run() } catch {
            FileHandle.standardError.write(Data("driver failure: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func reply(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    private static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { throw CocoaError(.fileReadInvalidFileName) }
        let paths = FocusBreakRuntimePaths(rootDirectory: URL(fileURLWithPath: args[1], isDirectory: true))
        let day = args[2]
        let iso = ISO8601DateFormatter()
        guard let start = iso.date(from: args[3]) else { throw CocoaError(.fileReadInvalidFileName) }
        let clock = TestClock(start)
        let coordinator = SessionCoordinator(requiresDailyPlan: true, now: clock.now)
        let fixture = Fixture(server: try CoordinatorSocketServer(runtimeDirectory: paths.runtimeDirectory),
                              coordinator: coordinator, store: SessionStateStore(directory: paths.stateDirectory),
                              day: day)
        func at(_ seconds: Int) -> Date { start.addingTimeInterval(Double(seconds)) }
        let plan = try DailySessionPlan(localDay: day, intervals: [
            FocusInterval(kind: .work, start: start, end: at(1800)),
            FocusInterval(kind: .shortBreak, start: at(1800), end: at(2100)),
            FocusInterval(kind: .work, start: at(2100), end: at(3900)),
        ])
        func describe(_ snapshot: SessionSnapshot) -> String {
            "ok \(snapshot.phase.rawValue) \(snapshot.deadline.map { iso.string(from: $0) } ?? "-")"
        }
        var last: SessionRequest?
        reply("ready")
        while let line = readLine() {
            let word = line.split(separator: " ").map(String.init)
            do {
                switch word.first {
                case "clock":
                    guard word.count == 2, let date = iso.date(from: word[1]) else { throw CocoaError(.fileReadCorruptFile) }
                    clock.set(date)
                    reply("ok")
                case "configure":
                    reply(describe(try await fixture.send(SessionRequest(requestID: UUID(), command: .configure, dailyPlan: plan))))
                case "cmd":
                    guard word.count == 2, let command = SessionCommand(rawValue: word[1]) else { throw CocoaError(.fileReadCorruptFile) }
                    let request = SessionRequest(requestID: UUID(), command: command)
                    last = request
                    reply(describe(try await fixture.send(request)))
                case "repeat":
                    guard let last else { throw CocoaError(.fileReadCorruptFile) }
                    reply(describe(try await fixture.send(last)))
                case "due":
                    let snapshot = await coordinator.snapshot
                    guard let deadline = snapshot.deadline, let due = SessionClock.dueCommand(for: snapshot, at: deadline) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    clock.set(deadline)
                    reply(describe(try await fixture.send(SessionRequest(requestID: UUID(), command: due))))
                case "quit":
                    reply("ok")
                    return
                default:
                    throw CocoaError(.fileReadCorruptFile)
                }
            } catch {
                reply("err \(error)")
            }
        }
    }
}
