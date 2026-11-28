import Foundation
import VzDaemonKit

/// Host-level routes: certs, DNS resolver, OIDC and host reboot.
extension RestRouter {
    // MARK: - Certs / DNS / OIDC / Host

    func routeCerts(method: String, rest: [String]) throws -> RestHTTPResponse {
        if rest == ["certs", "fingerprint"], method == "GET" {
            return try workerJSON(["certs", "fingerprint", "--format", "json"])
        }
        if rest == ["certs", "ca", "init"], method == "POST" {
            return try workerJSON(["certs", "ca", "init", "--format", "json"])
        }
        if rest == ["certs", "ca", "install"], method == "POST" {
            return try workerJSON(["certs", "ca", "install", "--format", "json"])
        }
        throw RestRouteError(404, .notFound, "certs route")
    }

    func routeDNS(
        request: RestHTTPRequest,
        method: String,
        rest: [String]
    ) throws -> RestHTTPResponse {
        if rest == ["dns", "status"], method == "GET" {
            return try rpcOK("dns.status")
        }
        if rest == ["dns", "bind-helper"], method == "POST" {
            var args = ["dns", "install-bind-helper", "--format", "json"]
            // osascript elevation runs as root without SUDO_UID — pin calling user.
            args += ["--allow-uid", String(getuid())]
            return try workerJSONPrivileged(args)
        }
        if rest == ["dns", "resolver"] {
            switch method {
            case "POST":
                return try workerJSONPrivileged(dnsResolverArgs(install: true, request: request))
            case "DELETE":
                return try workerJSONPrivileged(dnsResolverArgs(install: false, request: request))
            default:
                break
            }
        }
        throw RestRouteError(404, .notFound, "dns route")
    }

    /// `POST/DELETE /v1/dns/resolver` — body or query: `config` and/or `project`.
    func dnsResolverArgs(install: Bool, request: RestHTTPRequest) throws -> [String] {
        let obj = (try? bodyObject(request)) ?? [:]
        let config: String? = {
            if case let .string(value)? = obj["config"], !value.isEmpty { return value }
            if let value = request.query["config"], !value.isEmpty { return value }
            return nil
        }()
        let project: String? = {
            if case let .string(value)? = obj["project"], !value.isEmpty { return value }
            if let value = request.query["project"], !value.isEmpty { return value }
            return nil
        }()
        guard config != nil || project != nil else {
            throw RestRouteError(
                400,
                .badRequest,
                "dns resolver requires config and/or project"
            )
        }
        var args = [
            "dns",
            install ? "install-resolver" : "uninstall-resolver",
            "--format",
            "json",
        ]
        if let config {
            args += ["--config", config]
        }
        if let project {
            args += ["--project", project]
        }
        return args
    }

    func routeOIDC(
        request: RestHTTPRequest,
        method: String,
        rest: [String]
    ) throws -> RestHTTPResponse {
        if rest == ["oidc", "status"], method == "GET" {
            return try workerJSON(["oidc", "status", "--format", "json"])
        }
        if rest == ["oidc", "uplink"] {
            let url = stateDirectory
                .appendingPathComponent("config", isDirectory: true)
                .appendingPathComponent("oidc-uplink.yaml")
            if method == "GET" {
                if FileManager.default.fileExists(atPath: url.path) {
                    let text = try String(contentsOf: url, encoding: .utf8)
                    return RestHTTPResponse.text(200, text, contentType: "text/yaml; charset=utf-8")
                }
                return RestHTTPResponse.text(200, "", contentType: "text/yaml; charset=utf-8")
            }
            if method == "PUT" {
                let content = try bodyText(request)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try content.write(to: url, atomically: true, encoding: .utf8)
                return try RestHTTPResponse.jsonValue(200, .object(["ok": .bool(true)]))
            }
        }
        throw RestRouteError(404, .notFound, "oidc route")
    }

    func hostReboot() throws -> RestHTTPResponse {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "tell application \"System Events\" to restart"]
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus == 0 {
            return try RestHTTPResponse.jsonValue(200, .object(["ok": .bool(true)]))
        }
        throw RestRouteError(500, .internalError, "host reboot failed or cancelled")
    }
}
