import Foundation
import GRDB
import Perception
import SwiptermKit

@Perceptible
final class ContainerCreation: Identifiable {
    nonisolated enum Request: Sendable {
        struct Creation: Sendable {
            enum Source: Sendable {
                case catalog(LinuxReleaseImage)
                case localArchive(URL)
                case remoteArchive(URL)
                case image(OCIReference)
            }

            let source: Source
            let containerName: String
            let user: String
            let password: String?
            let software: ContainerSoftware
            let kernel: ContainerKernel
        }

        case create(Creation)
        case importArchive(URL)
    }

    nonisolated struct Job: Codable, Sendable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "container_jobs"

        enum Source: Codable, Sendable {
            case catalog(LinuxReleaseImage)
            case remoteArchive(URL)
            case localArchive(bookmark: Data, name: String)
            case image(OCIReference)

            var displayName: String {
                switch self {
                case let .catalog(release):
                    release.displayTitle
                case let .remoteArchive(url):
                    url.lastPathComponent
                case let .localArchive(_, name):
                    name
                case let .image(reference):
                    reference.description
                }
            }
        }

        let id: String
        let source: Source?
        let metadata: ContainerMetadata?
    }

    enum State: Equatable {
        case running
        case failed(String)
        case finished(LinuxContainer)
    }

    private nonisolated enum Failure: LocalizedError {
        case missingInit
        case missingKernel
        case exited(Int32)
        case signaled(Int32)
        case notContainer

        var errorDescription: String? {
            switch self {
            case .notContainer:
                String(localized: "This archive isn’t a Swipterm container.")
            case .missingInit:
                String(localized: "This system has no init system.")
            case .missingKernel:
                String(localized: "No Linux kernel was found in this archive.")
            case let .exited(code):
                String(localized: "Initialization failed with exit status \(code).")
            case let .signaled(signal):
                String(localized: "Initialization was terminated by signal \(signal).")
            }
        }
    }

    private nonisolated enum RootContent {
        case archive(URL)
        case imageArchive(URL)
        case layers([LinuxRootLayer])

        @concurrent
        static func classify(_ archive: URL) async throws -> Self {
            let reader = try LinuxArchiveReader(contentsOf: archive)
            while let entry = try reader.next() {
                try Task.checkCancellation()
                let components = entry.name.split(separator: "/").filter { $0 != "." }
                guard let first = components.first else { continue }
                if components.count == 1, entry.type != .directory, ["oci-layout", "index.json", "manifest.json"].contains(first) {
                    return .imageArchive(archive)
                }
                if ["bin", "etc", "sbin", "usr", "var"].contains(first) {
                    return .archive(archive)
                }
            }
            return .archive(archive)
        }
    }

    private static let outputDrainTimeout: TimeInterval = 1

    let id: String
    let name: String
    let activatesWhenFinished: Bool
    private(set) var state = State.running
    private(set) var attempt = 0
    private(set) var console = ConsoleBuffer()

    @PerceptionIgnored private var job: Job
    @PerceptionIgnored private let store: ContainerStore
    @PerceptionIgnored private let system: LinuxSystem
    @PerceptionIgnored private var task: Task<Void, Never>?
    @PerceptionIgnored private var terminal: LinuxTerminal?
    @PerceptionIgnored private var terminalSize = LinuxTerminal.Size(columns: 40, rows: 24)

    init(job: Job, name: String, store: ContainerStore, system: LinuxSystem) {
        id = job.id
        self.name = name
        self.job = job
        self.store = store
        self.system = system
        activatesWhenFinished = store.containers.isEmpty
    }

    convenience init(request: Request, store: ContainerStore, system: LinuxSystem) throws {
        let source: Job.Source
        let metadata: ContainerMetadata?
        let name: String
        switch request {
        case let .create(creation):
            var release: LinuxReleaseImage?
            switch creation.source {
            case let .catalog(catalogRelease):
                source = .catalog(catalogRelease)
                release = catalogRelease
            case let .remoteArchive(url):
                source = .remoteArchive(url)
            case let .image(reference):
                source = .image(reference)
            case let .localArchive(url):
                source = try .localArchive(
                    bookmark: url.withSecurityScopedAccess { try url.bookmarkData(options: .minimalBookmark) },
                    name: url.lastPathComponent
                )
            }
            name = creation.containerName
            metadata = ContainerMetadata(
                name: creation.containerName,
                distributionID: release?.distribution.rawValue,
                installedAt: Date(),
                defaultUser: creation.user,
                setupCompleted: false,
                setup: ContainerSetup(password: creation.password, software: creation.software),
                kernel: creation.kernel
            )
        case let .importArchive(url):
            source = try .localArchive(
                bookmark: url.withSecurityScopedAccess { try url.bookmarkData(options: .minimalBookmark) },
                name: url.lastPathComponent
            )
            name = url.deletingPathExtension().lastPathComponent
            metadata = nil
        }
        let job = Job(id: UUID().uuidString, source: source, metadata: metadata)
        store.save(job)
        if case let .create(creation) = request, let ssh = creation.software.ssh {
            system.portForwarding.setForwarding(true, for: LinuxPort(.tcp, UInt16(ssh.port)), in: job.id)
        }
        self.init(job: job, name: name, store: store, system: system)
    }

    func start() {
        attempt += 1
        console = ConsoleBuffer()
        console.resize(columns: terminalSize.columns)
        state = .running
        system.guestActivityDidChange()
        let console = console
        task = Task {
            do {
                let container = try await run(console: console)
                guard !Task.isCancelled else { return }
                console.close()
                state = .finished(container)
                store.register(container)
                store.remove(self)
                if activatesWhenFinished {
                    system.activate(container)
                }
            } catch {
                guard !Task.isCancelled else { return }
                console.appendError(error.localizedDescription)
                console.close()
                state = .failed(error.localizedDescription)
            }
            system.guestActivityDidChange()
        }
    }

    func cancel() {
        let task = task
        task?.cancel()
        terminal?.close()
        console.close()
        store.remove(self)
        store.discard(id)
        system.portForwarding.removeAll(in: id)
        system.guestActivityDidChange()
        let id = id
        store.emptyTrash(after: Task {
            await task?.value
            ContainerStore.moveToTrash(ContainerStore.installDirectoryURL(for: id))
            ContainerStore.moveToTrash(ContainerStore.rootURL(for: id))
        })
    }

    func completion() async -> State {
        await task?.value
        return state
    }

    func resizeTerminal(columns: UInt16, rows: UInt16) {
        terminalSize = LinuxTerminal.Size(columns: columns, rows: rows)
        terminal?.resize(terminalSize)
        console.resize(columns: columns)
    }

    private func run(console: ConsoleBuffer) async throws -> LinuxContainer {
        var metadata: ContainerMetadata
        if let source = job.source {
            let root = ContainerStore.rootURL(for: id)
            if !LinuxRootImage.isInstalled(at: root) {
                let directory = ContainerStore.installDirectoryURL(for: id)
                let imageURL = directory.appendingPathComponent("root", isDirectory: true)
                if !LinuxRootImage.isInstalled(at: imageURL) {
                    try await buildImage(from: source, at: imageURL, console: console)
                }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: imageURL, to: root)
                ContainerStore.moveToTrash(directory)
                store.emptyTrash()
            }
            let installed = store.job(id)!
            store.install(installed)
            job = Job(id: id, source: nil, metadata: installed.metadata)
            metadata = installed.metadata!
        } else {
            metadata = job.metadata!
        }
        if !metadata.setupCompleted {
            try await provision(&metadata, console: console)
        }
        return LinuxContainer(id: id, metadata: metadata)
    }

    private func buildImage(from source: Job.Source, at imageURL: URL, console: ConsoleBuffer) async throws {
        let directory = imageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let content: RootContent
        switch source {
        case let .catalog(release):
            switch release.payload {
            case let .archive(url):
                content = try await fetchArchive(named: url.lastPathComponent, into: directory) { destination in
                    console.appendStep(String(localized: "Downloading Image"))
                    try await self.download(url, to: destination, name: url.host!, console: console)
                }
            case let .image(reference):
                content = try await .layers(pullImage(reference, into: directory, console: console))
            }
        case let .remoteArchive(url):
            content = try await fetchArchive(named: url.lastPathComponent, into: directory) { destination in
                console.appendStep(String(localized: "Downloading Archive"))
                try await self.download(url, to: destination, name: url.host!, console: console)
            }
        case let .localArchive(bookmark, name):
            content = try await fetchArchive(named: name, into: directory) { destination in
                console.appendStep(String(localized: "Copying Archive"))
                try await Task.detached {
                    var isStale = false
                    let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
                    let partial = destination.appendingPathExtension("partial")
                    try? FileManager.default.removeItem(at: partial)
                    try url.withSecurityScopedAccess {
                        try FileManager.default.copyItem(at: url, to: partial)
                    }
                    try FileManager.default.moveItem(at: partial, to: destination)
                }.value
            }
        case let .image(reference):
            content = try await .layers(pullImage(reference, into: directory, console: console))
        }
        try Task.checkCancellation()

        console.appendStep(String(localized: "Extracting Archive"))
        let builder = try LinuxRootImageBuilder(root: imageURL)
        try await unpack(nil, console: console) { progress in
            switch content {
            case let .archive(url):
                try await builder.add(.archive(at: url), progress: progress)
            case let .imageArchive(url):
                _ = try await builder.addImageArchive(at: url, progress: progress)
            case let .layers(layers):
                try await builder.addLayers(layers, progress: progress)
            }
        }
        try Task.checkCancellation()
        var metadata: ContainerMetadata
        if let jobMetadata = job.metadata, !jobMetadata.setupCompleted {
            metadata = jobMetadata
            try builder.prepareContainerTemplate()
            let release = try ContainerStore.osRelease(read: builder.contents(of:))
            let distribution = release?.distribution
            try distribution?.prepareRoot(builder, metadata: metadata)
            guard try distribution?.installsInit == true || ContainerStore.hasSystemInit(read: builder.contents(of:)) else {
                throw Failure.missingInit
            }
            if metadata.distributionID == nil {
                metadata.distributionID = distribution?.rawValue
            }
            if metadata.effectiveKernel != .swipterm, try !Self.hasKernel(in: builder) {
                switch distribution?.kernelSource ?? KernelSource.none {
                case .host:
                    try await installKernel(distribution!, release: release!, into: builder, directory: directory, console: console)
                case .container:
                    break
                case .bundled, .none:
                    throw Failure.missingKernel
                }
            }
        } else {
            guard let exported = try builder.contents(of: ContainerStore.archiveMetadataPath) else {
                throw Failure.notContainer
            }
            metadata = try JSONDecoder().decode(ContainerMetadata.self, from: exported)
            try builder.remove(ContainerStore.archiveMetadataPath)
        }
        try Task.checkCancellation()
        store.save(Job(id: id, source: job.source, metadata: metadata))

        console.appendStep(String(localized: "Writing Disk"))
        try await builder.finish()
        try Task.checkCancellation()
    }

    private func fetchArchive(
        named name: String,
        into directory: URL,
        _ fetch: (URL) async throws -> Void
    ) async throws -> RootContent {
        let archiveURL = directory.appendingPathComponent("archive" + Self.archiveExtension(of: name))
        if !FileManager.default.fileExists(atPath: archiveURL.path) {
            try await fetch(archiveURL)
        }
        if job.metadata?.setupCompleted == false {
            return try await RootContent.classify(archiveURL)
        }
        return .archive(archiveURL)
    }

    private func pullImage(_ reference: OCIReference, into directory: URL, console: ConsoleBuffer) async throws -> [LinuxRootLayer] {
        console.appendStep(String(localized: "Downloading Image"))
        let client = OCIRegistryClient()
        let imageFile = directory.appendingPathComponent("image.json")
        let image: OCIImage
        if FileManager.default.fileExists(atPath: imageFile.path) {
            image = try JSONDecoder().decode(OCIImage.self, from: Data(contentsOf: imageFile))
        } else {
            image = try await client.resolve(reference)
            try JSONEncoder().encode(image).write(to: imageFile, options: .atomic)
        }
        let layerDirectory = directory.appendingPathComponent("layers", isDirectory: true)
        try FileManager.default.createDirectory(at: layerDirectory, withIntermediateDirectories: true)
        let layers = image.layers.map { layer in
            (descriptor: layer, file: layerDirectory.appendingPathComponent(layer.digest.replacingOccurrences(of: ":", with: "-")))
        }
        let total = image.layers.reduce(0) { $0 + $1.size }
        var completed = layers.filter { FileManager.default.fileExists(atPath: $0.file.path) }.reduce(0) { $0 + $1.descriptor.size }
        let epoch = console.progressEpoch
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            console.endProgress()
        }
        for layer in layers where !FileManager.default.fileExists(atPath: layer.file.path) {
            let base = completed
            try await client.download(layer.descriptor, of: reference, to: layer.file) { bytesWritten, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        console.updateDownload(bytesWritten: base + bytesWritten, totalBytes: total, name: reference.registry, start: start, epoch: epoch)
                    }
                }
            }
            completed += layer.descriptor.size
        }
        return layers.map { LinuxRootLayer(url: $0.file, size: $0.descriptor.size) }
    }

    private func installKernel(
        _ distribution: LinuxDistribution,
        release: OSRelease,
        into builder: LinuxRootImageBuilder,
        directory: URL,
        console: ConsoleBuffer
    ) async throws {
        console.appendStep(String(localized: "Installing Kernel"))
        let packageDirectory = directory.appendingPathComponent("kernel", isDirectory: true)
        let indexDirectory = directory.appendingPathComponent("kernel-index", isDirectory: true)
        try FileManager.default.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: indexDirectory)
        }
        let bootstrap = KernelBootstrap(distribution: distribution, release: release)
        let packages = try await bootstrap.packages(in: builder) { url in
            let destination = indexDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try await self.download(url, to: destination, name: url.lastPathComponent, console: console)
            return destination
        }
        var files: [URL] = []
        for package in packages {
            let file = packageDirectory.appendingPathComponent(package.url.lastPathComponent)
            if !FileManager.default.fileExists(atPath: file.path) {
                try await download(package.url, to: file, name: package.url.lastPathComponent, console: console)
            }
            files.append(file)
        }
        var installed: [KernelBootstrap.Installed] = []
        for (package, file) in zip(packages, files) {
            let contents = try await unpack(package.name, console: console) { progress in
                try await builder.addPackage(at: file, progress: progress)
            }
            installed.append(KernelBootstrap.Installed(package: package, file: file, contents: contents))
        }
        try await bootstrap.register(installed, in: builder)
    }

    private func download(_ url: URL, to destination: URL, name: String, console: ConsoleBuffer) async throws {
        let epoch = console.progressEpoch
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            console.endProgress()
        }
        try await HTTPClient.download(from: url, to: destination) { bytesWritten, totalBytes in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    console.updateDownload(bytesWritten: bytesWritten, totalBytes: totalBytes, name: name, start: start, epoch: epoch)
                }
            }
        }.requireSuccess()
    }

    private func unpack<Result>(
        _ name: String?,
        console: ConsoleBuffer,
        _ body: (@escaping @Sendable (Double) -> Void) async throws -> Result
    ) async throws -> Result {
        let epoch = console.progressEpoch
        let start = ProcessInfo.processInfo.systemUptime
        let result = try await body { fraction in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    console.updateProgress(.extraction(name: name, fraction: fraction, elapsed: ProcessInfo.processInfo.systemUptime - start), epoch: epoch)
                }
            }
        }
        console.updateProgress(.extraction(name: name, fraction: 1, elapsed: ProcessInfo.processInfo.systemUptime - start), epoch: epoch)
        console.endProgress()
        return result
    }

    private func provision(_ metadata: inout ContainerMetadata, console: ConsoleBuffer) async throws {
        let root = ContainerStore.rootURL(for: id)
        let (release, interpreter) = try await Task.detached {
            let read = { (path: String) in try LinuxRootImage.contents(of: path, at: root) }
            let release = try ContainerStore.osRelease(read: read)
            return try (release, ContainerProvisioner.interpreter(for: release, read: read))
        }.value
        if metadata.distributionID == nil {
            metadata.distributionID = release?.distribution?.rawValue
        }
        let setup = metadata.setup!
        let request = ContainerProvisioner.Request(
            id: id,
            hostname: metadata.name,
            user: metadata.defaultUser,
            password: setup.password,
            software: setup.software,
            kernel: metadata.effectiveKernel
        )

        if let runtime = await system.runningRuntime() {
            do {
                try await store.withDisk(id: id, name: metadata.name) { disk in
                    try await initialize(on: runtime, request: request, release: release, interpreter: interpreter, console: console) {
                        try await disk.spawn($0, hostname: request.hostname)
                    }
                }
            } catch {
                throw store.runtime === runtime ? error : ContainerError.halted
            }
        } else {
            try await system.withManagedRuntime(root: root, hostname: metadata.name) { runtime in
                console.appendStep(String(localized: "Starting Linux"))
                do {
                    try await runtime.waitReady(timeout: LinuxSystem.loginTimeout)
                } catch let error as LinuxError where error == .ESRCH {
                    throw ContainerError.halted
                }
                try await initialize(on: runtime, request: request, release: release, interpreter: interpreter, console: console, spawn: runtime.spawn)
            }
        }
        try Task.checkCancellation()
        metadata = metadata.completed
        store.update(LinuxContainer(id: id, metadata: metadata))
    }

    private func initialize(
        on runtime: LinuxRuntime,
        request: ContainerProvisioner.Request,
        release: OSRelease?,
        interpreter: String,
        console: ConsoleBuffer,
        spawn: (LinuxProcess.Configuration) async throws -> LinuxProcess
    ) async throws {
        let terminal = try runtime.makeTerminal(size: terminalSize)
        self.terminal = terminal
        defer {
            terminal.close()
            if self.terminal === terminal {
                self.terminal = nil
            }
        }
        let output = Task.detached {
            var filter = ConsoleBlankLineFilter()
            for await chunk in terminal.output {
                let visible = filter.filter(chunk)
                guard !visible.isEmpty else { continue }
                await console.append(visible)
            }
        }
        let termination: LinuxProcess.Termination
        do {
            let process = try await spawn(ContainerProvisioner.configuration(terminal: terminal, request: request, release: release, interpreter: interpreter))
            termination = await withTaskCancellationHandler {
                await process.termination
            } onCancel: {
                try? process.send(.kill)
            }
        } catch {
            terminal.close()
            await output.value
            throw error
        }
        let drainDeadline = Task {
            try? await Task.sleep(seconds: Self.outputDrainTimeout)
            terminal.close()
        }
        await output.value
        drainDeadline.cancel()
        try Task.checkCancellation()
        switch termination {
        case .exited(0):
            break
        case let .exited(code):
            throw Failure.exited(code)
        case let .signaled(signal):
            throw Failure.signaled(signal.rawValue)
        }
    }

    private nonisolated static func hasKernel(in builder: LinuxRootImageBuilder) throws -> Bool {
        let system = "/nix/var/nix/profiles/system"
        if try builder.contentsOfDirectory(at: system)?.contains("kernel") == true {
            let base = system + "/kernel-modules/lib/modules"
            for release in try builder.contentsOfDirectory(at: base) ?? [] {
                if (try? builder.contentsOfDirectory(at: base + "/" + release))?.contains("modules.dep") == true {
                    return true
                }
            }
        }
        var directories: [String: Set<String>] = [:]
        for base in ["/lib/modules", "/usr/lib/modules"] {
            for release in try builder.contentsOfDirectory(at: base) ?? [] where directories[release] == nil {
                guard let entries = try? builder.contentsOfDirectory(at: base + "/" + release) else { continue }
                if entries.contains(where: { name in
                    name == "modules.dep" || name == "modules.builtin" || [".ko", ".ko.gz", ".ko.xz", ".ko.zst"].contains { name.hasSuffix($0) }
                }) {
                    directories[release] = Set(entries)
                }
            }
        }
        let boot = try Set(builder.contentsOfDirectory(at: "/boot") ?? [])
        let single = directories.count == 1
        for (release, entries) in directories {
            if entries.contains("vmlinuz") || entries.contains("Image") {
                return true
            }
            var images = ["vmlinuz-\(release)", "vmlinux-\(release)", "Image-\(release)", "kernel-\(release)"]
            if let dash = release.lastIndex(of: "-"), release.index(after: dash) != release.endIndex {
                let suffix = release[release.index(after: dash)...]
                images += ["vmlinuz-\(suffix)", "Image-\(suffix)-\(release[..<dash])"]
                if single {
                    images.append("Image-\(suffix)")
                }
            }
            if single {
                images += ["Image.gz", "Image"]
            }
            if !boot.isDisjoint(with: images) {
                return true
            }
        }
        return false
    }

    private nonisolated static func archiveExtension(of name: String) -> String {
        let lower = name.lowercased()
        for suffix in [".tar.xz", ".tar.zst", ".tar.gz", ".tar.bz2", ".tgz", ".txz", ".tzst", ".tbz2", ".tar"] where lower.hasSuffix(suffix) {
            return suffix
        }
        return ".tar"
    }
}
