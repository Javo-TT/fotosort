import Foundation
import Darwin

public struct JournalEntry: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case intent
        case done
        /// A reversal of a `.done` move, recorded by `Executor.undo`. Added after
        /// the original `intent`/`done` vocabulary shipped; decoding an old journal
        /// that only ever contains those two raw strings is unaffected by this
        /// case's addition, since `Codable` synthesis for a `String`-backed enum
        /// matches on the raw value actually present, not on the full case set.
        case undone
        /// `Executor.apply` recorded an `.intent` for this move but found its
        /// source missing and never attempted it (task 11, finding 3) -- e.g. a
        /// transient OS-generated AppleDouble sidecar on exFAT. Added the same
        /// way `.undone` was: an old journal without this raw value decodes
        /// exactly as before.
        case skipped
        /// A run-level marker, not a per-move attempt: the user permanently
        /// acknowledged a run that finished with unresolvable skips (task 14,
        /// finding 1-3) so it stops resurfacing at every launch. Carries no
        /// `from`/`to`/`reason` and its `id` is a fresh random UUID that never
        /// matches any move -- `Journal.latestAttempts` already ignores a
        /// terminal record with no open attempt for its id, so this line is
        /// structurally invisible to every existing per-move reader
        /// (`status`, `reconcile`, `skippedMoves`, `remaining`, `undo`) and
        /// only ever inspected directly, by `Journal.wasDismissed`. Added the
        /// same way `.undone`/`.skipped` were: harmless to decode in an old
        /// journal that never wrote one.
        case dismissed
        /// A run-level marker recording which folder this run's moves came
        /// from, so the recovery screen can show more than a journal
        /// filename when more than one library has been sorted. Same
        /// shape as `.dismissed` -- a random, non-matching `id`, invisible to
        /// every per-move reader -- except it carries the library root URL in
        /// `from`. Written once, right after a journal is created for a
        /// fresh run; a resumed run's journal already has one.
        case libraryRoot
    }

    public var id: UUID
    public var state: State
    public var from: URL?
    public var to: URL?
    /// Set only on `.skipped` entries -- a human-readable explanation for why
    /// the move was not attempted. `nil` on every other state, and on any
    /// entry written before this field existed (see `Executor.skippedMoves`).
    public var reason: String? = nil
}

/// Append-only write-ahead log. Lives on the internal disk, never on the exFAT
/// volume it exists to recover — exFAT has no filesystem journal of its own.
public final class Journal: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try FileHandle(forUpdating: url)
        // A crash mid-write can leave a torn last line. End it, or the next
        // entry is glued to it and both are lost.
        let end = try handle.seekToEnd()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([0x0A]) { try handle.write(contentsOf: Data([0x0A])) }
        }
    }

    deinit { try? handle.close() }

    /// `directory` defaults to the real, live support directory. Tests (and
    /// `AppModel`'s injectable dependencies) pass a temp directory instead so
    /// a fresh journal for a new run never lands in the user's real
    /// `~/Library/Application Support/Fotosort/`.
    public static func defaultURL(in directory: URL = ScanCache.supportDirectory(),
                                   timestamp: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return directory.appending(path: "journal-\(formatter.string(from: timestamp)).jsonl",
                                    directoryHint: .notDirectory)
    }

    public func recordIntent(_ move: PlannedMove) throws {
        try append(JournalEntry(id: move.id, state: .intent, from: move.from, to: move.to))
    }

    /// Records a whole plan before any of it runs, with one `F_FULLFSYNC`
    /// barrier at the end instead of one per move (a few milliseconds
    /// each, so over half an hour across 500,000 moves). It is also what makes a stopped run resumable: after a relaunch, the journal is the
    /// only record of the moves the run had not reached.
    public func recordIntents(_ moves: [PlannedMove]) throws {
        lock.lock(); defer { lock.unlock() }
        let encoder = JSONEncoder()
        var data = Data()
        for move in moves {
            data.append(try encoder.encode(JournalEntry(id: move.id, state: .intent, from: move.from, to: move.to)))
            data.append(0x0A)
            if data.count > 1 << 20 {
                try handle.write(contentsOf: data)
                data.removeAll(keepingCapacity: true)
            }
        }
        try handle.write(contentsOf: data)
        try flush()
    }

    /// The one record that skips the `F_FULLFSYNC` barrier. Safe because a
    /// lost `.done` is exactly the case `Executor.reconcile` already resolves
    /// from the filesystem (file at `to`, not at `from` -> the move stands).
    /// Intents keep the full barrier: they must be on disk before the moves
    /// they describe.
    public func recordDone(id: UUID) throws {
        try append(JournalEntry(id: id, state: .done, from: nil, to: nil), fullBarrier: false)
    }

    /// Records that a previously `.done` move was reversed by `Executor.undo`, so
    /// the journal keeps telling the truth about what is currently on disk.
    /// Written with the same `flush()` durability guarantee as every other entry.
    public func recordUndone(id: UUID) throws {
        try append(JournalEntry(id: id, state: .undone, from: nil, to: nil))
    }

    /// Records that a planned move (already given an `.intent` entry) was
    /// skipped by `Executor.apply` rather than performed, and why. Mirrors
    /// `recordDone`/`recordUndone` in carrying no `from`/`to` of its own --
    /// those live on the matching `.intent` entry.
    public func recordSkipped(id: UUID, reason: String) throws {
        try append(JournalEntry(id: id, state: .skipped, from: nil, to: nil, reason: reason))
    }

    /// Permanently acknowledges a run that finished with unresolvable skips
    /// (see `JournalEntry.State.dismissed`) so `Journal.status`/
    /// `findPreviousRuns` stop offering it at every future launch. This is
    /// the only way to make a terminal recovery entry stop reappearing,
    /// since the app never deletes anything, journals included -- files are
    /// only ever appended to or moved, never erased.
    public func recordDismissal() throws {
        try append(JournalEntry(id: UUID(), state: .dismissed, from: nil, to: nil))
    }

    /// Records the folder this run's moves came from (see
    /// `JournalEntry.State.libraryRoot`). Callers should check
    /// `Journal.libraryRoot(entries:)` first so a resumed run's journal
    /// never gets a second, possibly-stale marker appended.
    public func recordLibraryRoot(_ url: URL) throws {
        try append(JournalEntry(id: UUID(), state: .libraryRoot, from: url, to: nil))
    }

    private func append(_ entry: JournalEntry, fullBarrier: Bool = true) throws {
        lock.lock(); defer { lock.unlock() }
        var data = try JSONEncoder().encode(entry)
        data.append(0x0A)
        try handle.write(contentsOf: data)
        if fullBarrier { try flush() } else { try handle.synchronize() }
    }

    /// `handle.synchronize()` wraps `fsync()`, which on macOS only pushes data to
    /// the drive's write cache, not persistent media — not a real barrier against
    /// power loss or a kernel panic. `F_FULLFSYNC` is Apple's documented way to get
    /// an actual durability guarantee, so every append asks for it directly via
    /// `fcntl`. If the fcntl call itself fails (e.g. an unsupported filesystem),
    /// fall back to the weaker `synchronize()` rather than lose the entry outright;
    /// if that also fails, the error still propagates instead of being swallowed.
    private func flush() throws {
        if fcntl(handle.fileDescriptor, F_FULLFSYNC) == -1 {
            try handle.synchronize()
        }
    }

    /// Thrown by `read`/`readWithDiagnostics` when a journal file exists but
    /// can't be decoded as text (I7) -- as opposed to the file simply being
    /// absent, which is not an error (see `read(url:)`'s doc comment).
    public enum JournalError: Error, Equatable, Sendable {
        case invalidEncoding(URL)
    }

    /// The result of reading a journal along with how many lines in it
    /// couldn't be decoded (I7) -- see `readWithDiagnostics(url:)`.
    public struct ReadResult: Sendable {
        public let entries: [JournalEntry]
        /// Lines that failed to decode as a `JournalEntry`, excluding a
        /// truncated final line (a legitimate crash artifact -- see
        /// `read(url:)`'s doc comment) and excluding lines that decode fine
        /// but simply don't match any entry (there are none: any valid JSON
        /// object either matches `JournalEntry` or it doesn't). A nonzero
        /// count here means real corruption in the middle of the file, not a
        /// clean crash tail -- exactly the case the project's "never report
        /// something you can't back" rule requires surfacing rather than
        /// silently dropping.
        public let undecodableCount: Int
    }

    /// `read(url:)` treats a missing file as "no entries" (a brand-new
    /// journal, or one this run hasn't touched yet) -- that is not an error.
    /// A journal file that *exists* but can't be read at all (a permissions
    /// problem, a genuine I/O failure, or content that isn't valid UTF-8)
    /// is a different situation entirely: something is wrong with a run this
    /// app is supposed to be able to account for, and silently returning an
    /// empty array here would make `findPreviousRuns`/`status`/`reconcile`
    /// under-report a run that may genuinely need recovery -- the one place
    /// this project's "never report something you can't back" rule was being
    /// violated by omission. So this throws instead, distinguishing "nothing
    /// here" from "something here I can't read."
    ///
    /// A truncated final line (a crash mid-write) is still tolerated, not
    /// fatal -- that is a legitimate, expected crash artifact, not
    /// corruption. Any other undecodable line, in the middle of the file,
    /// counts toward `ReadResult.undecodableCount` from
    /// `readWithDiagnostics(url:)` rather than vanishing without a trace.
    public static func read(url: URL) throws -> [JournalEntry] {
        try readWithDiagnostics(url: url).entries
    }

    /// Same as `read(url:)`, but also reports how many lines couldn't be
    /// decoded (I7), so a caller can surface "this journal has N unreadable
    /// entries" instead of quietly under-reporting a run.
    public static func readWithDiagnostics(url: URL) throws -> ReadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ReadResult(entries: [], undecodableCount: 0)
        }

        // The file exists but couldn't be read at all (permissions, a real
        // I/O failure) -- propagate rather than silently reading as empty.
        let data = try Data(contentsOf: url)
        // Judged line by line, so one torn inside a multi-byte character
        // costs that line and not the whole journal.
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        if !lines.isEmpty, lines.allSatisfy({ String(data: $0, encoding: .utf8) == nil }) {
            throw JournalError.invalidEncoding(url)
        }

        let decoder = JSONDecoder()
        var entries: [JournalEntry] = []
        entries.reserveCapacity(lines.count)
        var undecodableCount = 0
        for (index, line) in lines.enumerated() {
            if let entry = try? decoder.decode(JournalEntry.self, from: line) {
                entries.append(entry)
            } else if index == lines.count - 1 {
                // Tolerated: a truncated final line is an expected crash
                // artifact (a process death mid-`append`), not corruption.
            } else {
                undecodableCount += 1
            }
        }
        return ReadResult(entries: entries, undecodableCount: undecodableCount)
    }
}

// MARK: - Crash recovery
//
// The only in-memory handle to a running journal is a property on the app model.
// If the process crashes or is force-quit mid-apply, that handle is gone, but the
// journal file on disk is still intact. This section exists so the next launch can
// rediscover past runs, tell which ones never finished, and recover enough detail
// to either resume the outstanding moves or undo the ones that already completed.
extension Journal {
    /// One move recorded in a journal, together with whether it ever got a
    /// matching `.done` entry. Exists for crash recovery: a caller can resume the
    /// `outstandingMoves` and, if it chooses to roll back instead, reverse the
    /// `completedMoves` (their `to` still holds the destination to move back).
    public struct RunStatus: Sendable {
        public let outstandingMoves: [JournalEntry]
        public let completedMoves: [JournalEntry]
        /// True when the run was permanently acknowledged via
        /// `Journal.recordDismissal()` -- see `JournalEntry.State.dismissed`.
        public let dismissed: Bool

        /// True when at least one intent has no matching done entry, *and*
        /// the run hasn't been permanently dismissed. A dismissed run can
        /// still (journal-only) look outstanding -- that's exactly the
        /// finished-with-unresolvable-skips shape dismissal exists for --
        /// but it must stop being reported as incomplete once acknowledged,
        /// or dismissal would do nothing.
        public var isIncomplete: Bool { !outstandingMoves.isEmpty && !dismissed }
    }

    /// Enumerates journals in `directory` (default: the real support directory),
    /// newest first. The default reads the live location; tests pass a temp
    /// directory instead so they never touch the user's real support folder.
    /// Exists so a relaunch after a crash can find runs it has no other record of.
    public static func allJournalURLs(in directory: URL = ScanCache.supportDirectory()) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("journal-") && $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// One attempt at a move: the `.intent` that opened it, and — once the
    /// attempt is closed — the terminal record (`.done`, `.skipped`, or
    /// `.undone`) written after it. `outcome == nil` means the attempt is
    /// still open. Shared between `Journal.status` (journal-only) and
    /// `Executor.reconcile` (which additionally probes the filesystem) so
    /// both apply the identical "most recent attempt per id wins" rule
    /// instead of two implementations that can drift — see `latestAttempts`.
    struct Attempt {
        /// Position in the journal, used only to keep output in journal order.
        let index: Int
        let intent: JournalEntry
        var outcome: JournalEntry?
    }

    /// Walks the journal once and keeps, per id, only the most recent
    /// attempt: a new `.intent` for an id replaces whatever attempt (open or
    /// closed) came before it for that same id, and a terminal record
    /// updates the current attempt in place. Tolerant of any number of
    /// repeats for a given id — a journal is an ordered log, not a set of
    /// facts keyed by move id, because a `.skipped` (or a `.done`-then-
    /// `.undone`) move is retryable, and a retry through the same journal
    /// appends a fresh `.intent` for that id rather than reusing the old one.
    /// A caller that instead asked "what states have ever been recorded for
    /// this id" would double-count a retried id — the bug `Journal.status`
    /// had before this rule replaced its old id-based set-subtraction logic.
    static func latestAttempts(_ entries: [JournalEntry]) -> [UUID: Attempt] {
        var attempts: [UUID: Attempt] = [:]
        for (index, entry) in entries.enumerated() {
            switch entry.state {
            case .intent:
                attempts[entry.id] = Attempt(index: index, intent: entry, outcome: nil)
            case .done, .skipped, .undone:
                // A terminal record with no attempt open for its id can't
                // come from real `apply`/`undo` usage, but is ignored rather
                // than crashing on a malformed or hand-written journal.
                attempts[entry.id]?.outcome = entry
            case .dismissed, .libraryRoot:
                // Run-level markers, not a per-move attempt -- their `id` is
                // a fresh random UUID that never matches an open attempt, so
                // this is a no-op here by construction. See
                // `JournalEntry.State.dismissed`/`.libraryRoot`.
                break
            }
        }
        return attempts
    }

    /// Classifies each id's *most recent* attempt (see `latestAttempts`) as
    /// outstanding or completed. Only an attempt whose latest outcome is
    /// `.done` counts as completed: `nil` (never closed), `.skipped` (never
    /// touched — retryable), and `.undone` (reversed — back at `from`) all
    /// mean the move is not currently in effect, so its intent is reported as
    /// outstanding. An older, superseded attempt for a retried id (e.g. a
    /// `.skipped` first try later redone successfully) never appears at all —
    /// only the latest attempt for each id is ever classified, so it can't
    /// land in both buckets or be double-counted.
    public static func status(url: URL) throws -> RunStatus {
        status(entries: try read(url: url))
    }

    /// Same classification as `status(url:)`, over already-decoded entries.
    /// Exists so a caller that needs more than one view of a journal (e.g.
    /// `ApplyEngine.findPreviousRuns`'s launch-time pass, which also checks
    /// `wasDismissed`/`libraryRoot`) can read and JSON-decode it exactly
    /// once and share the result, instead of three separate reads of the
    /// same file (task 14, finding 5).
    public static func status(entries: [JournalEntry]) -> RunStatus {
        let attempts = latestAttempts(entries).values.sorted { $0.index < $1.index }

        var outstanding: [JournalEntry] = []
        var completed: [JournalEntry] = []
        for attempt in attempts {
            if attempt.outcome?.state == .done {
                completed.append(attempt.intent)
            } else {
                outstanding.append(attempt.intent)
            }
        }
        return RunStatus(outstandingMoves: outstanding, completedMoves: completed, dismissed: wasDismissed(entries: entries))
    }

    /// True if `entries` ends with a `.dismissed` run-level marker still in
    /// effect -- see `JournalEntry.State.dismissed` and `recordDismissal()`.
    /// Scoped to the marker's *position*, not merely its presence (task 14,
    /// round 4, finding D): a dismissed run is actionable (a dismissed
    /// `.undone` row offers "Reapply This Run"; a dismissed row that
    /// reconciles to `.interrupted` offers Resume), and both write fresh
    /// `.intent` entries into the very same journal. Without this scoping, a
    /// re-apply that crashes partway through would still read as dismissed
    /// forever -- no recovery screen, no path to undo the moves it did make.
    /// So a `.dismissed` marker only counts while nothing has happened since:
    /// if any `.intent` appears *after* the most recent `.dismissed` line,
    /// that new activity un-dismisses the journal. Pure and filesystem-free,
    /// so it's safe to call as part of the cheap, journal-only launch-time
    /// pass.
    public static func wasDismissed(entries: [JournalEntry]) -> Bool {
        guard let lastDismissal = entries.lastIndex(where: { $0.state == .dismissed }) else { return false }
        let sinceDismissal = entries[entries.index(after: lastDismissal)...]
        return !sinceDismissal.contains { $0.state == .intent }
    }

    /// The library root recorded for this run, if any -- see
    /// `JournalEntry.State.libraryRoot` and `recordLibraryRoot(_:)`. `nil`
    /// for a journal written before this field existed, or one that
    /// otherwise never got one recorded.
    public static func libraryRoot(entries: [JournalEntry]) -> URL? {
        entries.first { $0.state == .libraryRoot }?.from
    }

    /// True when the journal at `url` contains an `.intent` whose most recent
    /// attempt has no `.done` outcome — i.e. the run it recorded was
    /// interrupted before finishing (or a completed move was later undone
    /// and not yet redone).
    public static func isIncomplete(url: URL) throws -> Bool {
        try status(url: url).isIncomplete
    }
}
