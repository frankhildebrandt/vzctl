import SupervisorKit
import SwiftUI
import WebKit

extension EnvironmentValues {
    @Entry public var nativeToolTheme: NativeTheme = .system
}

public struct NativeToolView: NSViewRepresentable {
    @Environment(\.nativeToolTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    public let session: NativeToolSession
    public let language: NativeLanguage
    public let active: Bool
    public init(session: NativeToolSession, language: NativeLanguage = .system, active: Bool = true) {
        self.session = session
        self.language = language
        self.active = active
    }

    public func makeNSView(context: Context) -> NSView {
        let host = NativeToolHost(directory: Bundle.main.resourceURL?.appendingPathComponent("NativeEmbeds"))
        host.isHidden = !active
        host.mount(session, language: language, theme: theme, colorScheme: colorScheme)
        return host
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        nsView.isHidden = !active
        (nsView as? NativeToolHost)?.mount(session, language: language, theme: theme, colorScheme: colorScheme)
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Void) {
        (nsView as? NativeToolHost)?.unmount()
    }
}

@MainActor
final class NativeToolHost: NSView, WKNavigationDelegate, WKUIDelegate {
    private static let channel = "vzctlEmbed"
    private let directory: URL?
    private var page: URL?
    private var webView: WKWebView?
    private var session: NativeToolSession?
    private var setup: Task<Void, Never>?

    init(directory: URL?) {
        self.directory = directory
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func mount(_ new: NativeToolSession, language: NativeLanguage = .system,
               theme: NativeTheme = .system, colorScheme: ColorScheme = .light) {
        let resolvedTheme: NativeTheme = switch theme {
        case .system: colorScheme == .dark ? .dark : .light
        default: theme
        }
        if session === new {
            let languageChanged = new.language != language
            let themeChanged = new.theme != resolvedTheme
            new.language = language
            new.theme = resolvedTheme
            guard new.ready || new.closed else { return }
            if languageChanged {
                send("ui.locale", ["locale": language("deDE", "enUS")])
            }
            if themeChanged { send("ui.theme", ["theme": resolvedTheme.rawValue]) }
            return
        }
        unmount()
        // A live session belongs to exactly one web view.
        guard new.host == nil, !new.closed, new.error == nil else { return }
        session = new
        new.host = self
        new.language = language
        new.theme = resolvedTheme
        guard let directory else {
            new.fail(NativeMessage("Die lokalen Werkzeugdateien fehlen.", "Local tool files are missing."))
            return
        }
        let assets = EmbedAssets(tool: new.tool, directory: directory)
        page = assets.page
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(assets, forURLScheme: EmbedAssets.scheme)
        let controller = config.userContentController
        controller.add(Inbox(owner: self), contentWorld: .page, name: Self.channel)
        do {
            let json = try JSONSerialization.data(withJSONObject: new.contextFields, options: [.sortedKeys])
            let source = """
            Object.defineProperty(window, 'vzctlLocale', { value: '\(language("deDE", "enUS"))' });
            Object.defineProperty(window, 'vzctlTheme', { value: '\(resolvedTheme.rawValue)' });
            Object.defineProperty(window, 'vzctlEmbed', {
              value: Object.freeze(\(String(decoding: json, as: UTF8.self))), writable: false, configurable: false
            });
            """
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        } catch {
            new.fail(NativeMessage("Der Werkzeugkontext konnte nicht geladen werden.", "Could not load the tool context."))
            return
        }

        let view = WKWebView(frame: bounds, configuration: config)
        webView = view
        view.navigationDelegate = self
        view.uiDelegate = self
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        setup = Task { [weak self, weak view, weak new] in
            do {
                let rules = try await EmbedAssets.offlineRules.value
                guard !Task.isCancelled, let view, self?.webView === view, new?.closed == false else { return }
                guard let rules else {
                    new?.fail(NativeMessage("Der Offline-Schutz konnte nicht geladen werden.", "Could not load the offline protection rules."))
                    return
                }
                controller.add(rules)
                view.load(URLRequest(url: assets.page))
            } catch {
                if !Task.isCancelled { new?.fail(NativeMessage("Der Offline-Schutz konnte nicht geladen werden.", "Could not load the offline protection rules.")) }
            }
        }
    }

    func unmount() {
        setup?.cancel()
        setup = nil
        // Stop accepting messages before dropping this context or attaching the next.
        session?.close()
        session?.host = nil
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        page = nil
        session = nil
    }

    func closePage(notifyTerminal: Bool) {
        if notifyTerminal { send("terminal.closed", [:]) }
        setup?.cancel()
        let controller = webView?.configuration.userContentController
        controller?.removeScriptMessageHandler(forName: Self.channel, contentWorld: .page)
        controller?.removeAllUserScripts()
    }

    // Await xterm's write callback before reading more from the socket. This also
    // preserves output/exit order when the WebView is slower than the guest.
    func writeOutput(_ bytes: Data) async throws {
        guard let webView, let session, webView.url == page else { throw CancellationError() }
        var message = session.contextFields
        message["type"] = "terminal.output"
        message["payload"] = ["bytes": bytes.map(Int.init)]
        _ = try await webView.callAsyncJavaScript("await window.vzctlReceive(message); return true",
                                                   arguments: ["message": message], contentWorld: .page)
    }

    func send(_ type: String, _ payload: [String: Any], completion: ((Any?) -> Void)? = nil) {
        guard let webView, let session, webView.url == page else { completion?(nil); return }
        var message = session.contextFields
        message["type"] = type
        message["payload"] = payload
        // WebKit serializes arguments separately; terminal bytes never enter executable JS.
        webView.callAsyncJavaScript("return window.vzctlReceive(message)", arguments: ["message": message],
                                    in: nil, in: .page) { [weak session] result in
            switch result {
            case .success(let value): completion?(value)
            case .failure:
                // A failed read must leave the draft available if the user cancels dismissal.
                if type != "topology.hasChanges", session?.closed == false {
                    session?.fail(NativeMessage("Das lokale Werkzeug konnte die Nachricht nicht verarbeiten.", "The local tool could not process the message."))
                }
                completion?(nil)
            }
        }
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let allowed = view === webView && session?.closed == false && action.targetFrame?.isMainFrame == true &&
            !action.shouldPerformDownload && action.request.httpMethod == "GET" && action.request.url == page
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let allowed = view === webView && session?.closed == false && response.isForMainFrame &&
            response.canShowMIMEType && response.response.url == page
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        navigationFailed(view, error: error)
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        navigationFailed(view, error: error)
    }

    private func navigationFailed(_ view: WKWebView, error: any Error) {
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled { return }
        if view === webView { session?.fail(NativeMessage("Die lokale Werkzeugseite konnte nicht geladen werden.", "Could not load the local tool page.")) }
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if view === webView { session?.fail(NativeMessage("Der Webprozess des Werkzeugs wurde beendet.", "The tool’s web process terminated.")) }
    }

    private final class Inbox: NSObject, WKScriptMessageHandler {
        weak var owner: NativeToolHost?
        init(owner: NativeToolHost) { self.owner = owner }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            owner?.receive(message)
        }
    }

    private func receive(_ message: WKScriptMessage) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard let webView, let page, message.name == Self.channel, message.webView === webView,
              frame.isMainFrame, frame.request.url == page, webView.url == page,
              origin.protocol == EmbedAssets.scheme, origin.host == EmbedAssets.host, origin.port == 0 else { return }
        session?.receive(message.body)
    }
}
