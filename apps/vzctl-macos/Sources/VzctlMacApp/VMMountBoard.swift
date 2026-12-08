import SupervisorKit
import SwiftUI

/// Shared folders of one VM as host → guest bridges. Dropping a Finder folder
/// opens the mount editor with that folder (or its project volume) selected.
struct VMMountBoard: View {
    @Environment(\.language) private var l
    @Environment(\.workspacePalette) private var palette
    let bindings: [MountBinding]
    let guest: String
    /// Project volumes by name; nil for VMs without a declaration.
    let volumes: [String: String]?
    let editable: Bool
    let add: (String?) -> Void
    let unmount: (MountBinding) -> Void
    @State private var dropping = false
    @State private var dropIssue: NativeMessage?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if bindings.isEmpty { emptyState } else {
                    summary
                    ForEach(bindings) { item in
                        MountCard(binding: item, guest: guest, editable: editable) { unmount(item) }
                    }
                    dropZone
                }
                if let dropIssue { Label(dropIssue.text(l), systemImage: "exclamationmark.triangle").foregroundStyle(palette.warning) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .dropDestination(for: URL.self) { urls, _ in accept(urls) } isTargeted: { dropping = $0 && editable }
    }

    private var summary: some View {
        let active = bindings.count { $0.status == .active }
        return HStack(alignment: .firstTextBaseline) {
            Text(l("Geteilte Ordner", "Shared folders")).font(.headline)
            Text(l("\(active) von \(bindings.count) eingehängt", "\(active) of \(bindings.count) mounted"))
                .foregroundStyle(palette.muted)
            Spacer()
            Text(verbatim: "virtiofs").font(.caption.monospaced()).foregroundStyle(palette.muted)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.badge.plus").font(.system(size: 36, weight: .light))
                .foregroundStyle(dropping ? palette.accent : palette.muted)
                .symbolEffect(.bounce, value: dropping)
            Text(l("Noch keine geteilten Ordner", "No shared folders yet")).font(.title3.weight(.semibold))
            Text(hint).foregroundStyle(palette.muted).multilineTextAlignment(.center)
            Button(l("Mount hinzufügen …", "Add mount…"), systemImage: "externaldrive.badge.plus") { add(nil) }
                .disabled(!editable)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .background(dropBackground(cornerRadius: 16))
    }

    private var dropZone: some View {
        Label(hint, systemImage: dropping ? "folder.fill.badge.plus" : "folder.badge.plus")
            .foregroundStyle(dropping ? palette.accent : palette.muted)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(dropBackground(cornerRadius: 12))
            .opacity(editable ? 1 : 0.5)
    }

    private var hint: String {
        volumes == nil
            ? l("Ordner aus dem Finder hierher ziehen, um ihn einzuhängen.", "Drag a folder from Finder here to mount it.")
            : l("Ordner eines Projekt-Volumes hierher ziehen, um es einzuhängen.", "Drag the folder of a project volume here to mount it.")
    }

    private func dropBackground(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(dropping ? palette.accent.opacity(0.08) : .clear)
            .strokeBorder(dropping ? palette.accent : palette.line, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            .animation(.easeOut(duration: 0.15), value: dropping)
    }

    /// Opens the editor for the first dropped folder. Declared VMs can only
    /// mount project volumes, so the folder must belong to one.
    private func accept(_ urls: [URL]) -> Bool {
        dropIssue = nil
        guard editable, let url = urls.first, (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            return false
        }
        guard let volumes else { add(url.path); return true }
        guard let volume = MountBinding.volume(for: url, in: volumes) else {
            dropIssue = NativeMessage("\(url.lastPathComponent) ist kein Projekt-Volume. Zuerst unter spec.volumes anlegen.",
                                      "\(url.lastPathComponent) is not a project volume. Add it under spec.volumes first.")
            return false
        }
        add(volume)
        return true
    }
}
