import Foundation
import SwiptermKit

struct SetupDraft {
    enum Source: Hashable {
        case distribution(LinuxDistribution)
        case localArchive
        case archiveURL
        case image
    }

    struct InvalidInput: LocalizedError {
        let message: String

        var errorDescription: String? {
            message
        }
    }

    var source = Source.distribution(.alpine)
    var containerName = LinuxDistribution.alpine.defaultContainerName
    var lastAutoContainerName = LinuxDistribution.alpine.defaultContainerName
    var selectedReleaseID: String?
    var customFileURL: URL?
    var customRemoteURLText = ""
    var customImageText = ""
    var usesRootUser = false
    var kernel = ContainerKernel.swipterm
    var username = ""
    var password = ""
    var software = ContainerSoftware(shell: .bash)
    var ssh = SetupSSH()

    var distribution: LinuxDistribution? {
        if case let .distribution(distribution) = source {
            return distribution
        }
        return nil
    }

    func release(in catalog: LinuxDistributionCatalogStore) -> LinuxReleaseImage? {
        guard let distribution else { return nil }
        if let selectedReleaseID,
           let matched = catalog.releases(for: distribution).first(where: { $0.id == selectedReleaseID })
        {
            return matched
        }
        return catalog.defaultRelease(for: distribution)
    }

    var remoteArchiveURL: URL? {
        let trimmed = customRemoteURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else {
            return nil
        }
        return url
    }

    var imageReference: OCIReference? {
        let trimmed = customImageText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : try? OCIReference(parsing: trimmed)
    }

    func creation(
        release: LinuxReleaseImage?,
        defaultSSHPort: Int,
        defaultUsername: String
    ) throws -> ContainerCreation.Request.Creation {
        let installSource: ContainerCreation.Request.Creation.Source
        switch source {
        case .distribution:
            installSource = .catalog(release!)
        case .localArchive:
            installSource = .localArchive(customFileURL!)
        case .archiveURL:
            installSource = .remoteArchive(remoteArchiveURL!)
        case .image:
            installSource = .image(imageReference!)
        }
        if !usesRootUser, let usernameProblem {
            throw InvalidInput(message: usernameProblem)
        }
        if password.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw InvalidInput(message: String(localized: "The password can’t contain line breaks or control characters."))
        }
        var software = software
        if distribution == nil {
            software.shell = nil
        }
        if ssh.isEnabled {
            guard let port = ssh.validPort(default: defaultSSHPort) else {
                throw InvalidInput(message: String(localized: "Use a port from \(SSHServer.ports.lowerBound) to \(SSHServer.ports.upperBound)."))
            }
            if !ssh.authentication.allowsPublicKey, password.isEmpty {
                throw InvalidInput(message: String(localized: "Set a password or allow public key authentication to sign in over SSH."))
            }
            software.ssh = SSHServer(
                port: port,
                authentication: ssh.authentication,
                authorizedKeys: ssh.authentication.allowsPublicKey ? ssh.authorizedKeys : ""
            )
        }
        return ContainerCreation.Request.Creation(
            source: installSource,
            containerName: LinuxContainer.sanitizedName(containerName),
            user: usesRootUser ? "root" : username.isEmpty ? defaultUsername : username,
            password: password.isEmpty ? nil : password,
            software: software,
            kernel: kernel
        )
    }

    private var usernameProblem: String? {
        if username == "root" {
            return String(localized: "To use root, turn on Don’t Use Separate User.")
        }
        guard !username.isEmpty, !Self.isValidUsername(username) else { return nil }
        return String(localized: "Use up to 32 lowercase letters, digits, underscores (_), and hyphens (-), starting with a letter or underscore.")
    }

    private static func isValidUsername(_ name: String) -> Bool {
        name.range(of: "[a-z_][a-z0-9_-]{0,31}", options: [.regularExpression, .anchored]) == name.startIndex ..< name.endIndex
    }
}

struct SetupSSH: Equatable {
    var isEnabled = false
    var port = ""
    var authentication = SSHAuthentication.password
    var authorizedKeys = ""

    func validPort(default defaultPort: Int) -> Int? {
        port.isEmpty ? defaultPort : Int(port).flatMap { SSHServer.ports.contains($0) ? $0 : nil }
    }
}
