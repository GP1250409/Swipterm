import SwiptermKernel
import SwiptermKit

nonisolated enum ContainerKernel: Hashable, Sendable {
    case swipterm
    case distribution
    case release(String)

    var runtimeKernel: LinuxRuntime.Configuration.Kernel {
        switch self {
        case .swipterm:
            .native(.swipterm)
        case .distribution:
            .installed
        case let .release(release):
            .release(release)
        }
    }
}

extension ContainerKernel: Codable {
    nonisolated init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "swipterm":
            self = .swipterm
        case "distribution":
            self = .distribution
        default:
            self = .release(rawValue)
        }
    }

    nonisolated func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .swipterm:
            try container.encode("swipterm")
        case .distribution:
            try container.encode("distribution")
        case let .release(release):
            try container.encode(release)
        }
    }
}
