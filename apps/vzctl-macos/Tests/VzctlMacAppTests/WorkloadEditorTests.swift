import Foundation
import SupervisorKit
import Testing
@testable import VzctlMacApp

@MainActor struct WorkloadEditorTests {
    @Test func containerDraftsRoundTripAndKeepOnlyTheChosenSource() throws {
        let built = TopologyDocument.Container(name: "api", build: .init(context: "build/api", target: "runtime", args: [.init("A", "1=2")]),
                                               ports: ["8080:80"], env: [.init("LOG", "debug")], restart: "always")
        #expect(try ContainerDraft(built).container() == built)

        var draft = ContainerDraft(built)
        draft.source = .image
        draft.image = " nginx "
        let image = try draft.container()
        #expect(image.image == "nginx" && image.build == nil)

        draft.env = "NOVALUE"
        #expect(throws: NativeMessage.self) { try draft.container() }
    }

    @Test func composeDraftsSplitProfilesAndEnvFiles() {
        var draft = ComposeDraft()
        draft.file = "compose.yaml"
        #expect(draft.compose.isShortForm)
        draft.profiles = "dev, test  ops"
        draft.envFiles = "a.env\n\n b.env "
        draft.build = .never
        #expect(draft.compose == .init(file: "compose.yaml", profiles: ["dev", "test", "ops"], envFiles: ["a.env", "b.env"], build: .never))
        #expect(ComposeDraft(draft.compose).compose == draft.compose)
    }

    @Test func pickedFilesBecomeStackRelative() {
        #expect(WorkloadText.stackPath(URL(fileURLWithPath: "/lab/stack/build/api"), in: "/lab/stack") == "build/api")
        #expect(WorkloadText.stackPath(URL(fileURLWithPath: "/lab/stack-2/x.yaml"), in: "/lab/stack") == "/lab/stack-2/x.yaml")
    }

    @Test func removingWorkloadsWaitsForConfirmation() async {
        let model = TopologyEditorModel(project: .init(id: "t", path: "/t", name: "t"), windowID: UUID(), files: TopologyFixture())
        await model.load()
        model.change { try $0.updateVM("a", .init(roles: ["docker"])) }
        model.change { try $0.setContainer(.init(name: "web", image: "nginx"), on: "a") }
        model.change { try $0.setComposeFile(.init(file: "compose.yaml"), on: "a") }
        #expect(model.document?.vm("a")?.hasWorkloads == true)

        model.requestRemoval(.container(vm: "a", name: "web"))
        #expect(model.document?.vm("a")?.containers.count == 1)
        model.confirmDeletion(model.deletion!)
        model.requestRemoval(.composeFile(vm: "a", file: "compose.yaml"))
        model.confirmDeletion(model.deletion!)
        #expect(model.document?.vm("a")?.hasWorkloads == false)
        #expect(model.error == nil)
    }
}
