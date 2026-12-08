import Testing
import Foundation
@testable import CerberusSSHCore

@Suite("SFTP codec")
struct SFTPCodecTests {
    private func status(id: UInt32, code: UInt32, message: String = "") -> [UInt8] {
        var w = SFTPWriter(); w.u8(101); w.u32(id); w.u32(code); w.string(message); w.string("")
        return w.bytes
    }

    @Test("Numbers are big-endian and strings carry a length")
    func primitives() throws {
        var w = SFTPWriter()
        w.u8(7); w.u32(0x0102_0304); w.u64(0x0A0B_0C0D_0E0F_1011); w.string("hé")
        #expect(Array(w.bytes.prefix(5)) == [7, 1, 2, 3, 4])
        var r = SFTPReader(w.bytes)
        #expect(try r.u8() == 7)
        #expect(try r.u32() == 0x0102_0304)
        #expect(try r.u64() == 0x0A0B_0C0D_0E0F_1011)
        #expect(try r.string() == "hé")
        #expect(r.isAtEnd)
    }

    @Test("A truncated packet is refused, not read past")
    func truncated() {
        var r = SFTPReader([0, 0, 0, 9, 1])
        #expect(throws: SFTPError.self) { _ = try r.string() }
    }

    @Test("Attributes round-trip, and only the fields present are written")
    func attributes() throws {
        let attrs = SFTPAttributes(size: 12345678901, uid: 501, gid: 20, permissions: 0o100644, accessTime: 1, modifyTime: 2)
        var w = SFTPWriter(); w.attributes(attrs)
        var r = SFTPReader(w.bytes)
        #expect(try r.attributes() == attrs)

        var only = SFTPWriter(); only.attributes(SFTPAttributes(permissions: 0o755))
        #expect(only.bytes.count == 8)   // flags + permissions
    }

    @Test("Extended attributes are skipped")
    func extended() throws {
        var w = SFTPWriter()
        w.u32(0x8000_0000 | 0x1); w.u64(9); w.u32(1); w.string("a@b"); w.string("c")
        var r = SFTPReader(w.bytes)
        #expect(try r.attributes().size == 9)
        #expect(r.isAtEnd)
    }

    @Test("File type and mode come from the permission bits")
    func fileTypes() {
        #expect(SFTPAttributes(permissions: 0o040755).isDirectory)
        #expect(SFTPAttributes(permissions: 0o120777).isSymlink)
        #expect(SFTPAttributes(permissions: 0o100640).isRegularFile)
        #expect(SFTPAttributes(permissions: 0o100640).mode == 0o640)
        #expect(!SFTPAttributes().isDirectory)
    }

    @Test("Requests encode to the documented layout")
    func requests() {
        let open = SFTPRequest.open(path: "/a", flags: [.write, .create], attributes: SFTPAttributes()).encode(id: 9)
        #expect(open == [3, 0, 0, 0, 9, 0, 0, 0, 2, 0x2F, 0x61, 0, 0, 0, 0x0A, 0, 0, 0, 0])
        let read = SFTPRequest.read(handle: [1, 2], offset: 0x1_0000_0000, length: 32768).encode(id: 1)
        #expect(read == [5, 0, 0, 0, 1, 0, 0, 0, 2, 1, 2, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x80, 0])
        let write = SFTPRequest.write(handle: [7], offset: 5, data: [9, 9]).encode(id: 2)
        #expect(write == [6, 0, 0, 0, 2, 0, 0, 0, 1, 7, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 2, 9, 9])
    }

    @Test("copy-data is an extended request with both handles and offsets")
    func copyData() throws {
        let packet = SFTPRequest.copyData(readHandle: [1], readOffset: 2, length: 3, writeHandle: [4], writeOffset: 5).encode(id: 7)
        var r = SFTPReader(packet)
        #expect(try r.u8() == 200 && r.u32() == 7)
        #expect(try r.string() == "copy-data")
        #expect(try r.stringBytes() == [1] && r.u64() == 2 && r.u64() == 3)
        #expect(try r.stringBytes() == [4] && r.u64() == 5)
        #expect(r.isAtEnd)
    }

    @Test("Symlink sends the target first, as OpenSSH expects")
    func symlinkOrder() throws {
        var r = SFTPReader(Array(SFTPRequest.symlink(link: "/l", target: "/t").encode(id: 1).dropFirst(5)))
        #expect(try r.string() == "/t")
        #expect(try r.string() == "/l")
    }

    @Test("Responses decode")
    func responses() throws {
        #expect(try SFTPResponse.decode(status(id: 4, code: 2, message: "nope")) == .status(id: 4, code: 2, message: "nope"))
        #expect(try SFTPResponse.decode([2, 0, 0, 0, 3]) == .version(3, extensions: [:]))

        var ext = SFTPWriter(); ext.u8(2); ext.u32(3); ext.string("copy-data"); ext.string("1"); ext.string("fsync@openssh.com"); ext.string("1")
        #expect(try SFTPResponse.decode(ext.bytes) == .version(3, extensions: ["copy-data": "1", "fsync@openssh.com": "1"]))

        var w = SFTPWriter()
        w.u8(104); w.u32(7); w.u32(2)
        w.string("a"); w.string("-rw-r--r-- a"); w.attributes(SFTPAttributes(size: 3))
        w.string("b"); w.string(""); w.attributes(SFTPAttributes())
        guard case .name(let id, let entries) = try SFTPResponse.decode(w.bytes) else { Issue.record("not a name"); return }
        #expect(id == 7 && entries.map(\.filename) == ["a", "b"] && entries[0].attributes.size == 3)

        #expect(throws: SFTPError.self) { _ = try SFTPResponse.decode([200, 0, 0, 0, 1]) }
    }

    @Test("A status with no message text still decodes")
    func bareStatus() throws {
        var w = SFTPWriter(); w.u8(101); w.u32(1); w.u32(1)
        #expect(try SFTPResponse.decode(w.bytes) == .status(id: 1, code: 1, message: ""))
    }

    @Test("The framer joins pieces and splits runs")
    func framer() throws {
        let a = SFTPPacket.frame([1, 2, 3]), b = SFTPPacket.frame([4])
        var framer = SFTPFramer()
        #expect(try framer.feed(Array((a + b).prefix(2))).isEmpty)
        #expect(try framer.feed(Array((a + b).dropFirst(2).prefix(5))) == [[1, 2, 3]])
        #expect(try framer.feed(Array((a + b).dropFirst(7))) == [[4]])
        #expect(try framer.feed(a + b) == [[1, 2, 3], [4]])
    }

    @Test("A silly length is a broken stream")
    func framerLimit() {
        var framer = SFTPFramer()
        #expect(throws: SFTPError.self) { _ = try framer.feed([0xFF, 0xFF, 0xFF, 0xFF, 1]) }
        var zero = SFTPFramer()
        #expect(throws: SFTPError.self) { _ = try zero.feed([0, 0, 0, 0]) }
    }
}
