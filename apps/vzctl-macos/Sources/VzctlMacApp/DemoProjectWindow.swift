import NativeToolsKit
import SupervisorKit
import SwiftUI

struct DemoProjectWindow: View {
    @Environment(\.language) private var l
    @State private var demo: DemoProject?
    @State private var error: NativeMessage?

    var body: some View {
        Group {
            if let demo {
                DemoWorkspace(demo: demo)
            } else if let error {
                ContentUnavailableView(l("Beispielprojekt nicht verfügbar", "Example project unavailable"),
                                       systemImage: "folder.badge.questionmark", description: Text(error.text(l)))
            } else { ProgressView() }
        }
        .frame(minWidth: 700, minHeight: 450)
        .task {
            guard demo == nil, error == nil else { return }
            do {
                guard let directory = Bundle.main.resourceURL?.appendingPathComponent("Demo") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let yaml = try String(contentsOf: directory.appendingPathComponent("hypernetwork.config.yaml"), encoding: .utf8)
                let diagram = try String(contentsOf: directory.appendingPathComponent("diagram.json"), encoding: .utf8)
                demo = try DemoProject(yaml: yaml, diagram: diagram)
            } catch { self.error = NativeMessage(error) }
        }
    }
}

private struct DemoWorkspace: View {
    private enum Page { case operations, topology }
    @Environment(\.language) private var l
    @Environment(\.controlActiveState) private var activation
    let demo: DemoProject
    @State private var operations: ProjectOperations
    @State private var page: Page = .operations
    @State private var editor: NativeToolSession?
    @State private var windowID = UUID()

    init(demo: DemoProject) {
        self.demo = demo
        _operations = State(initialValue: ProjectOperations(project: demo.project, client: demo))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(l("Aufträge und Änderungen gelten nur in diesem Demofenster.",
                        "Jobs and changes apply only to this demo window."),
                      systemImage: "info.circle").foregroundStyle(.secondary)
                Spacer()
                Picker(l("Ansicht", "View"), selection: $page) {
                    Text(l("Betrieb", "Operations")).tag(Page.operations)
                    Text(l("Topologie", "Topology")).tag(Page.topology)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityIdentifier("demo.pages")
            }.padding()
            Divider()
            ZStack {
                if page == .operations {
                    ProjectOperationsView(model: operations, refreshID: 0)
                }
                if let editor {
                    if let error = editor.error, page == .topology {
                        ContentUnavailableView(l("Topologie nicht verfügbar", "Topology unavailable"), systemImage: "exclamationmark.triangle",
                                               description: Text(error.text(l)))
                    } else {
                        NativeToolView(session: editor, language: l, active: page == .topology)
                            .allowsHitTesting(page == .topology)
                            .accessibilityHidden(page != .topology)
                            .accessibilityIdentifier("demo.topology")
                    }
                }
            }
        }
        .navigationTitle("Demo · " + demo.project.name)
        .onChange(of: page) { _, page in
            if page == .topology {
                if editor == nil { editor = NativeToolSession(project: demo.project, windowID: windowID, files: demo) }
                else { editor?.fitTopology() }
            }
        }
        .onChange(of: activation) { _, state in
            if state == .key, page == .topology { editor?.fitTopology() }
        }
        .windowDismissBehavior(editor?.topology?.saving == true ? .disabled : .automatic)
        .onDisappear { editor?.close() }
    }
}
