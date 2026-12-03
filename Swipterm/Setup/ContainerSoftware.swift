import Foundation
import SwiptermKit

nonisolated enum LoginShell: String, Codable, CaseIterable, Identifiable, Sendable {
    case ash
    case bash
    case zsh
    case fish
    case nushell

    var id: Self {
        self
    }

    var displayName: String {
        switch self {
        case .ash: "ash"
        case .bash: "Bash"
        case .zsh: "Zsh"
        case .fish: "Fish"
        case .nushell: "Nushell"
        }
    }
}

nonisolated enum SSHAuthentication: String, Codable, Sendable {
    case password
    case publicKey
    case passwordAndPublicKey

    var allowsPassword: Bool {
        self != .publicKey
    }

    var allowsPublicKey: Bool {
        self != .password
    }
}

nonisolated struct SSHServer: Codable, Equatable, Sendable {
    static let ports = 1 ... 65535

    @MainActor
    static func defaultPort(network: NetworkMonitor) -> Int {
        network.isAvailable(LinuxPort(.tcp, 22)) ? 22 : 10022
    }

    var port: Int
    var authentication: SSHAuthentication
    var authorizedKeys: String
}

nonisolated enum DeveloperTool: String, Codable, CaseIterable, Sendable {
    case buildEssentials = "build-essentials"
    case docker
    case git
    case gnupg
    case node
    case npm
    case pnpm
    case bun
    case go
    case python
    case rust

    var displayName: String {
        switch self {
        case .buildEssentials: String(localized: "Build Essentials")
        case .docker: String(localized: "Docker")
        case .git: String(localized: "Git")
        case .gnupg: String(localized: "GnuPG")
        case .node: String(localized: "Node.js")
        case .npm: String(localized: "npm")
        case .pnpm: String(localized: "pnpm")
        case .bun: String(localized: "Bun")
        case .go: String(localized: "Go")
        case .python: String(localized: "Python")
        case .rust: String(localized: "Rust")
        }
    }
}

nonisolated enum CodingAgent: String, Codable, CaseIterable, Sendable {
    case claudeCode = "claude-code"
    case codex
    case antigravity

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity CLI"
        }
    }

    var executableName: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }
}

nonisolated struct ContainerSoftware: Codable, Equatable, Sendable {
    var shell: LoginShell?
    var ssh: SSHServer?
    var developerTools: Set<DeveloperTool> = []
    var agents: Set<CodingAgent> = []

    mutating func setDeveloperTool(_ tool: DeveloperTool, isEnabled: Bool) {
        if isEnabled {
            developerTools.insert(tool)
            switch tool {
            case .npm:
                developerTools.insert(.node)
            case .rust:
                developerTools.insert(.buildEssentials)
            default:
                break
            }
        } else {
            developerTools.remove(tool)
            switch tool {
            case .node:
                developerTools.remove(.npm)
            case .buildEssentials:
                developerTools.remove(.rust)
            default:
                break
            }
        }
    }

    mutating func setAgent(_ agent: CodingAgent, isEnabled: Bool) {
        if isEnabled {
            agents.insert(agent)
        } else {
            agents.remove(agent)
        }
    }
}

nonisolated extension LinuxDistribution {
    func shells(for release: LinuxReleaseImage?) -> [LoginShell] {
        switch self {
        case .alpine:
            let version = release?.releaseKey.split(separator: ".").compactMap { Int($0) } ?? []
            let hasNushell = release?.releaseKey == "edge" || !version.lexicographicallyPrecedes([3, 22])
            return hasNushell ? [.ash, .bash, .zsh, .fish, .nushell] : [.ash, .bash, .zsh, .fish]
        case .alma, .centos, .oracle, .rocky:
            return [.bash, .zsh]
        case .debian, .devuan, .kali, .openEuler, .ubuntu:
            return [.bash, .zsh, .fish]
        case .arch, .fedora, .openSUSE, .void:
            return [.bash, .zsh, .fish, .nushell]
        }
    }
}
