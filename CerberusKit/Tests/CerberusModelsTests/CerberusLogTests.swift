import Testing
import Foundation
import SwiftData
@testable import CerberusModels

@Suite("The app log")
struct CerberusLogTests {
    private enum Sample: Error { case brokenThing(String) }

    @Test("An error is described with its type, its case and its message")
    func describing() {
        let text = CerberusLog.describe(Sample.brokenThing("disk"))
        #expect(text.contains("Sample"))
        #expect(text.contains("brokenThing"))
        #expect(text.contains("disk"))
    }

    @Test("A system error keeps its domain and code")
    func systemError() {
        let text = CerberusLog.describe(NSError(domain: "NSPOSIXErrorDomain", code: 61, userInfo: [NSLocalizedDescriptionKey: "Connection refused"]))
        #expect(text.contains("Connection refused") && text.contains("NSPOSIXErrorDomain") && text.contains("61"))
    }

    @Test("Logging never throws or crashes, whatever the text")
    func writing() {
        CerberusLog.info("test", "plain")
        CerberusLog.warning("test", "")
        CerberusLog.error("test", "with a percent % and \u{1F600} and a newline\nand more", Sample.brokenThing("x"))
        CerberusLog.caught(Sample.brokenThing("caught"), note: "a note")
    }

    @Test("Saving and fetching through the logged helpers work normally")
    @MainActor
    func contextHelpers() throws {
        let context = ModelContext(try CerberusSchema.localContainer(inMemory: true))
        context.insert(SSHHost(name: "h", hostname: "h"))
        context.saveLogged()
        #expect(context.fetchLogged(FetchDescriptor<SSHHost>()).count == 1)
    }
}
