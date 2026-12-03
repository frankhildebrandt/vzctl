import AppKit
import ApplicationServices

/// The browser destination is unique per run. Only the app's private
/// /v1/stacks/{id}/status response contains its URL.
private struct IngressFixture {
    let path, title: String
    let address: URL
    let api, destination: WireFixture

    init() throws {
        let nonce = UUID().uuidString.lowercased()
        let path = "/ingress/" + nonce
        let title = "vzctl ingress " + nonce
        let http = try WireFixture(.loopback) { request, _ in
            guard request.method == "GET", request.path == path else { return .http(404, "") }
            return .http(200, "<!doctype html><meta charset=utf-8><title>\(title)</title><p>\(title)</p>",
                         mime: "text/html; charset=utf-8")
        }
        do {
            guard let port = UInt16(http.listenSpec.split(separator: ":").last ?? ""),
                  let address = URL(string: "http://127.0.0.1:\(port)" + path) else { throw Failure("Invalid fixture port") }
            let status = #"{"sections":{"ingress":{"ok":true,"data":{"enabled":true,"routes":[{"host":"127.0.0.1","to":"guest:80","url":"\#(address.absoluteString)"}]}}}}"#
            let project = #"{"id":"ingress-fixture","name":"ingress-fixture","path":"\#(http.state.path)"}"#
            api = try WireFixture { request, _ in
                guard request.method == "GET" else { return .http(405, "{}") }
                switch request.path {
                case "/v1/stacks": return .http(200, #"{"stacks":[\#(project)]}"#)
                case "/v1/stacks/ingress-fixture/status": return .http(200, status)
                case "/v1/vms": return .http(200, #"{"vms":[]}"#)
                case "/v1/images": return .http(200, #"{"images":[],"catalog":[]}"#)
                default: return .http(404, "{}")
                }
            }
            self.path = path
            self.title = title
            self.address = address
            destination = http
        } catch { http.close(); throw error }
    }

    var received: Bool { destination.requests.contains { $0.method == "GET" && $0.path == path } }
    func close() { api.close(); destination.close() }
}

@main private struct CheckIngressBrowser {
    static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data(("Ingress acceptance: " + error.localizedDescription + "\n").utf8)); exit(1) }
    }

    @MainActor private static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--probe"] {
            let fixture = try IngressFixture()
            defer { fixture.close() }
            // Probe the same serialized status and HTTP handler as CI, without
            // calling LaunchServices or starting any app.
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            p.arguments = ["-qfsS", "--noproxy", "*", "--max-time", "3", "--unix-socket", fixture.api.state.appending(path: "api.sock").path,
                           "http://localhost/v1/stacks/ingress-fixture/status"]
            p.standardOutput = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0,
                  let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sections = fields["sections"] as? [String: Any], let ingress = sections["ingress"] as? [String: Any],
                  let value = ingress["data"] as? [String: Any], let routes = value["routes"] as? [[String: String]],
                  routes.first?["url"] == fixture.address.absoluteString, !fixture.received else { throw Failure("Fixture status or idle listener mismatch") }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let (html, response) = try await session.data(from: fixture.address)
            guard (response as? HTTPURLResponse)?.statusCode == 200, fixture.received,
                  String(decoding: html, as: UTF8.self).contains("<title>" + fixture.title + "</title>") else { throw Failure("Fixture reply mismatch") }
            print("Ingress fixture probe passed (UDS, random loopback port and exact destination path).")
            return
        }

        let env = ProcessInfo.processInfo.environment
        guard args.count == 2, args[0] == "--browser", env["VZCTL_LAB_OPEN_INGRESS"] == "1",
              env["GITHUB_ACTIONS"] == "true", env["RUNNER_ENVIRONMENT"] == "github-hosted", env["RUNNER_OS"] == "macOS" else {
            throw Failure("Browser check requires the opted-in, GitHub-hosted macOS job.")
        }
        guard AXIsProcessTrusted() else { throw Failure("BLOCKED: hosted runner has no Accessibility access for the ingress click.") }
        let appURL = URL(fileURLWithPath: args[1])
        guard let appID = Bundle(url: appURL)?.bundleIdentifier, appID.hasPrefix("dev.vzctl.fixture.workspace.") else { throw Failure("Expected an isolated fixture app") }
        defer { UserDefaults.standard.removePersistentDomain(forName: appID) }
        let fixture = try IngressFixture()
        defer { fixture.close() }
        guard let browserURL = NSWorkspace.shared.urlForApplication(toOpen: fixture.address),
              let browserID = Bundle(url: browserURL)?.bundleIdentifier, browserID != appID else {
            throw Failure("BLOCKED: hosted runner has no default browser for HTTP.")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.environment = fixture.api.environment
        cfg.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        let (app, owned) = try await OwnedLabApp.open(appURL, configuration: cfg)
        defer { owned.closeAfterError() }
        let window = try window(AXUIElementCreateApplication(app.processIdentifier))
        let project = try node(window, id: "workspace.project.ingress-fixture")
        if AXUIElementPerformAction(project, kAXPressAction as CFString) != .success {
            guard AXUIElementSetAttributeValue(project, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else {
                throw Failure("Could not select the ingress fixture project")
            }
        }
        let link = try node(window, id: "stack.ingress.127.0.0.1")
        guard !fixture.received else { throw Failure("The fresh ingress destination was accessed before clicking.") }
        try press(link)
        // The title exists only in the HTTP response. Reading it from a window
        // of the registered HTTP handler also excludes speculative prefetches.
        let deadline = Date().addingTimeInterval(30)
        repeat {
            let windows = NSRunningApplication.runningApplications(withBundleIdentifier: browserID).flatMap {
                attribute(AXUIElementCreateApplication($0.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] ?? []
            }
            if fixture.received, windows.contains(where: {
                (attribute($0, kAXTitleAttribute) as? String)?.contains(fixture.title) == true
            }) {
                try owned.close()
                print("Ingress click reached \(browserID): exact loopback GET and matching rendered browser window title.")
                return
            }
            try await Task.sleep(for: .milliseconds(150))
        } while Date() < deadline
        throw Failure("Browser handoff unverified for \(browserID); matching HTTP GET: \(fixture.received), matching window title: false.")
    }
}
