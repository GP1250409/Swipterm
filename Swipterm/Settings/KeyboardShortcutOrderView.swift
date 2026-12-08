import Perception
import SwiftUI

struct KeyboardShortcutOrderView: View {
    let settings: AppSettings
    @State private var page: KeyboardShortcutOrder.Page = .standard

    var body: some View {
        WithPerceptionTracking {
            let keys = settings.keyboardShortcutOrder.keys(on: page)
            List {
                Picker("Shortcut Page", selection: $page) {
                    Text("Standard Keys").tag(KeyboardShortcutOrder.Page.standard)
                    Text("Function Keys").tag(KeyboardShortcutOrder.Page.function)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

                Section {
                    ForEach(keys, id: \.self) { key in
                        Text(verbatim: key)
                    }
                    .onMove(perform: move)
                } footer: {
                    Text("Tap Edit and drag to reorder. The Fn and ABC buttons stay at the start of their pages.")
                }

                Section {
                    Button("Reset Key Order for This Page") {
                        save([], on: page)
                    }
                    .disabled(keys == page.defaultKeys)
                }
            }
            .navigationTitle("Keyboard Shortcuts Bar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { EditButton() }
        }
    }

    private func move(from source: IndexSet, to destination: Int) {
        var keys = settings.keyboardShortcutOrder.keys(on: page)
        keys.move(fromOffsets: source, toOffset: destination)
        save(keys, on: page)
    }

    private func save(_ keys: [String], on page: KeyboardShortcutOrder.Page) {
        var order = settings.keyboardShortcutOrder
        order.setKeys(keys, on: page)
        settings.keyboardShortcutOrder = order
    }
}
