import Foundation

/// The operating system found on a server, as far as it is told apart: a Linux distribution, a BSD, macOS or
/// Windows. The raw value is what is stored, and names the icon (`OSIcons/<rawValue>`).
public enum OperatingSystem: String, CaseIterable, Sendable {
    case linux, ubuntu, debian, fedora, arch, alpine, centos, redhat, suse, raspberrypi, mint, rocky, proxmox
    case macos, windows, freebsd, openbsd, netbsd

    public var displayName: String {
        switch self {
        case .linux: "Linux"
        case .ubuntu: "Ubuntu"
        case .debian: "Debian"
        case .fedora: "Fedora"
        case .arch: "Arch Linux"
        case .alpine: "Alpine Linux"
        case .centos: "CentOS"
        case .redhat: "Red Hat"
        case .suse: "openSUSE"
        case .raspberrypi: "Raspberry Pi OS"
        case .mint: "Linux Mint"
        case .rocky: "Rocky Linux"
        case .proxmox: "Proxmox"
        case .macos: "macOS"
        case .windows: "Windows"
        case .freebsd: "FreeBSD"
        case .openbsd: "OpenBSD"
        case .netbsd: "NetBSD"
        }
    }

    /// Name of the image in the asset catalogue.
    public var iconName: String { "OSIcons/\(rawValue)" }
}

/// What a server said about itself, and what that makes it.
public struct DetectedSystem: Equatable, Sendable {
    public var os: OperatingSystem
    /// The server's own description, e.g. `Ubuntu 24.04.1 LTS`; nil when it gave none.
    public var version: String?
    public init(os: OperatingSystem, version: String? = nil) { self.os = os; self.version = version }

    /// Reads the output of ``probeCommand``: `uname -s` on the first line, then `ID|PRETTY_NAME` from
    /// `/etc/os-release` when the system has one.
    public static func parse(probeOutput: String) -> DetectedSystem? {
        let lines = probeOutput.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let kernel = lines.first?.lowercased() else { return nil }
        var release: (id: String, pretty: String)?
        if let line = lines.dropFirst().first(where: { $0.contains("|") }) {
            let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            release = (parts[0].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"'")),
                       parts.count > 1 ? parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) : "")
        }
        let pretty = release.map(\.pretty).flatMap { $0.isEmpty ? nil : $0 }
        switch kernel {
        case "darwin": return DetectedSystem(os: .macos)
        case "freebsd": return DetectedSystem(os: .freebsd, version: pretty)
        case "openbsd": return DetectedSystem(os: .openbsd)
        case "netbsd": return DetectedSystem(os: .netbsd)
        case let k where k.hasPrefix("mingw") || k.hasPrefix("msys") || k.hasPrefix("cygwin"):
            return DetectedSystem(os: .windows)
        case "linux":
            return DetectedSystem(os: release.flatMap { distribution(id: $0.id) } ?? .linux, version: pretty)
        default: return nil
        }
    }

    private static func distribution(id: String) -> OperatingSystem? {
        switch id {
        case "ubuntu": .ubuntu
        case "debian": .debian
        case "fedora": .fedora
        case "arch", "archarm", "manjaro", "endeavouros": .arch
        case "alpine": .alpine
        case "centos": .centos
        case "rhel", "redhat": .redhat
        case "rocky": .rocky
        case "linuxmint": .mint
        case "raspbian": .raspberrypi
        case "pve", "proxmox": .proxmox
        default:
            id.hasPrefix("opensuse") || id == "sles" || id == "suse" ? .suse : nil
        }
    }

    /// Run on the server. `uname` is on every Unix; `/etc/os-release` says which Linux. A Windows
    /// server's cmd.exe has no `uname`, which is told apart by ``windowsProbeOutput(_:)``.
    /// Wrapped in `sh -c` so it reads the same whatever the user's login shell is. The file is tested for first:
    /// a non-interactive `sh` exits when asked to source one that is not there.
    public static let probeCommand = "sh -c 'uname -s; if [ -r /etc/os-release ]; then . /etc/os-release; echo \"$ID|$PRETTY_NAME\"; fi; exit 0'"

    /// cmd.exe answers an unknown command with this; the exec channel of a Windows OpenSSH server is cmd.exe.
    public static func windowsProbeOutput(_ output: String) -> DetectedSystem? {
        let text = output.lowercased()
        return text.contains("is not recognized as an internal or external command") ? DetectedSystem(os: .windows) : nil
    }
}
