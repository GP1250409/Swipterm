import Perception
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(ContainerStore.self) private var store
    @Environment(AppSettings.self) private var settings
    #if DEBUG || SIDELOAD || TESTFLIGHT
        @Environment(HostLocation.self) private var location
    #endif
    let dismiss: () -> Void
    @State private var path: [ContainerRoute] = []
    @State private var isImportingContainer = false

    var body: some View {
        WithPerceptionTracking {
            #if DEBUG || SIDELOAD || TESTFLIGHT
                @Perception.Bindable var location = location
            #endif
            NavigationStackCompat(path: $path) {
                Form {
                    #if DEBUG || SIDELOAD || TESTFLIGHT
                        Section("Engine") {
                            #if DEBUG || SIDELOAD
                                JITRow()
                            #endif
                            caffeinateToggle
                        }
                    #endif
                    ContainerListSection {
                        path.append(.newContainer)
                    } onImport: {
                        isImportingContainer = true
                    } row: { container in
                        NavigationLinkCompat(value: ContainerRoute.container(container.id), path: $path) {
                            ContainerLabel(container: container)
                        }
                    } creationRow: { creation in
                        NavigationLinkCompat(value: ContainerRoute.creation(creation.id), path: $path) {
                            ContainerCreationLabel(creation: creation)
                        }
                    }
                    Section("Statistics") {
                        NavigationLink("Power Usage") {
                            PowerUsageView()
                        }
                    }
                    Section("Terminal") {
                        NavigationLink("Keyboard Shortcuts Bar") {
                            KeyboardShortcutOrderView(settings: settings)
                        }
                        NavigationLink("Ghostty Configuration") {
                            GhosttyConfigurationView(settings: settings)
                        }
                    }
                }
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .modifier(ContainerDestinationModifier(path: $path, dismissSettings: dismiss))
                .modifier(ContainerImporterModifier(isPresented: $isImportingContainer) { creation in
                    path.append(.creation(creation.id))
                })
                #if DEBUG || SIDELOAD || TESTFLIGHT
                .alert("No Location Access", isPresented: $location.isPresentingDeniedAlert) {
                    Button("Open Settings") {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    }
                    Button("OK", role: .cancel) {}
                }
                #endif
            }
            #if DEBUG || SIDELOAD || TESTFLIGHT
            .onAppear {
                location.isSettingsVisible = true
            }
            .onDisappear {
                location.isSettingsVisible = false
                location.isPresentingDeniedAlert = false
            }
            #endif
            .interactiveDismissDisabled(!store.exportProgress.isEmpty)
        }
    }

    #if DEBUG || SIDELOAD || TESTFLIGHT
        private var caffeinateToggle: some View {
            let isCaffeinateEnabled = settings.isCaffeinateEnabled
            return Toggle("Keep Running in Background", isOn: Binding {
                isCaffeinateEnabled
            } set: { isEnabled in
                location.setCaffeinateEnabled(isEnabled)
            })
        }
    #endif
}
