import SwiftUI
import FotosortCore

/// Shown while `AppModel.startApply()`/`resume(_:)` is moving files, and
/// afterward as the finished screen. The finished state must never claim
/// plain success while hiding a skip or an ambiguity — a run that silently
/// reports success while having skipped files is exactly the dishonesty
/// this project avoids elsewhere, so both are always shown when present,
/// never folded into the "moved" count.
struct ApplyView: View {
    @Environment(AppModel.self) private var model
    /// Gates "Undo Everything" behind a confirmation naming the exact count
    /// about to be reversed (I4) — this button sits right next to "Start
    /// Over" with no progress bar and no cancel of its own, and an accidental
    /// click costs hours of spinning-disk I/O on a drive with no backup.
    @State private var showUndoConfirm = false

    private var isFinished: Bool { model.phase == .finished }

    private var headline: String {
        guard isFinished else { return "Moving files…" }
        return model.applyFailed ? "Stopped" : "Done"
    }

    /// True only once `.finished` *and* the apply itself didn't hard-abort.
    /// An aborted run (a genuine I/O failure, or `ExecutorError.cancelled`
    /// from the Cancel button below) also lands in `.finished` (see
    /// `AppModel.handleApplyOutcome`) so the screen can show what happened
    /// and offer Undo on whatever did complete, but it
    /// must never be labeled "Done" or claim a clean finish. Deliberately
    /// keyed on `applyFailed`, not `errorMessage == nil` — `errorMessage`
    /// is cleared the instant `undo()` starts, which would otherwise flip
    /// this back to true (and re-show "every move completed") before the
    /// undo itself has run.
    private var succeededCleanly: Bool { isFinished && !model.applyFailed }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(headline)
                .font(.title2.weight(.semibold))

            // Once finished the bar carries no information; the count and
            // summary below say what happened.
            if !isFinished {
                ProgressView(value: Double(model.applyProgress),
                             total: Double(max(model.applyTotal, 1)))
            }

            Text("\(model.applyProgress.formatted()) of \(model.applyTotal.formatted()) moved")
                .monospacedDigit().foregroundStyle(.secondary)

            if !isFinished {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(rateLine(now: context.date))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }

            // Shown on the failure path too (task 14, finding 4): a run that
            // skipped 50 files and then hard-aborted on a destination
            // collision must still report those skips, not just the abort —
            // exactly the case where honest reporting matters most.
            if isFinished {
                finishedSummary
                if model.archivedFolders > 0 {
                    Label("\(model.archivedFolders.formatted()) emptied folder\(model.archivedFolders == 1 ? "" : "s") moved to _archive/, with anything left inside.",
                          systemImage: "archivebox")
                        .font(.callout)
                }
                Text("Nothing was deleted. Duplicates were moved to _duplicates/ and emptied folders to _archive/ for you to review. Undo puts both back.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let message = model.undoMessage {
                Text(message).font(.callout).foregroundStyle(.green)
            }
            if let message = model.errorMessage {
                Text(message).font(.callout).foregroundStyle(.orange)
            }

            if !isFinished {
                HStack {
                    Button("Cancel", role: .cancel) { model.cancelApply() }
                    Text("Stops at the next completed move — nothing in progress or already moved is lost.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if isFinished {
                HStack {
                    if let root = model.libraryRoot {
                        Button("Show in Finder") { NSWorkspace.shared.open(root) }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("Start Over") { model.startOver() }
                        .disabled(model.isUndoing)
                    Spacer()
                    if model.isUndoing {
                        ProgressView().controlSize(.small)
                    }
                    Button("Undo Everything…") { showUndoConfirm = true }
                        .disabled(model.isUndoing)
                        .confirmationDialog(
                            "Move \(model.applyProgress.formatted()) file\(model.applyProgress == 1 ? "" : "s") back to their original locations?",
                            isPresented: $showUndoConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("Undo Everything", role: .destructive) { model.undo() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This reverses every move this run made. Nothing is deleted either way.")
                        }
                }
            }
        }
        .padding(24)
        .frame(minWidth: 640, minHeight: 340)
    }

    private func rateLine(now: Date) -> String {
        let total = max(model.applyTotal, 1)
        let percent = (Double(model.applyProgress) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
        guard let start = model.applyStartedAt else { return percent }
        let elapsed = now.timeIntervalSince(start)
        let done = model.applyProgress - model.applyStartProgress
        guard elapsed >= 5, done > 0 else { return "\(percent)  ·  measuring speed…" }
        let rate = Double(done) / elapsed
        let left = Duration.seconds(Double(model.applyTotal - model.applyProgress) / rate)
            .formatted(.units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 2))
        return "\(percent)  ·  \(Int(rate.rounded())) files/sec  ·  about \(left) left"
    }

    @ViewBuilder
    private var finishedSummary: some View {
        if model.skippedMoves.isEmpty && model.ambiguousMoves.isEmpty {
            // A hard abort with nothing skipped or ambiguous has nothing to
            // add here — the error message below already says what
            // happened. Only a genuinely clean finish gets the checkmark.
            if succeededCleanly {
                Label("Every planned move completed.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if !model.skippedMoves.isEmpty {
                    Label("\(model.skippedMoves.count.formatted()) file\(model.skippedMoves.count == 1 ? "" : "s") skipped — the source vanished before it could be moved.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    // `LazyVStack` (task 14, finding 6): a five-figure skip
                    // list is plausible given the AppleDouble population on
                    // exFAT, and a plain `VStack` here would build every row
                    // up front, on the main actor, at the moment the app
                    // reports completion.
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(model.skippedMoves, id: \.id) { skip in
                                Text("\(skip.from.path) — \(skip.reason)")
                                    .font(.caption.monospaced())
                                    .lineLimit(1).truncationMode(.head)
                            }
                        }
                    }
                    .frame(maxHeight: 90)
                }
                if !model.ambiguousMoves.isEmpty {
                    Label("\(model.ambiguousMoves.count.formatted()) move\(model.ambiguousMoves.count == 1 ? "" : "s") could not be confirmed either way and need your attention.",
                          systemImage: "questionmark.circle.fill")
                        .foregroundStyle(.red)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(model.ambiguousMoves, id: \.id) { entry in
                                Text("\(entry.from?.path ?? "?") → \(entry.to?.path ?? "?")")
                                    .font(.caption.monospaced())
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                    .frame(maxHeight: 90)
                }
            }
        }
    }
}
