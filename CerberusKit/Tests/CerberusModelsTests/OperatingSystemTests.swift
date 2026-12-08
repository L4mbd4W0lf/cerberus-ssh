import Foundation
import Testing
@testable import CerberusModels

@Suite("Detecting a server's operating system")
struct OperatingSystemTests {
    @Test("A Linux distribution is named by its os-release ID")
    func linux() {
        let found = DetectedSystem.parse(probeOutput: "Linux\nubuntu|Ubuntu 24.04.1 LTS\n")
        #expect(found == DetectedSystem(os: .ubuntu, version: "Ubuntu 24.04.1 LTS"))
        #expect(DetectedSystem.parse(probeOutput: "Linux\nrhel|Red Hat Enterprise Linux 9.4 (Plow)")?.os == .redhat)
        #expect(DetectedSystem.parse(probeOutput: "Linux\nopensuse-tumbleweed|openSUSE Tumbleweed")?.os == .suse)
        #expect(DetectedSystem.parse(probeOutput: "Linux\nmanjaro|Manjaro Linux")?.os == .arch)
    }

    @Test("A Linux with an unknown or missing os-release is plain Linux")
    func genericLinux() {
        #expect(DetectedSystem.parse(probeOutput: "Linux\nsomethingnew|Something New 1")?.os == .linux)
        #expect(DetectedSystem.parse(probeOutput: "Linux\n") == DetectedSystem(os: .linux))
    }

    @Test("Quoted values are unquoted")
    func quotes() {
        #expect(DetectedSystem.parse(probeOutput: "Linux\n\"debian\"|\"Debian GNU/Linux 12 (bookworm)\"")
                == DetectedSystem(os: .debian, version: "Debian GNU/Linux 12 (bookworm)"))
    }

    @Test("macOS and the BSDs are told apart by the kernel name")
    func unix() {
        #expect(DetectedSystem.parse(probeOutput: "Darwin\n") == DetectedSystem(os: .macos))
        #expect(DetectedSystem.parse(probeOutput: "FreeBSD\n")?.os == .freebsd)
        #expect(DetectedSystem.parse(probeOutput: "OpenBSD\n")?.os == .openbsd)
        #expect(DetectedSystem.parse(probeOutput: "NetBSD\n")?.os == .netbsd)
        #expect(DetectedSystem.parse(probeOutput: "MINGW64_NT-10.0\n")?.os == .windows)
    }

    @Test("Output that is not a system name finds nothing")
    func nothing() {
        #expect(DetectedSystem.parse(probeOutput: "") == nil)
        #expect(DetectedSystem.parse(probeOutput: "% Invalid input detected") == nil)
    }

    @Test("A Windows server's cmd.exe is recognised by what it says of uname")
    func windows() {
        let said = "'uname' is not recognized as an internal or external command,\r\noperable program or batch file."
        #expect(DetectedSystem.windowsProbeOutput(said)?.os == .windows)
        #expect(DetectedSystem.windowsProbeOutput("Linux") == nil)
    }

    /// The app's icon catalogue, in the app repository cloned next to this one (`CERBERUS_APP_DIR` says where it is, if not),
    /// or `nil` when there is no app checkout to look in.
    private static var iconCatalogue: URL? {
        let kitRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = ProcessInfo.processInfo.environment["CERBERUS_APP_DIR"].map { URL(fileURLWithPath: $0) }
            ?? kitRoot.deletingLastPathComponent().appendingPathComponent("cerberus-ssh")
        let catalogue = app.appendingPathComponent("CerberusSSH/Assets.xcassets/OSIcons")
        return FileManager.default.fileExists(atPath: catalogue.path) ? catalogue : nil
    }

    @Test("Every system has an icon in the asset catalogue", .enabled(if: iconCatalogue != nil, "the app repository is not next to this one"))
    func iconsExist() throws {
        let catalogue = try #require(Self.iconCatalogue)
        for os in OperatingSystem.allCases {
            #expect(FileManager.default.fileExists(atPath: catalogue.appendingPathComponent("\(os.rawValue).imageset/\(os.rawValue).svg").path), "\(os)")
        }
    }
}
