import SwiptermKit

protocol HostIntegration: AnyObject {
    var clipboard: (any LinuxClipboard)? { get }
    func prepareBoot(of system: LinuxSystem) -> HostBoot
    func runtimeDidStop(_ runtime: LinuxRuntime)
    func activeContainerDidChange()
}

struct HostBoot {
    let prepare: @Sendable (LinuxRuntime) async throws -> Void
    let attach: (LinuxRuntime) -> Void
}
