import NIOSSH

enum NIOSSHPublicKeyFixture {
    static func make(_ openSSHLine: String) throws -> NIOSSHPublicKey {
        try NIOSSHPublicKey(openSSHPublicKey: openSSHLine)
    }
}
