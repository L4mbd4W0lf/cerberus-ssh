import Foundation
import Testing
@testable import CerberusVault

@Suite("Automatic backup schedule")
struct BackupScheduleTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aFirstBackupIsAlwaysDue() {
        for f in BackupFrequency.allCases { #expect(BackupSchedule.isDue(lastBackupAt: nil, frequency: f, now: now)) }
    }

    @Test func dueOnlyOnceTheIntervalHasPassed() {
        let a = now.addingTimeInterval(-BackupFrequency.weekly.interval + 60)
        let b = now.addingTimeInterval(-BackupFrequency.weekly.interval)
        #expect(!BackupSchedule.isDue(lastBackupAt: a, frequency: .weekly, now: now))
        #expect(BackupSchedule.isDue(lastBackupAt: b, frequency: .weekly, now: now))
        #expect(BackupSchedule.isDue(lastBackupAt: a, frequency: .daily, now: now))
    }

    @Test func nextDueIsNeverInThePast() {
        let long = now.addingTimeInterval(-90 * 86_400)
        #expect(BackupSchedule.nextDue(lastBackupAt: long, frequency: .daily, now: now) == now)
        let recent = now.addingTimeInterval(-3600)
        #expect(BackupSchedule.nextDue(lastBackupAt: recent, frequency: .daily, now: now) == recent.addingTimeInterval(86_400))
    }

    @Test func fileNamesSortByTime() {
        let early = BackupSchedule.fileName(for: Date(timeIntervalSince1970: 1_700_000_000))
        let late = BackupSchedule.fileName(for: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(early < late)
        #expect(BackupSchedule.isAutomaticBackup(early))
        #expect(early.hasSuffix(".cerberusvault"))
    }

    @Test func pruningKeepsTheNewestAndOnlyTouchesItsOwnFiles() {
        let names = [
            "CerberusSSH auto 2026-01-01 000000.cerberusvault",
            "CerberusSSH auto 2026-01-02 000000.cerberusvault",
            "CerberusSSH auto 2026-01-03 000000.cerberusvault",
            "CerberusSSH auto 2026-01-04 000000.cerberusvault",
            "CerberusSSH 2026-01-05.cerberusvault",  // a person's own export
            "notes.txt",
            "CerberusSSH auto 2026-01-06 000000.txt",
        ]
        #expect(BackupSchedule.namesToDelete(among: names, keep: 2) == [
            "CerberusSSH auto 2026-01-02 000000.cerberusvault",
            "CerberusSSH auto 2026-01-01 000000.cerberusvault",
        ])
        #expect(BackupSchedule.namesToDelete(among: names, keep: 4).isEmpty)
        #expect(BackupSchedule.namesToDelete(among: names, keep: 10).isEmpty)
    }

    @Test func aNonsenseKeepCountNeverDeletesTheNewest() {
        let names = [
            "CerberusSSH auto 2026-01-01 000000.cerberusvault",
            "CerberusSSH auto 2026-01-02 000000.cerberusvault",
        ]
        #expect(BackupSchedule.namesToDelete(among: names, keep: 0) == ["CerberusSSH auto 2026-01-01 000000.cerberusvault"])
        #expect(BackupSchedule.namesToDelete(among: names, keep: -3) == ["CerberusSSH auto 2026-01-01 000000.cerberusvault"])
        #expect(BackupSchedule.namesToDelete(among: [names[0]], keep: 0).isEmpty)
    }

    @Test func storedFrequencyFallsBackToWeekly() {
        #expect(BackupFrequency(stored: "daily") == .daily)
        #expect(BackupFrequency(stored: "hourly") == .weekly)
    }
}
