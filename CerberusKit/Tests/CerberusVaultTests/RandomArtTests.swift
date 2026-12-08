import Testing
import Foundation
@testable import CerberusVault

@Suite("Host key randomart")
struct RandomArtTests {
    /// Reference output of `ssh-keygen -lv` for the key below.
    @Test("Matches OpenSSH's rendering")
    func matchesOpenSSH() throws {
        let blob = try #require(Data(base64Encoded:
            "AAAAC3NzaC1lZDI1NTE5AAAAINL40rwO7HdosIgm2M6hJx+/U3zXEKywNww7KW4mENbE"))
        let expected = """
        +--[ED25519 256]--+
        |         .. +ooo.|
        |      . .  . + .o|
        |       *    ..oE=|
        |      = o.   .o+*|
        |     + =S .   .*+|
        |    +.+o.o .  ooo|
        |   . +*oo .      |
        |      B+=        |
        |     . Bo.       |
        +----[SHA256]-----+
        """
        #expect(SSHFingerprint.randomArt(ofPublicKeyBlob: blob, keyType: "ssh-ed25519") == expected)
    }
}
