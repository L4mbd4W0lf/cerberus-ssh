import Testing
@testable import CerberusModels

@Suite("ssh_config parsing")
struct SSHConfigParserTests {
    private func host(_ name: String, in r: SSHConfigParser.Result) -> SSHConfigParser.Host? { r.hosts.first { $0.alias == name } }

    @Test func aPlainHostBlock() throws {
        let r = SSHConfigParser.parse("""
        # my server
        Host web
            HostName web.example.com
            User deploy
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
        """)
        let h = try #require(host("web", in: r))
        #expect(h.hostname == "web.example.com" && h.user == "deploy" && h.port == 2222)
        #expect(h.identityFiles == ["~/.ssh/id_ed25519"])
        #expect(r.hosts.count == 1)
    }

    @Test func aHostWithNoHostNameUsesItsAlias() throws {
        let h = try #require(host("db.internal", in: SSHConfigParser.parse("Host db.internal\n  User x")))
        #expect(h.hostname == "db.internal" && h.port == 22)
    }

    @Test func equalsSignsQuotesAndCommentsAreUnderstood() throws {
        let r = SSHConfigParser.parse("""
        Host=a
          HostName = a.example.com   # the box
          User="some user"
        """)
        let h = try #require(host("a", in: r))
        #expect(h.hostname == "a.example.com")
        #expect(h.user == "some user")
    }

    @Test func wildcardBlocksSupplyDefaultsAndTheFirstValueWins() throws {
        let r = SSHConfigParser.parse("""
        Host special
            User alice
        Host *
            User bob
            Port 2200
            ServerAliveInterval 30
        Host other
            HostName other.example.com
        """)
        let special = try #require(host("special", in: r))
        #expect(special.user == "alice")          // first value wins, not the later Host *
        #expect(special.port == 2200)             // default from Host *
        #expect(special.keepAliveInterval == 30)
        #expect(host("other", in: r)?.user == "bob")
        #expect(r.hosts.count == 2)
        #expect(r.patternBlocks == 1)
    }

    @Test func identityFilesAccumulateAcrossMatchingBlocks() throws {
        let r = SSHConfigParser.parse("""
        Host a
            IdentityFile ~/.ssh/one
        Host *
            IdentityFile ~/.ssh/two
        """)
        #expect(host("a", in: r)?.identityFiles == ["~/.ssh/one", "~/.ssh/two"])
    }

    @Test func patternsAndNegation() throws {
        let r = SSHConfigParser.parse("""
        Host a b
            HostName shared.example.com
        Host *.corp !skip.corp
            User corp
        Host x.corp
        Host skip.corp
        """)
        #expect(host("a", in: r)?.hostname == "shared.example.com")
        #expect(host("b", in: r)?.hostname == "shared.example.com")
        #expect(host("x.corp", in: r)?.user == "corp")
        #expect(host("skip.corp", in: r)?.user == nil)
    }

    @Test func proxyJumpListsAreParsedInOrder() throws {
        let r = SSHConfigParser.parse("""
        Host inner
            ProxyJump me@bastion:2200, gate
        Host direct
            ProxyJump none
        """)
        let h = try #require(host("inner", in: r))
        #expect(h.jumps == [.init(user: "me", host: "bastion", port: 2200), .init(user: nil, host: "gate", port: nil)])
        #expect(host("direct", in: r)?.jumps.isEmpty == true)
    }

    @Test func aPlainSshProxyCommandBecomesAJumpHost() throws {
        let h = try #require(host("p", in: SSHConfigParser.parse("Host p\n  ProxyCommand ssh -W %h:%p bastion")))
        #expect(h.jumps == [.init(user: nil, host: "bastion", port: nil)])
        #expect(h.proxyCommandBecameJump)
        #expect(h.proxyCommand == nil)
    }

    @Test func theCommonWaysOfWritingItAllBecomeTheSameJumpHost() {
        let forms = [
            "ssh -W %h:%p me@bastion",
            "ssh -q -W %h:%p me@bastion",
            "/usr/bin/ssh -o StrictHostKeyChecking=no -W %h:%p me@bastion",
            "ssh me@bastion -W %h:%p",
            "ssh -l me -W %h:%p bastion",
            "ssh -T -x -a -W %h:%p -i ~/.ssh/jump me@bastion",
        ]
        for form in forms {
            #expect(SSHConfigParser.jumpRef(fromProxyCommand: form) == .init(user: "me", host: "bastion", port: nil), "\(form)")
        }
        #expect(SSHConfigParser.jumpRef(fromProxyCommand: "ssh -p 2200 -W %h:%p bastion") == .init(user: nil, host: "bastion", port: 2200))
        #expect(SSHConfigParser.jumpRef(fromProxyCommand: "ssh -W %h:%p bastion:2201")?.port == 2201)
    }

    @Test func otherProxyCommandsAreRecordedNotImported() throws {
        for command in ["nc -X 5 -x proxy:1080 %h %p", "ssh -W somewhere:22 bastion", "ssh -L 1:2:3 -W %h:%p bastion",
                        "ssh -W %h:%p bastion uptime", "connect-proxy -S proxy %h %p", "ssh -J other -W %h:%p bastion"] {
            #expect(SSHConfigParser.jumpRef(fromProxyCommand: command) == nil, "\(command)")
            let h = try #require(host("p", in: SSHConfigParser.parse("Host p\n  ProxyCommand \(command)")))
            #expect(h.proxyCommand == command)
            #expect(h.jumps.isEmpty)
        }
    }

    @Test func aProxyJumpWinsOverALaterProxyCommand() throws {
        let h = try #require(host("p", in: SSHConfigParser.parse("Host p\n  ProxyJump gate\n  ProxyCommand ssh -W %h:%p bastion")))
        #expect(h.jumps == [.init(user: nil, host: "gate", port: nil)])
        #expect(!h.proxyCommandBecameJump)
    }

    @Test func forwards() throws {
        let r = SSHConfigParser.parse("""
        Host t
            LocalForward 8080 localhost:80
            LocalForward 127.0.0.1:5433 db.internal:5432
            RemoteForward 9000 localhost:3000
            DynamicForward 1080
        """)
        let f = try #require(host("t", in: r)).forwards
        #expect(f.count == 4)
        #expect(f[0] == .init(kind: .local, bindAddress: "127.0.0.1", bindPort: 8080, destinationHost: "localhost", destinationPort: 80))
        #expect(f[1].bindPort == 5433 && f[1].destinationHost == "db.internal" && f[1].destinationPort == 5432)
        #expect(f[2].kind == .remote && f[2].bindPort == 9000)
        #expect(f[3] == .init(kind: .dynamic, bindAddress: "127.0.0.1", bindPort: 1080, destinationHost: nil, destinationPort: nil))
    }

    @Test func aMalformedForwardIsDropped() throws {
        let r = SSHConfigParser.parse("Host t\n  LocalForward nonsense\n  LocalForward 80")
        #expect(host("t", in: r)?.forwards.isEmpty == true)
    }

    @Test func simpleOptions() throws {
        let h = try #require(host("o", in: SSHConfigParser.parse("""
        Host o
            Compression yes
            ForwardAgent no
            RemoteCommand tmux attach
            SetEnv FOO=bar LANG=C
        """)))
        #expect(h.compression == true && h.forwardAgent == false)
        #expect(h.remoteCommand == "tmux attach")
        #expect(h.environment == ["FOO": "bar", "LANG": "C"])
    }

    @Test func matchBlocksAreSkippedAndCounted() throws {
        let r = SSHConfigParser.parse("""
        Host a
            User keep
        Match host b exec "true"
            User never
        Host c
        """)
        #expect(r.matchBlocks == 1)
        #expect(host("a", in: r)?.user == "keep")
        #expect(host("c", in: r)?.user == nil)
    }

    @Test func includesAreFollowedAndUnresolvedOnesCounted() throws {
        let r = SSHConfigParser.parse("""
        Include conf.d/*
        Include missing
        Host a
        """, includes: { $0 == "conf.d/*" ? ["Host included\n  User inc"] : nil })
        #expect(host("included", in: r)?.user == "inc")
        #expect(r.unresolvedIncludes == 1)
    }

    @Test func anIncludeLoopStops() {
        let r = SSHConfigParser.parse("Include loop", includes: { _ in ["Include loop\nHost x"] })
        #expect(r.hosts.contains { $0.alias == "x" })
    }

    @Test func unsupportedOptionsAreCounted() throws {
        let r = SSHConfigParser.parse("""
        Host a
            IdentitiesOnly yes
            StrictHostKeyChecking no
        Host b
            IdentitiesOnly yes
        """)
        #expect(r.ignoredOptions["identitiesonly"] == 2)
        #expect(r.ignoredOptions["stricthostkeychecking"] == 1)
    }

    @Test func aHostNameWithPercentHUsesTheAlias() throws {
        #expect(host("srv", in: SSHConfigParser.parse("Host srv\n  HostName %h.example.com"))?.hostname == "srv.example.com")
    }

    @Test func anInvalidPortKeepsTheDefault() throws {
        #expect(host("a", in: SSHConfigParser.parse("Host a\n  Port 99999"))?.port == 22)
    }
}
