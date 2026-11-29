import SwiftUI
import WebKit

/// Document navigation is deliberately narrower than the resources a policy
/// page loads. A provider's site navigation must not become an in-app browser.
enum PrivacyPolicyNavigation {
    static func allowsDocument(_ url: URL?) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              parts.query == nil || parts.query == "" else { return false }
        let path = parts.percentEncodedPath.hasSuffix("/")
            ? String(parts.percentEncodedPath.dropLast()) : parts.percentEncodedPath
        let documents: [String: Set<String>] = [
            "jerenrich.github.io": ["/WonderLines/privacy.html"],
            "www.cloudflare.com": ["/privacypolicy"],
            "openai.com": ["/policies/privacy-policy", "/en-US/policies/privacy-policy", "/en-GB/policies/privacy-policy"],
            "fal.ai": ["/privacy", "/legal/privacy-policy"],
            "docs.typesafe.ai": ["/legal"],
            "typesafe.ai": ["/legal/privacy-policy"],
            "www.apple.com": ["/legal/privacy", "/legal/privacy/en-ww", "/uk/legal/privacy"]
        ]
        return documents[host]?.contains(path) == true
    }
}

/// Present from the invoking screen so closing the policy preserves its state.
struct PrivacyPolicyLink: View {
    var title = "Privacy policy"
    @State private var isPresented = false

    var body: some View {
        Button(title) { isPresented = true }
            .accessibilityIdentifier("privacyPolicy")
            .sheet(isPresented: $isPresented) { PrivacyPolicyView() }
    }
}

private struct PrivacyPolicyView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = PrivacyPolicyBrowser()

    var body: some View {
        NavigationStack {
            ZStack {
                PrivacyWebView(browser: browser)
                    .opacity(browser.failed ? 0 : 1)
                    .accessibilityHidden(browser.failed)
                if browser.failed {
                    ContentUnavailableView {
                        Label("Unable to load page", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("Check your connection and try again.")
                    } actions: {
                        Button("Retry") { browser.loadPolicy() }
                            .accessibilityIdentifier("retryPrivacyPolicy")
                    }
                } else if browser.isLoading {
                    ProgressView("Loading privacy policy…")
                        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("privacyPolicyLoading")
                }
            }
            .navigationTitle("Privacy policy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { browser.webView.goBack() } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .disabled(!browser.canGoBack)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("closePrivacyPolicy")
                }
            }
            .alert("Link unavailable here", isPresented: $browser.showsUnsupportedLink) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("This viewer opens only the privacy policies for Wonder Lines and its service providers. Other pages and downloads are unavailable here. To email us, use Email support in Settings.")
            }
        }
    }
}

@MainActor
private final class PrivacyPolicyBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var isLoading = true
    @Published var failed = false
    @Published var canGoBack = false
    @Published var showsUnsupportedLink = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        // Link previews offer system actions that can leave the app.
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = true
        webView.accessibilityIdentifier = "privacyPolicyWebView"
        webView.load(URLRequest(url: PrivacyConsent.policyURL, timeoutInterval: 30))
    }

    func loadPolicy() {
        failed = false
        isLoading = true
        webView.load(URLRequest(url: PrivacyConsent.policyURL, timeoutInterval: 30))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard PrivacyPolicyNavigation.allowsDocument(navigationAction.request.url),
              !navigationAction.shouldPerformDownload else {
            decisionHandler(.cancel)
            if navigationAction.targetFrame?.isMainFrame != false || navigationAction.navigationType == .linkActivated {
                showsUnsupportedLink = true
            }
            return
        }
        // Approved policy links with target="_blank" stay in this viewer.
        // Script-created pop-ups are not another way to browse.
        if navigationAction.targetFrame == nil {
            decisionHandler(.cancel)
            if navigationAction.navigationType == .linkActivated {
                webView.load(navigationAction.request)
            } else {
                showsUnsupportedLink = true
            }
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // Check the final response too, so a server redirect cannot escape the
        // document list. The same restriction applies to subframe documents.
        guard PrivacyPolicyNavigation.allowsDocument(navigationResponse.response.url) else {
            decisionHandler(.cancel)
            if navigationResponse.isForMainFrame {
                showsUnsupportedLink = true
                finishLoading(failed: true)
            }
            return
        }
        let response = navigationResponse.response
        let mimeType = response.mimeType?.lowercased()
        let attachment = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") == true
        if !navigationResponse.canShowMIMEType || !["text/html", "application/xhtml+xml"].contains(mimeType ?? "") || attachment ||
            (response as? HTTPURLResponse).map({ $0.statusCode >= 400 }) == true {
            decisionHandler(.cancel)
            if navigationResponse.isForMainFrame { finishLoading(failed: true) }
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        failed = false
        isLoading = true
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(failed: false)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handle(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handle(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(failed: true)
    }

    private func handle(_ error: Error) {
        let error = error as NSError
        guard error.domain != NSURLErrorDomain || error.code != NSURLErrorCancelled else { return }
        finishLoading(failed: true)
    }

    private func finishLoading(failed: Bool) {
        self.failed = failed
        isLoading = false
        canGoBack = webView.canGoBack
    }
}

private struct PrivacyWebView: UIViewRepresentable {
    let browser: PrivacyPolicyBrowser

    func makeUIView(context: Context) -> WKWebView {
        browser.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: ()) {
        uiView.stopLoading()
        uiView.navigationDelegate = nil
    }
}
