import Foundation
import WebKit

@MainActor
final class EmbedAssets: NSObject, WKURLSchemeHandler {
    static let scheme = "vzctl-embed"
    static let host = "bundle"
    let page: URL
    private let tool: NativeTool
    private let directory: URL

    init(tool: NativeTool, directory: URL) {
        self.tool = tool
        self.directory = directory
        page = URL(string: "\(Self.scheme)://\(Self.host)/\(tool.rawValue).html")!
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let mime = ["html": "text/html", "js": "application/javascript", "css": "text/css"]
        guard task.request.httpMethod == "GET", let url = task.request.url,
              let type = mime[url.pathExtension] else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let file = "\(tool.rawValue).\(url.pathExtension)"
        guard url.absoluteString == "\(Self.scheme)://\(Self.host)/\(file)" else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent(file), options: .mappedIfSafe)
            task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count,
                                        textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        } catch { task.didFailWithError(URLError(.fileDoesNotExist)) }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        // All three immutable files finish synchronously in start().
    }

    // Apply the rule list before the very first navigation. HTML also declares
    // its CSP; this host-owned policy covers subresources and outgoing HTTP.
    static let offlineRules = Task { @MainActor in
        try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "vzctl-native-embed-offline-v1",
            encodedContentRuleList: """
            [
              {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^vzctl-embed://bundle/"},"action":{"type":"ignore-previous-rules"}},
              {"trigger":{"url-filter":"^data:image/","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}
            ]
            """
        )
    }
}
