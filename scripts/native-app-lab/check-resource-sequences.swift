// Each sequence starts with a fresh private supervisor and a CLI fixture.
// The probe submits over its socket. Window runs submit only through app controls.
import AppKit

private typealias JSON = [String: Any]

func checkImageSequence(_ ui: Window?, lab: Lab) throws {
    let alias = "ubuntu-22.04", tag = "lab-v2"
    let localRow = "images.local." + alias
    let before = try lab.request("images")["images"] as? [JSON]
    guard before?.count == 1, let original = before?.first, original["alias"] as? String == "ubuntu"
    else { throw Failure("Expected only the pre-existing ubuntu image") }
    var expected = lab.actions, jobIDs = Set<String>()
    if let ui {
        try ui.click("workspace.images")
        try ui.chooseAlias(alias)
        _ = try wait("catalog-only image") { ui.find(localRow) == nil && ui.find("images.tag") == nil ? true : nil }
    }

    for (action, label) in [("pull", "Heruntergeladen"), ("bake", "Gebacken"), ("seal", "Versiegelt")] {
        let target = action == "pull" ? alias : alias + "@" + tag
        let log = "fixture " + action + " " + target
        let id: String
        if let ui {
            if action == "bake" {
                try ui.edit("images.tag", "bad/tag")
                for button in ["images.bake", "images.seal", "images.rebake"] {
                    _ = try wait("disabled " + button) {
                        ui.find(button).flatMap { read($0, kAXEnabledAttribute) as? Bool == false ? true : nil }
                    }
                }
                guard read(try ui.control("images.pull"), kAXEnabledAttribute) as? Bool == true,
                      lab.actions == expected else { throw Failure("Invalid tag affected Pull or submitted an action") }
                try ui.edit("images.tag", tag)
            }
            // A previous job can still be visible while SwiftUI applies the submission.
            // Match this action's log first, then read the ID shown next to it.
            try ui.click("images." + action) { _ = try ui.text("images.job.logs", contains: log) }
            _ = try ui.text("images.job.status", contains: "Erfolgreich")
            let field = try ui.control("images.job.id")
            guard let uuid = nodes(field).flatMap(labels).first(where: { UUID(uuidString: $0) != nil }) else {
                throw Failure("Missing displayed job ID for " + action)
            }
            id = uuid
            _ = try ui.text(localRow, contains: label)
            if action != "pull" { _ = try ui.text(localRow, contains: tag) }
        } else {
            let accepted = try lab.request("images/" + alias + "/" + action, post: action == "pull" ? [:] : ["tag": tag])
            guard let uuid = accepted["jobId"] as? String else { throw Failure("Missing job ID for " + action) }
            id = uuid
        }
        let job: JSON = try wait("terminal " + action + " " + id) {
            guard let job = try? lab.request("jobs/" + id), let state = job["status"] as? String,
                  ["succeeded", "failed"].contains(state) else { return nil }
            return job
        }
        guard jobIDs.insert(id).inserted, job["status"] as? String == "succeeded", job["jobId"] as? String == id,
              job["kind"] as? String == "image." + action, (job["log"] as? [String])?.contains(log) == true
        else { throw Failure("Wrong terminal job for " + target + ": " + String(describing: job)) }
        expected.append("image " + action + " " + alias + (action == "pull" ? "" : " --tag " + tag) + " --format json")
        let rows = try lab.request("images")["images"] as? [JSON]
        let baked = action != "pull", sealed = action == "seal"
        guard lab.actions == expected, rows?.count == 2,
              let kept = rows?.first(where: { $0["alias"] as? String == "ubuntu" }), NSDictionary(dictionary: kept).isEqual(to: original),
              let row = rows?.first(where: { $0["alias"] as? String == alias }), let tags = row["tags"] as? [JSON],
              row["baked"] as? Bool == baked, row["sealed"] as? Bool == sealed,
              let path = row["path"] as? String, try String(contentsOfFile: path, encoding: .utf8) == log,
              tags.count == (baked ? 1 : 0), !baked || (tags.first?["tag"] as? String == tag &&
                tags.first?["baked"] as? Bool == true && tags.first?["sealed"] as? Bool == sealed && tags.first?["path"] as? String == path)
        else { throw Failure("Unexpected inventory or worker calls after " + action + ": " + String(describing: rows)) }
        print("image.\(action) \(target) job=\(id) succeeded; fixture baked=\(baked) sealed=\(sealed)")
    }
}

func checkContainerSequence(_ ui: Window?, lab: Lab) throws {
    let path = "projects/edge-dmz/containers", id = "c0ffee123456", fullID = id + String(repeating: "a", count: 52)
    let name = "lab-worker", image = "fixture/echo:local", env = "GREETING=hello lab", port = "127.0.0.1:8080:80"
    func rows() throws -> [JSON] {
        let summary = try lab.request(path)["summary"] as? JSON
        guard let rows = summary?["containers"] as? [JSON] else { throw Failure("Missing container list") }
        return rows
    }
    let before = try rows()
    guard before.count == 1, before[0]["id"] as? String == "a11111111111"
    else { throw Failure("Unexpected initial container fixture") }
    var expected = lab.actions
    func verify(state: String, start: Int) throws {
        let started = "2026-01-01T00:00:0" + String(start) + "Z"
        if let ui {
            for needle in [fullID, name, env, "8080", state, started] {
                _ = try ui.text("resources.container.inspect", contains: needle)
            }
        }
        let list = try rows()
        let summary = try lab.request(path + "/" + id)["summary"] as? JSON
        let inspect = summary?["inspect"] as? JSON
        let config = inspect?["Config"] as? JSON
        let status = inspect?["State"] as? [String: String]
        let bindings = (inspect?["HostConfig"] as? JSON)?["PortBindings"] as? [String: [[String: String]]]
        guard lab.actions == expected, list.count == 2, let original = list.first(where: { $0["id"] as? String == "a11111111111" }),
              NSDictionary(dictionary: original).isEqual(to: before[0]), let row = list.first(where: { $0["id"] as? String == id }),
              row["names"] as? String == name, row["image"] as? String == image, row["state"] as? String == state,
              inspect?["Id"] as? String == fullID, inspect?["Name"] as? String == "/" + name,
              status?["Status"] == state, status?["StartedAt"] == started,
              config?["Image"] as? String == image, config?["Env"] as? [String] == [env],
              bindings?["80/tcp"] == [["HostIp": "127.0.0.1", "HostPort": "8080"]]
        else { throw Failure("Unexpected container state or calls: \(String(describing: inspect)), \(lab.actions)") }
    }

    if let ui {
        try ui.click("workspace.project.edge-dmz")
        try ui.click("workspace.containers")
        try ui.click("resources.container.run") { _ = try ui.control("resources.run.image") }
        for (field, value) in [("image", image), ("name", name), ("env", env), ("ports", port)] {
            try ui.edit("resources.run." + field, value)
        }
        try ui.click("resources.run.submit") {
            _ = try ui.text("resources.container.logs", contains: "fixture-log-edge-dmz")
        }
        try ui.inspect(contains: fullID)
    } else {
        let result = try lab.request(path, post: ["image": image, "name": name, "env": [env], "ports": [port]])
        guard (result["summary"] as? JSON)?["container_id"] as? String == fullID else { throw Failure("Wrong run ID") }
    }
    expected.append("docker run --project edge-dmz --format json --name \(name) --env \(env) -p \(port) --image \(image)")
    try verify(state: "running", start: 1)

    for (action, state, generation) in [("stop", "exited", 1), ("start", "running", 2), ("restart", "running", 3)] {
        if let ui {
            let button = "resources.container." + action + "." + id
            if action == "start" {
                try ui.click(button)
            } else {
                let title = action == "stop" ? "Container stoppen?" : "Container neu starten?"
                try ui.click(button) { try ui.dialog("Abbrechen", expectedText: [title, name]) }
                try verify(state: "running", start: action == "stop" ? 1 : 2)
                try ui.click(button) {
                    try ui.dialog(action == "stop" ? "Stoppen" : "Neu starten", expectedText: [title, name])
                }
            }
        } else {
            _ = try lab.request(path + "/" + id + "/" + action, post: [:])
        }
        expected.append("docker --project edge-dmz --format json \(action) \(id)")
        try verify(state: state, start: generation)
    }
    if let ui {
        try ui.click("resources.container.back")
        for label in [name, image, "Up", "172.17.0.3", "127.0.0.1:8080->80/tcp"] {
            _ = try ui.text("resources.container." + id, contains: label)
        }
    }
    print("docker fixture \(id): run (\(name), \(port), \(env)) -> stop -> start -> restart; four calls, final state running")
}
