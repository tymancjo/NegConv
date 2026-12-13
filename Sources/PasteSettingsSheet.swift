import SwiftUI

struct PasteSettingsSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model

        VStack(alignment: .leading, spacing: 14) {
            Text("Paste Settings").font(.headline)

            PasteOptionsForm(options: $model.pasteOptions)

            HStack {
                Button("Cancel", role: .cancel) { model.isPasteSheetShown = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Paste to All \(model.files.count) Frames") { model.pasteSettings(toAll: true) }
                Button("Paste") { model.pasteSettings(toAll: false) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 420)
    }
}
