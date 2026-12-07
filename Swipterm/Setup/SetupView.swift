import Perception
import SwiftUI
import SwiptermKit
import UIKit
import UniformTypeIdentifiers

struct SetupView: View {
    private enum Field {
        case name
        case archiveURL
        case image
        case username
        case password
    }

    @Binding var draft: SetupDraft
    let onCreated: (ContainerCreation) -> Void

    @Environment(LinuxDistributionCatalogStore.self) private var catalog
    @Environment(LinuxSystem.self) private var system
    @Environment(ContainerStore.self) private var store

    @State private var showFileImporter = false
    @State private var importsContainer = false
    @State private var showSoftware = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    var body: some View {
        WithPerceptionTracking {
            Form {
                Section {
                    LabeledContentCompat("Name") {
                        TextField("Name", text: $draft.containerName, prompt: Text(verbatim: "linux"))
                            .foregroundStyle(.primary)
                            .focused($focusedField, equals: .name)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .disableAutocorrection(true)
                            .textInputAutocapitalization(.never)
                        #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
                            .accessibilityIdentifier("store-screenshot-setup")
                        #endif
                    }

                    Picker("Distribution", selection: clearingFocus($draft.source)) {
                        ForEach(LinuxDistribution.allCases) { distribution in
                            Text(verbatim: distribution.displayName)
                                .tag(SetupDraft.Source.distribution(distribution))
                        }
                        Section("Custom") {
                            Text("Local Archive")
                                .tag(SetupDraft.Source.localArchive)
                            Text("Archive URL")
                                .tag(SetupDraft.Source.archiveURL)
                            Text("Container Image")
                                .tag(SetupDraft.Source.image)
                        }
                    }

                    switch draft.source {
                    case let .distribution(distribution):
                        let selectedReleaseID = draft.release(in: catalog)?.id
                        SetupReleasePicker(
                            selectedReleaseID: clearingFocus(Binding {
                                selectedReleaseID
                            } set: { newValue in
                                draft.selectedReleaseID = newValue
                            }),
                            loadState: catalog.loadState(for: distribution),
                            releases: catalog.releases(for: distribution),
                            onRetry: {
                                catalog.retry(distribution)
                            }
                        )
                    case .localArchive:
                        Button {
                            focusedField = nil
                            importsContainer = false
                            showFileImporter = true
                        } label: {
                            LabeledContentCompat("Archive") {
                                if let customFileURL = draft.customFileURL {
                                    Text(customFileURL.lastPathComponent)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                } else {
                                    Text("Choose File…")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    case .archiveURL:
                        TextField("Archive URL", text: $draft.customRemoteURLText, prompt: Text(verbatim: "https://example.com/rootfs.tar.xz"))
                            .focused($focusedField, equals: .archiveURL)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .disableAutocorrection(true)
                            .textInputAutocapitalization(.never)
                    case .image:
                        TextField("Image", text: $draft.customImageText, prompt: Text(verbatim: "docker.io/library/debian:trixie"))
                            .focused($focusedField, equals: .image)
                            .keyboardType(.URL)
                            .disableAutocorrection(true)
                            .textInputAutocapitalization(.never)
                    }
                }

                Section("Configuration") {
                    if draft.distribution?.kernelSource != KernelSource.none {
                        Picker("Kernel", selection: clearingFocus($draft.kernel)) {
                            Text(verbatim: "Swipterm").tag(ContainerKernel.swipterm)
                            Text("Container").tag(ContainerKernel.container)
                        }
                    }
                    if isInitialSetup {
                        #if DEBUG || SIDELOAD
                            JITRow()
                        #endif
                        Button {
                            focusedField = nil
                            showSoftware = true
                        } label: {
                            LabeledContentCompat("Software") {
                                softwareSummary
                            }
                        }
                        .foregroundStyle(.primary)
                    } else {
                        NavigationLink {
                            softwareView
                        } label: {
                            LabeledContentCompat("Software") {
                                softwareSummary
                            }
                        }
                    }
                }

                Section("User") {
                    Toggle("Don’t Use Separate User", isOn: clearingFocus($draft.usesRootUser))
                    if !draft.usesRootUser {
                        LabeledContentCompat("Username") {
                            TextField("Username", text: $draft.username, prompt: Text(verbatim: Self.fallbackUsername))
                                .foregroundStyle(.primary)
                                .focused($focusedField, equals: .username)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .disableAutocorrection(true)
                                .textInputAutocapitalization(.never)
                                .submitLabel(.next)
                                .onSubmit { focusedField = .password }
                        }
                    }
                    LabeledContentCompat("Password") {
                        TextField("Password", text: $draft.password.masked { focusedField == .password }, prompt: Text("Optional"))
                            .foregroundStyle(.primary)
                            .focused($focusedField, equals: .password)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .textContentType(.oneTimeCode)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }
                }

                if isInitialSetup {
                    if #available(iOS 17, *) {
                        Section {
                            createButton
                                .foregroundStyle(canInstall ? Color.white : Color(uiColor: .tertiaryLabel))
                                .listRowBackground(canInstall ? Color.accentColor : nil)
                        }

                        Section {
                            importButton
                        }
                        .listSectionSpacing(12)
                    } else {
                        Section {
                            VStack(spacing: 12) {
                                createButton
                                    .buttonStyle(LegacySetupButtonStyle(isPrimary: true, isEnabled: canInstall))
                                importButton
                                    .buttonStyle(LegacySetupButtonStyle(isPrimary: false, isEnabled: true))
                            }
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        }
                    }
                }
            }
            .scrollDismissesKeyboardInteractivelyCompat()
            .modifier(FormColumnModifier())
            .navigationTitle(isInitialSetup ? "Swipterm Setup" : "New Container")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarItemCompat(isPresent: !isInitialSetup, placement: .confirmationAction) {
                Button("Create") {
                    startInstall()
                }
                .disabled(!canInstall)
            }
            .sheet(isPresented: $showSoftware) {
                WithPerceptionTracking {
                    NavigationStackCompat {
                        softwareView
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false
            ) { result in
                do {
                    let url = try result.get()[0]
                    if importsContainer {
                        try create(.importArchive(url))
                        return
                    }
                    draft.customFileURL = url
                    applyAutoContainerName(Self.suggestedContainerName(fromArchive: url.lastPathComponent))
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            .alert("Can’t Create Container", isPresented: Binding {
                errorMessage != nil
            } set: { presented in
                if !presented {
                    errorMessage = nil
                }
            }, presenting: errorMessage) { _ in
            } message: { message in
                Text(message)
            }
            .task {
                await catalog.loadIfNeeded()
                syncSelectedRelease()
            }
            .onChangeCompat(of: draft.source) { newSource in
                switch newSource {
                case let .distribution(distribution):
                    applyAutoContainerName(distribution.defaultContainerName)
                    if distribution.kernelSource == .none {
                        draft.kernel = .swipterm
                    }
                    syncSelectedRelease()
                case .localArchive:
                    if let customFileURL = draft.customFileURL {
                        applyAutoContainerName(Self.suggestedContainerName(fromArchive: customFileURL.lastPathComponent))
                    }
                case .archiveURL:
                    if let url = draft.remoteArchiveURL {
                        applyAutoContainerName(Self.suggestedContainerName(fromArchive: url.lastPathComponent))
                    }
                case .image:
                    if let imageReference = draft.imageReference {
                        applyAutoContainerName(Self.suggestedContainerName(fromImage: imageReference))
                    }
                }
            }
            .onChangeCompat(of: draft.customRemoteURLText) {
                if let url = draft.remoteArchiveURL {
                    applyAutoContainerName(Self.suggestedContainerName(fromArchive: url.lastPathComponent))
                }
            }
            .onChangeCompat(of: draft.customImageText) {
                if let imageReference = draft.imageReference {
                    applyAutoContainerName(Self.suggestedContainerName(fromImage: imageReference))
                }
            }
            .onChangeCompat(of: draft.distribution.map(catalog.releases(for:))) {
                syncSelectedRelease()
            }
            .onChangeCompat(of: draft.release(in: catalog)) { release in
                guard let distribution = draft.distribution else { return }
                if !distribution.shells(for: release).contains(draft.software.shell!) {
                    draft.software.shell = .bash
                }
                draft.software.developerTools.formIntersection(distribution.developerTools)
                draft.software.agents.formIntersection(distribution.agents)
            }
        }
    }

    private var isInitialSetup: Bool {
        store.containers.isEmpty
    }

    private var createButton: some View {
        Button {
            startInstall()
        } label: {
            Text("Create")
                .frame(maxWidth: .infinity)
        }
        .disabled(!canInstall)
    }

    private var importButton: some View {
        Button {
            focusedField = nil
            importsContainer = true
            showFileImporter = true
        } label: {
            Text("Import…")
                .frame(maxWidth: .infinity)
        }
    }

    private func create(_ request: ContainerCreation.Request) throws {
        if let creation = try system.create(request) {
            onCreated(creation)
        }
    }

    private var softwareView: SetupSoftwareView {
        SetupSoftwareView(
            software: $draft.software,
            ssh: $draft.ssh,
            shells: draft.distribution?.shells(for: draft.release(in: catalog)) ?? [],
            developerTools: draft.distribution?.developerTools ?? DeveloperTool.allCases,
            agents: draft.distribution?.agents ?? CodingAgent.allCases
        )
    }

    private var softwareSummary: Text {
        let shell = draft.software.shell!.displayName
        let count = draft.software.developerTools.count + draft.software.agents.count + (draft.ssh.isEnabled ? 1 : 0)
        return count == 0 ? Text(shell) : Text("\(shell) + \(count)")
    }

    private var canInstall: Bool {
        switch draft.source {
        case .distribution:
            return draft.release(in: catalog) != nil
        case .localArchive:
            return draft.customFileURL != nil
        case .archiveURL:
            return draft.remoteArchiveURL != nil
        case .image:
            return draft.imageReference != nil
        }
    }

    private func clearingFocus<Value>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding {
            binding.wrappedValue
        } set: { newValue in
            focusedField = nil
            binding.wrappedValue = newValue
        }
    }

    private func applyAutoContainerName(_ suggested: String) {
        let trimmed = draft.containerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || draft.containerName == draft.lastAutoContainerName {
            draft.containerName = suggested
            draft.lastAutoContainerName = suggested
        }
    }

    private func syncSelectedRelease() {
        guard let distribution = draft.distribution else { return }
        if let selectedReleaseID = draft.selectedReleaseID,
           catalog.releases(for: distribution).contains(where: { $0.id == selectedReleaseID })
        {
            return
        }
        draft.selectedReleaseID = catalog.defaultRelease(for: distribution)?.id
    }

    private func startInstall() {
        focusedField = nil
        do {
            try create(.create(draft.creation(
                release: draft.release(in: catalog),
                defaultSSHPort: SSHServer.defaultPort(network: system.network),
                defaultUsername: Self.fallbackUsername
            )))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    static var fallbackUsername: String {
        switch UIDevice.current.userInterfaceIdiom {
        case .phone: "iphone"
        case .pad: "ipad"
        default: "linux"
        }
    }

    private static func suggestedContainerName(fromArchive fileName: String) -> String {
        var name = fileName
        for suffix in [".tar.xz", ".tar.gz", ".tar.bz2", ".tar.lzma", ".txz", ".tgz", ".tbz2", ".tar"] {
            if name.lowercased().hasSuffix(suffix) {
                name = String(name.dropLast(suffix.count))
                break
            }
        }
        return LinuxContainer.sanitizedName(name)
    }

    private static func suggestedContainerName(fromImage reference: OCIReference) -> String {
        LinuxContainer.sanitizedName(String(reference.repository.split(separator: "/").last!))
    }
}

private struct SetupReleasePicker: View {
    @Binding var selectedReleaseID: String?
    let loadState: LinuxDistributionCatalogStore.LoadState
    let releases: [LinuxReleaseImage]
    let onRetry: () -> Void

    var body: some View {
        if !releases.isEmpty {
            Picker("Version", selection: $selectedReleaseID) {
                ForEach(releases) { release in
                    Group {
                        if let localizedTitle = release.localizedTitle {
                            Text(localizedTitle)
                        } else {
                            Text(release.displayTitle)
                        }
                    }
                    .tag(Optional(release.id))
                }
            }
        } else {
            switch loadState {
            case .loading:
                LabeledContentCompat("Version") {
                    ProgressView()
                }
            case .loaded:
                LabeledContentCompat("Version") {
                    Text("No Results")
                        .foregroundStyle(.secondary)
                }
            case let .failed(message):
                LabeledContentCompat {
                    Button("Retry", action: onRetry)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Version")
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

struct FormColumnModifier: ViewModifier {
    private static let maxWidth: CGFloat = 640

    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        let margin = (width - Self.maxWidth) / 2
        content
            .scrollContentMarginsCompat(.horizontal, margin > 20 ? margin : nil)
            .onGeometryChangeCompat(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                width = newWidth
            }
    }
}

private struct LegacySetupButtonStyle: ButtonStyle {
    let isPrimary: Bool
    let isEnabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .foregroundStyle(foregroundColor(isPressed: configuration.isPressed))
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(backgroundColor(isPressed: configuration.isPressed))
            )
    }

    private func foregroundColor(isPressed: Bool) -> Color {
        if isPrimary {
            guard isEnabled else { return Color(uiColor: .tertiaryLabel) }
            return isPressed ? Color.white.opacity(0.75) : .white
        }
        return isPressed ? Color.accentColor.opacity(0.5) : .accentColor
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPrimary {
            guard isEnabled else { return Color(uiColor: .secondarySystemGroupedBackground) }
            return isPressed ? Color.accentColor.opacity(0.8) : .accentColor
        }
        return Color(uiColor: isPressed ? .systemFill : .secondarySystemGroupedBackground)
    }
}

private extension Binding<String> {
    func masked(revealed: @escaping () -> Bool) -> Binding<String> {
        Binding {
            revealed() ? wrappedValue : String(repeating: "•", count: wrappedValue.count)
        } set: {
            if revealed() {
                wrappedValue = $0
            }
        }
    }
}
