import Testing
import Foundation
@testable import CerberusModels

@Suite("Identity names")
struct IdentityNameTests {
    private let a = UUID(), b = UUID(), c = UUID()

    @Test("Names are compared without case, accents or surrounding spaces")
    func comparison() {
        #expect(IdentityName.key("  Prod Café ") == IdentityName.key("prod cafe"))
    }

    @Test("A blank name is refused")
    func blank() {
        #expect(IdentityName.problem(with: "   ", among: []) == .empty)
    }

    @Test("A name another identity has is refused, and says whose")
    func taken() {
        let others = [(id: a, name: "Prod")]
        #expect(IdentityName.problem(with: " prod", among: others) == .taken(by: "Prod"))
        #expect(IdentityName.problem(with: "Staging", among: others) == nil)
    }

    @Test("An identity may keep its own name")
    func ownName() {
        #expect(IdentityName.problem(with: "Prod", among: [(id: a, name: "Prod")], excluding: a) == nil)
    }

    @Test("Unique appends a number only when needed")
    func unique() {
        #expect(IdentityName.unique("root@web", among: ["other"]) == "root@web")
        #expect(IdentityName.unique("root@web", among: ["Root@web"]) == "root@web 2")
        #expect(IdentityName.unique("root@web", among: ["root@web", "root@web 2"]) == "root@web 3")
        #expect(IdentityName.unique("  ", among: []) == "Identity")
    }

    @Test("Repair renames later duplicates and blanks, and leaves the first alone")
    func repair() {
        let renames = IdentityName.repairs(for: [(a, "Prod"), (b, "prod"), (c, "")])
        #expect(renames[a] == nil)
        #expect(renames[b] == "prod 2")
        #expect(renames[c] == "Identity")
        #expect(IdentityName.repairs(for: [(a, "One"), (b, "Two")]).isEmpty)
    }

    @Test("Repaired names do not clash with each other")
    func repairedDistinct() {
        let d = UUID()
        let renames = IdentityName.repairs(for: [(a, "x"), (b, "x"), (c, "x"), (d, "x 2")])
        let all = ["x", renames[b]!, renames[c]!, "x 2"].map(IdentityName.key)
        #expect(Set(all).count == 4)
    }
}
