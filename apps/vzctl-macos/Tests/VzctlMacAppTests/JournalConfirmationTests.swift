import Foundation
import SupervisorKit
import Testing
@testable import VzctlMacApp

struct JournalConfirmationTests {
    @Test(arguments: [("true", true), ("false", false), ("null", nil), ("", nil)])
    func statusAndDiffDecodeTheSameJournalOptions(value: String, expected: Bool?) throws {
        let flag = value.isEmpty ? "" : #","purge":\#(value)"#
        let journal = #"{"id":"j7","step":"stop","status":"failed","resumable":true,"mode":"down"\#(flag)}"#
        let status = #"{"sections":{"apply":{"ok":true,"data":{"journal":\#(journal),"lease":null}}}}"#
        let diff = #"{"actions":[],"journal":\#(journal)}"#
        let recovery = try #require(JSONDecoder().decode(StackStatus.self, from: Data(status.utf8)).recovery?.journal)
        let plan = try #require(JSONDecoder().decode(StackPlan.self, from: Data(diff.utf8)).journal)
        #expect(recovery.id == "j7" && recovery.id == plan.id)
        #expect(recovery.mode == "down" && plan.mode == "down")
        #expect(recovery.purge == expected && plan.purge == expected)
    }

    @Test(arguments: [NativeLanguage.deDE, .enUS])
    func purgeExplicitlyConfirmsPermanentDiskLoss(_ l: NativeLanguage) {
        let prompt = StackOperationPrompt(.resume, mode: "down", purge: true, language: l)
        #expect(prompt.destructive && !prompt.offersForce)
        #expect(prompt.message.contains("down --purge"))
        #expect(prompt.message.contains(l("unwiderruflich", "permanently")))
        #expect(prompt.message.contains(l("Festplatten", "virtual disks")))
        #expect(prompt.button == l("VMs und Festplatten löschen", "Delete VMs and disks"))
    }

    @Test(arguments: [NativeLanguage.deDE, .enUS])
    func uncertainRecoveryWarnsOfPossibleLoss(_ l: NativeLanguage) {
        for (mode, purge): (String?, Bool?) in [("down", nil), ("unexpected", false), (nil, nil)] {
            let prompt = StackOperationPrompt(.resume, mode: mode, purge: purge, language: l)
            #expect(prompt.destructive)
            #expect(!prompt.offersForce)
            #expect(prompt.message.contains(l("können VMs", "may permanently delete VMs")))
            #expect(prompt.button.contains(l("Löschrisiko", "risk of deletion")))
        }
    }

    @Test func ordinaryResumeAndAbortAvoidPurgeWarnings() {
        for mode in ["up", "apply"] {
            for purge: Bool? in [nil, false] {
                let prompt = StackOperationPrompt(.resume, mode: mode, purge: purge, language: .enUS)
                #expect(!prompt.destructive && prompt.offersForce)
                #expect(prompt.message == StackOperation.resume.explanation(.enUS))
            }
        }
        let down = StackOperationPrompt(.resume, mode: "down", purge: false, language: .enUS)
        #expect(!down.destructive && !down.offersForce)
        #expect(down.message == StackOperation.down.explanation(.enUS))
        let abort = StackOperationPrompt(.abort, mode: "down", purge: true, language: .enUS)
        #expect(abort.destructive && !abort.offersForce)
        #expect(abort.message == StackOperation.abort.explanation(.enUS))
    }
}
