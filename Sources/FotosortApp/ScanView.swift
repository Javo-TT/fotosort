import SwiftUI

/// There is no file count for this scan (see `ScanProgress`'s doc comment),
/// so the progress indicator here is deliberately indeterminate — no
/// percentage, no bar filling toward a total, no ETA. Only what has actually
/// happened so far: files processed, current rate, elapsed time, and the
/// path currently being read.
struct ScanView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Reading your photos…").font(.title2.weight(.semibold))
                Spacer()
                ProgressView()
                    .controlSize(.small)
            }

            Text(rateSummary)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Text(model.progress.currentPath.isEmpty ? " " : model.progress.currentPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)

            HStack(spacing: 26) {
                stat(model.progress.processed.formatted(), "files read")
                stat(byteText, "scanned")
                stat(model.progress.unknownCamera.formatted(), "no camera info")
                stat(model.progress.mtimeDerived.formatted(), "date from file time")
                stat(model.progress.skipped.formatted(), "skipped")
                if model.progress.unreadable > 0 {
                    stat(model.progress.unreadable.formatted(), "can't be opened")
                        .foregroundStyle(.orange)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(model.progress.cameraCounts.sorted { $0.value > $1.value }, id: \.key) {
                        Text("\($0.key) · \($0.value.formatted())")
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.quaternary, in: Capsule())
                    }
                }
            }

            Text("There's no file count up front on a library this size, so this shows what's happened so far — not what's left or when it'll finish.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            HStack {
                Button("Cancel", role: .cancel) { model.cancelScan() }
                Text("Read-only so far — no file has been touched.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(minWidth: 720, minHeight: 420)
    }

    private var rateSummary: String {
        // h:mm:ss — this scan runs for hours, and "134:05" reads as nonsense.
        let elapsed = Duration.seconds(Int(model.progress.elapsedSeconds))
            .formatted(.time(pattern: .hourMinuteSecond))
        let rate = String(format: "%.0f", model.progress.filesPerSecond)
        return "\(rate) files/sec  ·  elapsed \(elapsed)"
    }

    private var byteText: String {
        ByteCountFormatter.string(fromByteCount: model.progress.bytes, countStyle: .file)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary).textCase(.uppercase)
        }
    }
}
