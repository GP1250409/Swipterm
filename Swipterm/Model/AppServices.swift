import Foundation

final class AppServices {
    let settings: AppSettings
    #if DEBUG || SIDELOAD || TESTFLIGHT
        let location: HostLocation
    #endif
    let pasteStaging = HostPasteStaging()
    let fonts: ImportedFontStore
    let catalog = LinuxDistributionCatalogStore()
    let containers: ContainerStore
    let powerUsage: PowerUsageStore
    let portForwarding: PortForwardingStore
    let system: LinuxSystem
    #if DEBUG || SIDELOAD
        let jit: SwiptJIT
    #endif

    init() {
        let database = AppDatabase.open()
        let preferences = PreferenceStore(database: database)
        let clipboard = HostClipboard()
        settings = AppSettings(store: preferences)
        #if DEBUG || SIDELOAD || TESTFLIGHT
            location = HostLocation(settings: settings)
        #endif
        fonts = ImportedFontStore(settings: settings)
        containers = ContainerStore(preferences: preferences, database: database)
        powerUsage = PowerUsageStore(database: database)
        portForwarding = PortForwardingStore(database: database)
        #if DEBUG || SIDELOAD
            jit = SwiptJIT(store: preferences)
        #endif
        #if DEBUG || SIDELOAD || TESTFLIGHT
            system = LinuxSystem(
                store: containers,
                settings: settings,
                location: location,
                clipboard: clipboard,
                pasteStaging: pasteStaging,
                catalog: catalog,
                powerUsage: powerUsage,
                portForwarding: portForwarding
            )
        #else
            system = LinuxSystem(
                store: containers,
                clipboard: clipboard,
                pasteStaging: pasteStaging,
                catalog: catalog,
                powerUsage: powerUsage,
                portForwarding: portForwarding
            )
        #endif
    }
}
