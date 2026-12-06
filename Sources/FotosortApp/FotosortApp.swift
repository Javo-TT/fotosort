import SwiftUI

@main
struct FotosortApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("Fotosort") {
            Group {
                switch model.phase {
                case .recovery: RecoveryView()
                case .chooseFolder: ChooseFolderView()
                case .scanning: ScanView()
                case .review: PlanReviewView()
                case .applying, .finished: ApplyView()
                }
            }
            .environment(model)
            // Checked once, on the app's very first appearance: journals
            // from a run that never finished are only meaningful to look
            // for at launch, not on every phase transition afterward.
            .task { model.checkForPreviousRuns() }
        }
        .windowResizability(.contentSize)
        .commands {
            // Only where choosing is the next step; the review screen asks
            // before discarding a plan, through its own button.
            CommandGroup(replacing: .newItem) {
                Button("Choose Library Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o")
                    .disabled(model.phase != .chooseFolder)
                Button("Previous Runs…") { model.openRecovery() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.phase != .chooseFolder)
            }
        }
    }
}
