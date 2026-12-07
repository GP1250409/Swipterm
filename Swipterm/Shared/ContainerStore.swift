import Foundation
import GRDB
import Perception
import SwiptermKit

nonisolated enum ContainerOccupancy: Equatable, Sendable {
    case mounted(path: String, readOnly: Bool)
    case entered
    case exporting
}

nonisolated enum ContainerError: LocalizedError {
    case busy(String)
    case active(String)
    case readOnly(String)
    case notMounted(String)
    case noMachine
    case halted

    var errorDescription: String? {
        switch self {
        case let .busy(name):
            String(localized: "\(name) is in use.")
        case let .active(name):
            String(localized: "\(name) is the active container.")
        case let .readOnly(name):
            String(localized: "\(name) is mounted read-only; unmount it first.")
        case let .notMounted(name):
            String(localized: "\(name) isn’t mounted.")
        case .noMachine:
            String(localized: "No container is running.")
        case .halted:
            String(localized: "The container stopped unexpectedly.")
        }
    }
}

nonisolated struct ContainerReadiness: Sendable {
    let kernel: ContainerKernel
    let kernels: [String]
    let hasInit: Bool
    let hasDefaultUser: Bool
    let release: OSRelease?

    var isReady: Bool {
        kernel.isInstalled(in: kernels) && hasInit && hasDefaultUser
    }
}

nonisolated struct ContainerSetup: Codable, Equatable, Sendable {
    var password: String?
    var software: ContainerSoftware
}

nonisolated struct ContainerMetadata: Codable, Equatable, Sendable {
    let name: String
    var distributionID: String?
    let installedAt: Date
    var defaultUser: String
    var setupCompleted: Bool
    var setup: ContainerSetup?
    var kernel: ContainerKernel?

    var effectiveKernel: ContainerKernel {
        kernel ?? .container
    }

    var distribution: LinuxDistribution? {
        distributionID.flatMap(LinuxDistribution.init(rawValue:))
    }

    var completed: ContainerMetadata {
        var metadata = self
        metadata.setupCompleted = true
        metadata.setup = nil
        return metadata
    }
}

private nonisolated struct ContainerRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "containers"

    var id: String
    var name: String
    var distributionID: String?
    var installedAt: Date
    var defaultUser: String
    var setupCompleted: Bool
    var setup: ContainerSetup?
    var kernel: ContainerKernel?

    init(_ container: LinuxContainer) {
        id = container.id
        name = container.metadata.name
        distributionID = container.metadata.distributionID
        installedAt = container.metadata.installedAt
        defaultUser = container.metadata.defaultUser
        setupCompleted = container.metadata.setupCompleted
        setup = container.metadata.setup
        kernel = container.metadata.kernel
    }

    var container: LinuxContainer {
        LinuxContainer(id: id, metadata: ContainerMetadata(
            name: name,
            distributionID: distributionID,
            installedAt: installedAt,
            defaultUser: defaultUser,
            setupCompleted: setupCompleted,
            setup: setup,
            kernel: kernel
        ))
    }
}

nonisolated struct LinuxContainer: Identifiable, Equatable, Sendable {
    let id: String
    var metadata: ContainerMetadata

    static func sanitizedName(_ raw: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let cleaned = String(raw.lowercased().map { allowed.contains($0) ? $0 : "-" })
        let collapsed = cleaned
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "linux" : String(collapsed.prefix(63)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

@Perceptible
final class ContainerStore {
    private struct Attachment {
        let disk: LinuxDisk
        var mountPath: String?
        var users = 0
    }

    private(set) var containers: [LinuxContainer] = []
    private(set) var creations: [ContainerCreation] = []
    private(set) var activeContainerID: String? {
        didSet {
            if let activeContainerID {
                preferences.set(activeContainerID, for: Self.activeContainerKey)
            } else {
                preferences.remove(Self.activeContainerKey)
            }
        }
    }

    private(set) var exportProgress: [String: Double] = [:]
    private var attachments: [String: Attachment] = [:]
    private var transitions: Set<String> = []
    @PerceptionIgnored var runtime: LinuxRuntime?
    @PerceptionIgnored private var pendingTrashRemoval: Task<Void, Never>?
    @PerceptionIgnored private let preferences: PreferenceStore
    @PerceptionIgnored private let database: DatabaseQueue

    init(preferences: PreferenceStore, database: DatabaseQueue) {
        self.preferences = preferences
        self.database = database
    }

    var activeContainer: LinuxContainer? {
        containers.first { $0.id == activeContainerID }
    }

    func occupancy(of id: String) -> ContainerOccupancy? {
        if exportProgress[id] != nil {
            return .exporting
        }
        guard let attachment = attachments[id] else {
            return transitions.contains(id) ? .entered : nil
        }
        if let path = attachment.mountPath {
            return .mounted(path: path, readOnly: attachment.disk.isReadOnly)
        }
        return .entered
    }

    func load() async -> [ContainerCreation.Job] {
        let legacy = await Task.detached {
            try! FileManager.default.createDirectory(at: Self.containersDirectoryURL, withIntermediateDirectories: true)
            Self.moveToTrash(Self.exportDirectoryURL)
            Self.migrateLegacyRoot()
            return Self.legacyRecords()
        }.value
        var (stored, jobs) = try! await database.write { db in
            for container in legacy.containers {
                try ContainerRecord(container).insert(db, onConflict: .ignore)
            }
            for job in legacy.jobs {
                try job.insert(db, onConflict: .ignore)
            }
            let stored = try ContainerRecord.order(Column("installedAt")).fetchAll(db).map(\.container)
            _ = try ContainerCreation.Job.filter(keys: stored.map(\.id)).deleteAll(db)
            return try (stored, ContainerCreation.Job.fetchAll(db))
        }
        let migrated = legacy.containers.map(\.id) + legacy.jobs.map(\.id)
        if !migrated.isEmpty {
            preferences.set(Array(Set(legacyGuestMetadata + migrated)), for: Self.legacyGuestMetadataKey)
        }
        let containerIDs = stored.map(\.id)
        let jobIDs = jobs.map(\.id)
        let missing = await Task.detached {
            for url in legacy.files {
                try! FileManager.default.removeItem(at: url)
            }
            return Self.reconcile(containers: containerIDs, jobs: jobIDs)
        }.value
        if !missing.isEmpty {
            _ = try! await database.write { try ContainerRecord.deleteAll($0, keys: missing) }
            stored.removeAll { missing.contains($0.id) }
        }
        emptyTrash()
        containers = stored.filter(\.metadata.setupCompleted)
        let storedID = preferences.value(String.self, for: Self.activeContainerKey)
        activeContainerID = containers.contains { $0.id == storedID } ? storedID : containers.first?.id
        return jobs + stored.filter { !$0.metadata.setupCompleted }.map { ContainerCreation.Job(id: $0.id, source: nil, metadata: $0.metadata) }
    }

    func activate(_ id: String?) {
        activeContainerID = id
    }

    func add(_ creation: ContainerCreation) {
        creations.append(creation)
    }

    func remove(_ creation: ContainerCreation) {
        creations.removeAll { $0 === creation }
    }

    func register(_ container: LinuxContainer) {
        containers.append(container)
    }

    func update(_ container: LinuxContainer) {
        try! database.write { try ContainerRecord(container).save($0) }
        containers = containers.map { $0.id == container.id ? container : $0 }
    }

    func save(_ job: ContainerCreation.Job) {
        try! database.write { try job.save($0) }
    }

    func job(_ id: String) -> ContainerCreation.Job? {
        try! database.read { try ContainerCreation.Job.fetchOne($0, key: id) }
    }

    func install(_ job: ContainerCreation.Job) {
        try! database.write { db in
            try ContainerRecord(LinuxContainer(id: job.id, metadata: job.metadata!)).save(db)
            _ = try ContainerCreation.Job.deleteOne(db, key: job.id)
        }
    }

    func discard(_ id: String) {
        try! database.write { db in
            _ = try ContainerCreation.Job.deleteOne(db, key: id)
            _ = try ContainerRecord.deleteOne(db, key: id)
        }
        didRemoveLegacyGuestMetadata(id)
    }

    func hasLegacyGuestMetadata(_ id: String) -> Bool {
        legacyGuestMetadata.contains(id)
    }

    func didRemoveLegacyGuestMetadata(_ id: String) {
        let remaining = legacyGuestMetadata.filter { $0 != id }
        if remaining.isEmpty {
            preferences.remove(Self.legacyGuestMetadataKey)
        } else {
            preferences.set(remaining, for: Self.legacyGuestMetadataKey)
        }
    }

    private var legacyGuestMetadata: [String] {
        preferences.value([String].self, for: Self.legacyGuestMetadataKey) ?? []
    }

    func createBlank(name: String, user: String, kernel: ContainerKernel = .swipterm) async throws -> LinuxContainer {
        let metadata = ContainerMetadata(
            name: name,
            distributionID: nil,
            installedAt: Date(),
            defaultUser: user,
            setupCompleted: true,
            setup: nil,
            kernel: kernel
        )
        let container = LinuxContainer(id: UUID().uuidString, metadata: metadata)
        let root = Self.rootURL(for: container.id)
        try await Task.detached {
            try await LinuxRootImageBuilder(root: root).finish()
        }.value
        update(container)
        containers.append(container)
        return container
    }

    func delete(_ container: LinuxContainer) throws {
        guard occupancy(of: container.id) == nil else {
            throw ContainerError.busy(container.metadata.name)
        }
        containers.removeAll { $0.id == container.id }
        discard(container.id)
        Self.moveToTrash(Self.rootURL(for: container.id))
        emptyTrash()
    }

    func export(_ container: LinuxContainer, prepare: () async throws -> Void = {}) async throws -> URL {
        guard occupancy(of: container.id) == nil else {
            throw ContainerError.busy(container.metadata.name)
        }
        exportProgress[container.id] = 0
        defer {
            exportProgress[container.id] = nil
        }
        try await prepare()
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: Self.exportDirectoryURL, withIntermediateDirectories: true)
        let archiveURL = Self.exportDirectoryURL.appendingPathComponent("\(container.metadata.name).tar.gz")
        let id = container.id
        let metadata = try JSONEncoder().encode(container.metadata)
        try await LinuxRootImage.export(from: Self.rootURL(for: id), to: archiveURL, adding: [Self.archiveMetadataPath: metadata]) { fraction in
            Task { @MainActor in
                if self.exportProgress[id] != nil {
                    self.exportProgress[id] = fraction
                }
            }
        }
        return archiveURL
    }

    func readiness(of container: LinuxContainer) async throws -> ContainerReadiness {
        guard occupancy(of: container.id) == nil, container.id != activeContainerID else {
            throw ContainerError.busy(container.metadata.name)
        }
        let user = container.metadata.defaultUser
        let kernel = container.metadata.effectiveKernel
        return try await Task.detached {
            let root = Self.rootURL(for: container.id)
            let accounts = try LinuxRootImage.contents(of: "/etc/passwd", at: root).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return try ContainerReadiness(
                kernel: kernel,
                kernels: LinuxRootImage.installedKernels(at: root),
                hasInit: Self.hasSystemInit { try LinuxRootImage.contents(of: $0, at: root) },
                hasDefaultUser: accounts.split(separator: "\n").contains { $0.hasPrefix(user + ":") },
                release: Self.osRelease { try LinuxRootImage.contents(of: $0, at: root) }
            )
        }.value
    }

    func mount(_ container: LinuxContainer, at path: String, readOnly: Bool) async throws {
        try await transition(container) {
            if let attachment = attachments[container.id] {
                guard attachment.mountPath == nil else {
                    throw ContainerError.busy(container.metadata.name)
                }
                guard readOnly || !attachment.disk.isReadOnly else {
                    throw ContainerError.readOnly(container.metadata.name)
                }
                try await attachment.disk.mount(at: path)
            } else {
                let disk = try await attach(container.id, readOnly: readOnly)
                do {
                    try await disk.mount(at: path)
                } catch {
                    try? await disk.detach()
                    attachments[container.id] = nil
                    throw error
                }
            }
            attachments[container.id]?.mountPath = path
        }
    }

    func unmount(_ container: LinuxContainer) async throws {
        try await transition(container) {
            guard let attachment = attachments[container.id], let path = attachment.mountPath else {
                throw ContainerError.notMounted(container.metadata.name)
            }
            if attachment.users == 0 {
                try await attachment.disk.detach()
                attachments[container.id] = nil
            } else {
                try await attachment.disk.unmount(at: path)
                attachments[container.id]?.mountPath = nil
            }
        }
    }

    func container(mountedAt path: String) -> LinuxContainer? {
        containers.first { attachments[$0.id]?.mountPath == path }
    }

    func withDisk<Result>(
        id: String,
        name: String,
        _ body: (LinuxDisk) async throws -> Result
    ) async throws -> Result {
        guard !transitions.contains(id), exportProgress[id] == nil else {
            throw ContainerError.busy(name)
        }
        if let attachment = attachments[id] {
            guard !attachment.disk.isReadOnly else {
                throw ContainerError.readOnly(name)
            }
        } else {
            transitions.insert(id)
            defer { transitions.remove(id) }
            _ = try await attach(id, readOnly: false)
        }
        let disk = attachments[id]!.disk
        attachments[id]!.users += 1
        do {
            let result = try await body(disk)
            await release(disk, of: id)
            return result
        } catch {
            await release(disk, of: id)
            throw error
        }
    }

    private func release(_ disk: LinuxDisk, of id: String) async {
        guard attachments[id]?.disk === disk else { return }
        attachments[id]!.users -= 1
        guard attachments[id]!.users == 0, attachments[id]!.mountPath == nil else { return }
        attachments[id] = nil
        transitions.insert(id)
        try? await disk.detach()
        transitions.remove(id)
    }

    func runtimeDidStop() {
        runtime = nil
        attachments.removeAll()
    }

    func emptyTrash(after teardown: Task<Void, Never>? = nil) {
        let previous = pendingTrashRemoval
        pendingTrashRemoval = Task.detached(priority: .utility) {
            await teardown?.value
            await previous?.value
            for directory in [Self.containersDirectoryURL, FileManager.default.temporaryDirectory] {
                for item in Self.items(in: directory, withPrefix: Self.trashPrefix) {
                    try! FileManager.default.removeItem(at: item)
                }
            }
        }
    }

    private func attach(_ id: String, readOnly: Bool) async throws -> LinuxDisk {
        guard let runtime else {
            throw ContainerError.noMachine
        }
        let disk = try await runtime.attachDisk(root: Self.rootURL(for: id), readOnly: readOnly)
        guard self.runtime === runtime else {
            throw ContainerError.noMachine
        }
        attachments[id] = Attachment(disk: disk)
        return disk
    }

    private func transition(_ container: LinuxContainer, _ body: () async throws -> Void) async throws {
        guard container.id != activeContainerID else {
            throw ContainerError.active(container.metadata.name)
        }
        guard !transitions.contains(container.id), exportProgress[container.id] == nil else {
            throw ContainerError.busy(container.metadata.name)
        }
        transitions.insert(container.id)
        defer { transitions.remove(container.id) }
        try await body()
    }

    nonisolated static let archiveMetadataPath = "/etc/swipterm-container.json"
    private nonisolated static let activeContainerKey = "activeContainer"
    private nonisolated static let legacyGuestMetadataKey = "legacyGuestMetadata"
    private nonisolated static let installPrefix = ".installing."
    private nonisolated static let trashPrefix = ".trash."

    private nonisolated static var containersDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Containers", isDirectory: true)
    }

    private nonisolated static var exportDirectoryURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SwiptermExports", isDirectory: true)
    }

    nonisolated static func rootURL(for id: String) -> URL {
        containersDirectoryURL.appendingPathComponent(id, isDirectory: true)
    }

    nonisolated static func installDirectoryURL(for id: String) -> URL {
        containersDirectoryURL.appendingPathComponent(installPrefix + id, isDirectory: true)
    }

    nonisolated static func dataSize(of container: LinuxContainer) -> Int64 {
        let enumerator = FileManager.default.enumerator(
            at: rootURL(for: container.id),
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey]
        )!
        var size: Int64 = 0
        for case let url as URL in enumerator {
            size += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return size
    }

    nonisolated static func moveToTrash(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let trashURL = url.deletingLastPathComponent()
            .appendingPathComponent(trashPrefix + UUID().uuidString, isDirectory: true)
        try! fm.moveItem(at: url, to: trashURL)
    }

    nonisolated static func osRelease(read: (String) throws -> Data?) throws -> OSRelease? {
        for path in ["/etc/os-release", "/usr/lib/os-release"] {
            if let data = try read(path) {
                return OSRelease(String(decoding: data, as: UTF8.self))
            }
        }
        return nil
    }

    nonisolated static func hasSystemInit(read: (String) throws -> Data?) throws -> Bool {
        guard let initBinary = try read("/sbin/init") else { return false }
        for path in ["/bin/busybox", "/usr/bin/busybox"] {
            if try read(path) == initBinary {
                return try read("/sbin/openrc") != nil || read("/usr/bin/openrc") != nil
            }
        }
        return true
    }

    private nonisolated static func migrateLegacyRoot() {
        let fm = FileManager.default
        for item in items(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], withPrefix: ".Root.") {
            try! fm.removeItem(at: item)
        }
        let legacyRootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Root", isDirectory: true)
        guard fm.fileExists(atPath: legacyRootURL.path) else { return }
        try! fm.moveItem(at: legacyRootURL, to: rootURL(for: UUID().uuidString))
    }

    private nonisolated static func legacyRecords() -> (containers: [LinuxContainer], jobs: [ContainerCreation.Job], files: [URL]) {
        var containers: [LinuxContainer] = []
        var jobs: [ContainerCreation.Job] = []
        var files: [URL] = []
        for url in items(in: containersDirectoryURL, withPrefix: "") where !url.lastPathComponent.hasPrefix(trashPrefix) {
            if url.lastPathComponent.hasPrefix(installPrefix) {
                let jobURL = url.appendingPathComponent("job.json")
                let metadataURL = url.appendingPathComponent("metadata.json")
                guard FileManager.default.fileExists(atPath: jobURL.path) else { continue }
                var object = try! JSONSerialization.jsonObject(with: Data(contentsOf: jobURL)) as! [String: Any]
                if let source = object["source"].flatMap(AppDatabase.legacyCatalogSource) {
                    object["source"] = source
                }
                let job = try! JSONDecoder().decode(ContainerCreation.Job.self, from: JSONSerialization.data(withJSONObject: object))
                let metadata = (try? Data(contentsOf: metadataURL)).flatMap { try? JSONDecoder().decode(ContainerMetadata.self, from: $0) }
                jobs.append(ContainerCreation.Job(id: job.id, source: job.source, metadata: metadata ?? job.metadata))
                files += [jobURL, metadataURL].filter { FileManager.default.fileExists(atPath: $0.path) }
            } else {
                let metadataURL = url.appendingPathComponent("swipterm-machine.json")
                guard let data = try? Data(contentsOf: metadataURL),
                      let metadata = try? JSONDecoder().decode(ContainerMetadata.self, from: data)
                else { continue }
                containers.append(LinuxContainer(id: url.lastPathComponent, metadata: metadata))
                files.append(metadataURL)
            }
        }
        return (containers, jobs, files)
    }

    private nonisolated static func reconcile(containers: [String], jobs: [String]) -> [String] {
        for url in items(in: containersDirectoryURL, withPrefix: "") where !url.lastPathComponent.hasPrefix(trashPrefix) {
            let name = url.lastPathComponent
            let id = name.hasPrefix(installPrefix) ? String(name.dropFirst(installPrefix.count)) : name
            if !jobs.contains(id), name.hasPrefix(installPrefix) || !containers.contains(id) {
                moveToTrash(url)
            }
        }
        let missing = containers.filter { !LinuxRootImage.isInstalled(at: rootURL(for: $0)) }
        for id in missing {
            moveToTrash(rootURL(for: id))
        }
        return missing
    }

    private nonisolated static func items(in directory: URL, withPrefix prefix: String) -> [URL] {
        try! FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
    }
}
