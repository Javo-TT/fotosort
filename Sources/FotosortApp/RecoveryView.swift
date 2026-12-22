import SwiftUI
import FotosortCore

/// Shown on launch only when `AppModel.checkForPreviousRuns()` finds at
/// least one journal whose run might not have cleanly finished (see
/// `ApplyEngine.findPreviousRuns`). Each row starts cheap and vague —
/// `PreviousRun.Detail.unreconciled` — and only becomes precise once the
/// user selects that specific run, which triggers the filesystem
/// reconciliation `AppModel.reconcileRun(_:)` performs (task 14, finding 5).
/// Nothing here acts on its own: every action below is a direct response to
/// a button press, and the buttons offered always match `PreviousRun`'s own
/// `canResume`/`canUndo`/`canDismiss`, which are themselves derived from the
/// same filesystem-reconciled view `Executor.remaining`/`Executor.undo` use
/// (task 14, findings 1-3) — never from journal-only guesses.
struct RecoveryView: View {
    @Environment(AppModel.self) private var model
    @State private var showDismissed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Previous Runs").font(.title2.weight(.semibold))
            // Task 14, round 4, finding A/minor: this screen is now reachable
            // even when nothing is nagging (every run already dismissed --
            // the expected steady state), so the header must not claim to
            // have "found 0 runs that may need attention" in that case.
            if model.previousRuns.isEmpty {
                Text("Nothing needs attention right now. Runs you've dismissed are listed below; you can still resume or undo them.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Fotosort found \(model.previousRuns.count == 1 ? "a run" : "\(model.previousRuns.count) runs") from a previous launch that may need attention. Nothing further will happen until you choose an action below.")
                    .foregroundStyle(.secondary)
            }

            if let undoMessage = model.undoMessage {
                Text(undoMessage).font(.callout).foregroundStyle(.green)
            }
            if let errorMessage = model.errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.orange)
            }

            ScrollView {
                // A plain `VStack` is fine here, unlike the skip/ambiguous
                // lists in `ApplyView` (task 14, finding 6): journals are
                // vastly fewer than moves, so this is never a five-figure
                // list.
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.previousRuns) { run in
                        RunRow(run: run, alreadyDismissed: false)
                    }

                    // Dismissing a run is never a one-way door (task 14,
                    // round 3, finding 2): the app never deletes a journal,
                    // so every run acknowledged via Dismiss stays reachable
                    // -- and genuinely undoable -- right here, just off to
                    // the side of the every-launch nag list.
                    DisclosureGroup(isExpanded: $showDismissed) {
                        if !model.dismissedRunsLoaded {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Loading dismissed runs…").font(.caption).foregroundStyle(.secondary)
                            }
                        } else if model.dismissedRuns.isEmpty {
                            Text("No dismissed runs.").font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(model.dismissedRuns) { run in
                                    RunRow(run: run, alreadyDismissed: true)
                                }
                            }
                        }
                    } label: {
                        Text(model.dismissedRunsLoaded
                             ? "Dismissed Runs (\(model.dismissedRuns.count))"
                             : "Show Dismissed Runs")
                            .font(.caption)
                    }
                    .padding(.top, 4)
                    .onChange(of: showDismissed) { _, expanded in
                        if expanded && !model.dismissedRunsLoaded { model.loadDismissedRuns() }
                    }
                }
            }

            Divider()
            HStack {
                Button("Not Now") { model.dismissRecovery() }
                Spacer()
                Text("Undo shows a spinner rather than a progress bar, and can take a while on a large library.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(minWidth: 680, minHeight: 460)
        // Reached with an empty `previousRuns` (task 14, round 4, finding A)
        // most often means the user opened this on demand specifically to
        // see a dismissed run -- show it immediately rather than requiring
        // one more click to expand a disclosure that's the only thing on
        // the screen worth looking at.
        .onAppear {
            if model.previousRuns.isEmpty {
                showDismissed = true
                if !model.dismissedRunsLoaded { model.loadDismissedRuns() }
            }
        }
    }
}

private struct RunRow: View {
    @Environment(AppModel.self) private var model
    let run: PreviousRun
    /// True when this row is rendered inside the "Dismissed Runs"
    /// disclosure rather than the main list -- purely presentational: it
    /// suppresses the Dismiss button (nothing left to dismiss) in favor of a
    /// plain "Dismissed" label, but never affects `canResume`/`canUndo`,
    /// which stay exactly as real here as anywhere else (task 14, round 3,
    /// finding 2).
    let alreadyDismissed: Bool
    /// Gates the confirmation dialog for setting aside a `.needsAttention`
    /// run whose volume *did* answer (task 14, round 4, finding B) -- a
    /// one-click Dismiss must never be offered directly for an unresolved
    /// ambiguity, so this state exists to force a confirming step that names
    /// the specific files being set aside first.
    @State private var showAmbiguousDismissConfirm = false
    /// Gates "Undo Everything" behind a confirmation naming the exact
    /// reconciled count about to be reversed (I4) — this sits beside
    /// "Resume" with no progress bar of its own, and an accidental click on
    /// a real run costs hours of spinning-disk I/O reversing good moves.
    @State private var showUndoConfirm = false
    @State private var showInterruptedDismissConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            switch run.detail {
            case .unreconciled:
                Text("This run may not have finished. Checking compares its log of moves with the files on disk, which can take a while on a large library.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Check This Run") { model.reconcileRun(run) }
                    .disabled(model.isUndoing)

            case .reconciling:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking every recorded move against the files on disk — this can take a while on a large library.")
                        .font(.caption).foregroundStyle(.secondary)
                }

            case .reconciled(let summary):
                reconciled(summary)

            case .unreadable(let message):
                // I7: this journal exists but couldn't be decoded at all --
                // surfaced rather than silently dropped from the list, since
                // it may be exactly the run that most needs recovery. None
                // of Resume/Undo/Dismiss can act on a journal that can't be
                // read, so none are offered.
                Label("This run's journal could not be read: \(message)",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Leads with what a person remembers about a run, the library and
    /// when, not the log file's name (that stays in the tooltip).
    private var header: some View {
        let started = (try? run.journalURL.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return VStack(alignment: .leading, spacing: 2) {
            Text(run.libraryRoot?.lastPathComponent ?? "Library not recorded")
                .font(.headline)
            Text([run.libraryRoot?.path, started?.formatted(date: .abbreviated, time: .shortened)]
                    .compactMap { $0 }.joined(separator: "  ·  "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
        .help(run.journalURL.lastPathComponent)
    }

    @ViewBuilder
    private func reconciled(_ summary: Executor.RunSummary) -> some View {
        switch summary.classification {
        case .interrupted:
            statusLine("This run was interrupted — some moves are still outstanding.")
        case .needsAttention:
            // Task 14, round 3, finding 6 / round 4, finding B: an
            // ambiguous-only run is not "interrupted" (that word implies
            // real outstanding work, and `outstandingCount` is genuinely 0
            // here) -- name what actually happened. This state has two real
            // shapes that must not share one sentence: the volume never
            // answered at all (`completedCount == 0` -- every `fileExists`
            // reads false, the archetypal unplugged-drive shape), or the
            // volume *did* answer for other moves in this same run and these
            // specific entries are still durably ambiguous (a recreated `._`
            // sidecar is the textbook case on this drive) -- blaming a
            // disconnected drive there would be false.
            if summary.completedCount == 0 {
                statusLine("This run's filesystem state couldn't be confirmed — its recorded moves are neither fully at their new location nor back at the original one. This most often means the library volume isn't connected. Reconnect it, then check again.")
            } else {
                statusLine("The library volume is connected — \(summary.completedCount) move\(summary.completedCount == 1 ? "" : "s") \(summary.completedCount == 1 ? "is" : "are") confirmed at their new location, but \(summary.ambiguous.count) file\(summary.ambiguous.count == 1 ? "" : "s") could not be resolved either way. These need a manual look before this run can be set aside.")
            }
        case .finishedWithSkips:
            statusLine("This run finished, but some files could not be moved and can't be automatically retried.")
        case .undone:
            // Task 14, round 3, finding 5: `Executor.undo` silently leaves a
            // move alone if its source already exists by the time it gets to
            // it (e.g. a recreated AppleDouble sidecar), so a run can be
            // *partially* undone with no error at all. Say so rather than
            // claiming nothing from it is in effect.
            if summary.completedCount > 0 {
                // Minor fix: the verb must agree with the noun it's still
                // attached to at `completedCount == 1` ("1 move is", not
                // "1 move are").
                statusLine("This run was partially undone — \(summary.undoneCount) move\(summary.undoneCount == 1 ? "" : "s") reversed, but \(summary.completedCount) move\(summary.completedCount == 1 ? "" : "s") \(summary.completedCount == 1 ? "is" : "are") still at their new location.")
            } else {
                statusLine("This run was deliberately undone. Nothing from it is currently in effect.")
            }
        case .clean:
            statusLine("The filesystem confirms every move this run recorded is in effect — its journal just never got the final record. Nothing to resume.")
        }

        HStack(spacing: 20) {
            // The honest union total (task 14, round 3, finding 4; round 4,
            // finding C) -- filesystem-confirmed moves plus done-recorded
            // ones the filesystem can't disprove, excluding anything it
            // actively shows reversed. Never collapses to zero just because
            // the volume can't be probed, and never overlaps what shows as
            // "remaining" below.
            stat("\(summary.reportedMovedCount)", "moved")
            if summary.classification == .interrupted {
                stat("\(summary.outstandingCount)", "remaining")
            }
            if summary.classification == .undone && summary.undoneCount > 0 {
                stat("\(summary.undoneCount)", "reversed")
            }
            if !summary.skipped.isEmpty {
                stat("\(summary.skipped.count)", "skipped")
            }
            if !summary.ambiguous.isEmpty {
                stat("\(summary.ambiguous.count)", "needs attention")
            }
        }

        if !summary.skipped.isEmpty {
            Text("Skipped: " +
                 summary.skipped.prefix(3).map { "\($0.from.lastPathComponent) (\($0.reason))" }.joined(separator: ", ") +
                 (summary.skipped.count > 3 ? ", and \(summary.skipped.count - 3) more." : "."))
                .font(.caption).foregroundStyle(.orange)
        }
        if !summary.ambiguous.isEmpty {
            Text("Unconfirmed: Fotosort can't tell whether these moves happened. Look at them yourself before resuming or undoing: " +
                 summary.ambiguous.prefix(3).compactMap { $0.to?.path }.joined(separator: ", ") +
                 (summary.ambiguous.count > 3 ? ", and \(summary.ambiguous.count - 3) more." : "."))
                .font(.caption).foregroundStyle(.red)
        }

        HStack {
            if run.canResume {
                // Disabled while any undo is in flight, not just one on this
                // row: `undoRun(_:)` opens its own `Journal` instance for
                // the journal it's reversing, independent of whatever
                // `Executor` a concurrent `resume(_:)` would open for the
                // same file -- two writers on one journal file with no
                // cross-instance locking. Safer to simply not offer Resume
                // until the in-flight undo (on this run or another) has
                // finished.
                Button("Resume") { model.resume(run) }
                    .disabled(model.isUndoing)
            }
            if summary.classification == .undone {
                // Deliberately not the emphasized/default action (task 14,
                // finding 2): the user chose to undo this, so re-applying it
                // must be a plain, opt-in button, not something that reads
                // as "the thing to do next".
                Button("Reapply This Run") { model.resume(run) }
                    .disabled(model.isUndoing)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            if summary.classification == .needsAttention {
                // The actionable next step this state actually has (task 14,
                // round 3, finding 6): reconnect the volume, then re-run the
                // same filesystem reconciliation to see if it now resolves.
                Button("Check Again") { model.reconcileRun(run) }
                    .disabled(model.isUndoing)
            }
            if run.canUndo {
                Button("Undo Everything", role: .destructive) { showUndoConfirm = true }
                    .disabled(model.isUndoing)
                    .confirmationDialog(
                        "Move \(summary.completedCount) file\(summary.completedCount == 1 ? "" : "s") back to their original locations?",
                        isPresented: $showUndoConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Undo Everything", role: .destructive) { model.undoRun(run) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This reverses every move this run made. Nothing is deleted either way.")
                    }
            }
            if alreadyDismissed {
                Text("Dismissed").font(.caption).foregroundStyle(.tertiary)
            } else if summary.classification == .needsAttention {
                // Task 14, round 4, finding B: this shape (volume answered,
                // specific files genuinely ambiguous) needs an exit too, or
                // it nags at every launch forever with no way out -- but
                // ambiguity must still never be dismissible by one
                // unconsidered click, so this is gated behind a confirmation
                // that names the files being set aside, not a bare button.
                // `run.canDismiss` is false here when nothing has reconciled
                // (`completedCount == 0`, the disconnected-drive shape), so
                // nothing renders in that case -- matching "Check Again"
                // being the only offered action there.
                if run.canDismiss {
                    Button("Set These Aside…") { showAmbiguousDismissConfirm = true }
                        .disabled(model.isUndoing)
                        .confirmationDialog(
                            "Set aside \(summary.ambiguous.count) ambiguous file\(summary.ambiguous.count == 1 ? "" : "s")?",
                            isPresented: $showAmbiguousDismissConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("Set Aside", role: .destructive) { model.dismissRun(run) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This stops Fotosort from flagging this run again, but does not resolve anything. Look at these files yourself: " +
                                 summary.ambiguous.prefix(3).compactMap { $0.to?.path }.joined(separator: ", ") +
                                 (summary.ambiguous.count > 3 ? ", and \(summary.ambiguous.count - 3) more." : "."))
                        }
                }
            } else if summary.classification == .interrupted {
                // Resume is the way forward, but someone who has rescanned
                // since needs an exit too, or this returns at every launch.
                Button("Set Aside…") { showInterruptedDismissConfirm = true }
                    .disabled(model.isUndoing)
                    .confirmationDialog("Leave this run unfinished?", isPresented: $showInterruptedDismissConfirm,
                                        titleVisibility: .visible) {
                        Button("Set Aside") { model.dismissRun(run) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("\(summary.outstandingCount.formatted()) file\(summary.outstandingCount == 1 ? "" : "s") will stay where \(summary.outstandingCount == 1 ? "it is" : "they are"). You can still resume or undo this run from Dismissed Runs.")
                    }
            } else if run.canDismiss {
                // The only way to make a terminal run stop resurfacing at
                // every launch (task 14, findings 1 and 3): the app never
                // deletes the journal, so this appends an acknowledgment
                // marker instead (`Journal.recordDismissal`) -- the run
                // stays reachable afterward under "Show Dismissed Runs"
                // (task 14, round 3, finding 2), not gone.
                Button("Dismiss") { model.dismissRun(run) }
                    .disabled(model.isUndoing)
            }
            if model.isUndoing {
                ProgressView().controlSize(.small)
            }
            Spacer()
        }
    }

    private func statusLine(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.headline).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
