import Foundation
import SwiptermKit

final class AppHostIntegration: HostIntegration {
    weak var sessionManager: TerminalSessionManager?

    private let store: ContainerStore
    private let settings: AppSettings
    private let fonts: ImportedFontStore
    #if DEBUG || SIDELOAD || TESTFLIGHT
        private let location: HostLocation
    #endif
    #if DEBUG || SIDELOAD
        private let jit: SwiptJIT
    #endif
    private let hostMounts: HostMountStore
    private let hostClipboard: HostClipboard
    private let pasteStaging: HostPasteStaging
    private let catalog: LinuxDistributionCatalogStore
    private let powerUsage: PowerUsageStore

    #if DEBUG || SIDELOAD
        init(
            store: ContainerStore,
            settings: AppSettings,
            fonts: ImportedFontStore,
            location: HostLocation,
            jit: SwiptJIT,
            hostMounts: HostMountStore,
            clipboard: HostClipboard,
            pasteStaging: HostPasteStaging,
            catalog: LinuxDistributionCatalogStore,
            powerUsage: PowerUsageStore
        ) {
            self.store = store
            self.settings = settings
            self.fonts = fonts
            self.location = location
            self.jit = jit
            self.hostMounts = hostMounts
            hostClipboard = clipboard
            self.pasteStaging = pasteStaging
            self.catalog = catalog
            self.powerUsage = powerUsage
        }
    #elseif TESTFLIGHT
        init(
            store: ContainerStore,
            settings: AppSettings,
            fonts: ImportedFontStore,
            location: HostLocation,
            hostMounts: HostMountStore,
            clipboard: HostClipboard,
            pasteStaging: HostPasteStaging,
            catalog: LinuxDistributionCatalogStore,
            powerUsage: PowerUsageStore
        ) {
            self.store = store
            self.settings = settings
            self.fonts = fonts
            self.location = location
            self.hostMounts = hostMounts
            hostClipboard = clipboard
            self.pasteStaging = pasteStaging
            self.catalog = catalog
            self.powerUsage = powerUsage
        }
    #else
        init(
            store: ContainerStore,
            settings: AppSettings,
            fonts: ImportedFontStore,
            hostMounts: HostMountStore,
            clipboard: HostClipboard,
            pasteStaging: HostPasteStaging,
            catalog: LinuxDistributionCatalogStore,
            powerUsage: PowerUsageStore
        ) {
            self.store = store
            self.settings = settings
            self.fonts = fonts
            self.hostMounts = hostMounts
            hostClipboard = clipboard
            self.pasteStaging = pasteStaging
            self.catalog = catalog
            self.powerUsage = powerUsage
        }
    #endif

    var clipboard: (any LinuxClipboard)? {
        hostClipboard
    }

    func prepareBoot(of system: LinuxSystem) -> HostBoot {
        #if DEBUG || SIDELOAD
            let commands = HostCommands(
                system: system,
                store: store,
                settings: settings,
                fonts: fonts,
                powerUsage: powerUsage,
                sessionManager: sessionManager,
                location: location,
                jit: jit,
                hostMounts: hostMounts,
                catalog: catalog
            )
        #elseif TESTFLIGHT
            let commands = HostCommands(
                system: system,
                store: store,
                settings: settings,
                fonts: fonts,
                powerUsage: powerUsage,
                sessionManager: sessionManager,
                location: location,
                hostMounts: hostMounts,
                catalog: catalog
            )
        #else
            let commands = HostCommands(
                system: system,
                store: store,
                settings: settings,
                fonts: fonts,
                powerUsage: powerUsage,
                sessionManager: sessionManager,
                hostMounts: hostMounts,
                catalog: catalog
            )
        #endif
        let savedMounts = hostMounts.savedMounts
        let bootMounts = HostMountStore.BootState()
        let clipboard = hostClipboard
        let pasteStaging = pasteStaging
        let hostMounts = hostMounts
        return HostBoot(
            prepare: { runtime in
                try HostPasteStaging.prepareHostDirectory()
                var mountedVirtioFS = false
                do {
                    try await runtime.mount(HostPasteStaging.hostDirectory, at: HostPasteStaging.guestDirectory, readOnly: true)
                    mountedVirtioFS = true
                } catch let error as LinuxError where error == .ENODEV {
                    try await runtime.fileSystem.createDirectory(
                        HostPasteStaging.guestDirectory,
                        permissions: 0o755,
                        withIntermediateDirectories: true
                    )
                }
                pasteStaging.attach(to: runtime, usesVirtioFS: mountedVirtioFS)
                do {
                    try await runtime.registerDevice(at: "/dev/clipboard", handler: ClipboardDevice(clipboard: clipboard))
                } catch let error as LinuxError where error == .ENODEV {}
                clipboard.attach(to: runtime)
                if !savedMounts.isEmpty {
                    await bootMounts.mount(savedMounts, on: runtime)
                }
                try await commands.register(on: runtime)
            },
            attach: { runtime in
                hostMounts.attach(runtime, state: bootMounts)
            }
        )
    }

    func runtimeDidStop(_ runtime: LinuxRuntime) {
        hostMounts.runtimeDidStop()
        hostClipboard.detach(from: runtime)
        pasteStaging.detach(from: runtime)
    }

    func activeContainerDidChange() {
        try! HostPasteStaging.removeAllFiles()
    }
}
