import Foundation
import SupervisorKit
import Testing
@testable import VzctlMacApp

@MainActor struct StackPurgeConfirmationTests {
    @Test(arguments: [NativeLanguage.deDE, .enUS])
    func purgeWarnsAboutDiskLossWithoutOfferingForce(_ l: NativeLanguage) {
        let prompt = StackOperationPrompt(.purge, mode: nil, purge: nil, language: l)
        #expect(prompt.destructive && !prompt.offersForce)
        #expect(prompt.message.contains(l("Festplatten", "disks")))
        #expect(prompt.message.contains(l("unwiderruflich", "permanently")))
    }

    private func example() async throws -> (DemoProject, ProjectOperations, StackRequest) {
        let demo = try DemoProject(yaml: """
        apiVersion: hypernetwork/v1
        kind: Environment
        spec: {project: shop, vms: {web: {from: base}}}
        """, diagram: "{}")
        let model = ProjectOperations(project: demo.project, client: demo)
        await model.refreshStatus()
        return (demo, model, StackRequest(action: .purge, project: demo.project, journal: nil))
    }

    private func settle(_ model: ProjectOperations) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while model.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test(arguments: [false, true])
    func cancellingBeforeOrAfterPreviewNeverSubmits(_ loaded: Bool) async throws {
        let (demo, model, request) = try await example()
        let sheet = StackConfirmation()
        #expect(!sheet.allows(request, model: model))
        #expect(!sheet.submit(request, model: model, force: false))
        if loaded {
            await sheet.load(request, model: model)
            #expect(sheet.allows(request, model: model))
            let item = try #require(sheet.plan?.actions.first)
            #expect(item.heading(.deDE).contains("shop/web"))
            #expect(item.details(.deDE).contains("Instanz"))
            #expect(item.details(.enUS).contains("Owner"))
        }
        sheet.cancel()
        await sheet.load(request, model: model)
        #expect(!sheet.allows(request, model: model) && sheet.plan == nil)
        #expect(!sheet.submit(request, model: model, force: false))
        #expect(!model.busy && model.operation == nil && model.jobID == nil)
        #expect(try await demo.stackStatus(demo.project.id).inventory?.phase == "running")
    }

    @Test func changedConfigurationNeverReplacesTheDisplayedPlanOnSubmit() async throws {
        let (demo, model, request) = try await example()
        let sheet = StackConfirmation()
        await sheet.load(request, model: model)
        let token = try #require(sheet.plan?.planID)
        let yaml = await demo.config()
        try await demo.write(.config, text: yaml + "\n# edited", expected: yaml)
        await sheet.load(request, model: model)
        #expect(sheet.plan?.planID == token)
        #expect(sheet.submit(request, model: model, force: false))
        #expect(!sheet.submit(request, model: model, force: false))
        try await settle(model)
        #expect(model.operationError != nil && model.jobID == nil)
        #expect(try await demo.stackStatus(demo.project.id).inventory?.phase == "running")
    }

    @Test func confirmedRemovalRequiresAnExecutablePreviewForTheSameProject() async throws {
        let (_, model, request) = try await example()
        let sheet = StackConfirmation()
        await sheet.load(request, model: model)
        let rebound = SupervisorProject(id: model.project.id, path: "/other", name: model.project.name)
        let other = StackRequest(action: .purge, project: rebound, journal: nil)
        #expect(!sheet.submit(other, model: model, force: false))
        #expect(sheet.submit(request, model: model, force: false))
        try await settle(model)
        #expect(model.job?.status == .succeeded && model.job?.kind == "stack.down")
        #expect(model.status?.inventory?.items.first?.present == false)
        let blocked = StackConfirmation()
        await blocked.load(request, model: model)
        #expect(blocked.plan?.executable == false)
        #expect(!blocked.submit(request, model: model, force: false))
    }

    @Test func ordinaryDownDoesNotRequireOrLoadAPurgePlan() async throws {
        let (_, model, _) = try await example()
        let request = StackRequest(action: .down, project: model.project, journal: nil)
        let sheet = StackConfirmation()
        await sheet.load(request, model: model)
        #expect(sheet.plan == nil && sheet.allows(request, model: model))
        #expect(sheet.submit(request, model: model, force: false))
        try await settle(model)
        #expect(model.status?.inventory?.items.first?.present == true)
        #expect(model.status?.inventory?.phase == "down")
    }
}
