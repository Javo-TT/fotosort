import SwiftUI

struct ChooseFolderView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Text("Fotosort").font(.largeTitle.weight(.semibold))
            Text("Sorts a photo library into folders by year, month and camera, or by year with names from the date each photo was taken. You review the whole plan before anything moves.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
            Button("Choose Library Folder…") { model.chooseFolder() }
                .keyboardShortcut(.defaultAction)
            if let errorMessage = model.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            // Task 14, round 4, finding A: the only other route to
            // `RecoveryView` is the automatic launch check, which never
            // surfaces a run once every one of them has been dismissed --
            // the expected steady state, since dismissal exists to stop the
            // nag. Without this, a dismissed run (and "Show Dismissed
            // Runs" alongside it) becomes permanently unreachable. Always
            // shown, not gated on any journal check, so reaching it never
            // requires a filesystem probe at this screen.
            Button("Previous Runs…") { model.openRecovery() }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .font(.callout)
        }
        .padding(48)
        .frame(minWidth: 520, minHeight: 320)
    }
}
