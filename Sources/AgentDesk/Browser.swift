import SwiftUI
import WebKit

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var address = ""
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var error: String?
    @Published var hasPage = false
    @Published var title = ""
    var folder: URL
    /// 마지막으로 연 주소. address는 사용자가 입력 중일 수 있다.
    private(set) var url: URL?
    /// 새 탭이 필요할 때 불린다. 만든 탭을 돌려준다.
    var onNewPage: ((WKWebViewConfiguration?) -> BrowserModel)?
    var onClose: (() -> Void)?
    private let configuration: WKWebViewConfiguration
    private var observers: [NSKeyValueObservation] = []

    init(folder: URL, configuration: WKWebViewConfiguration? = nil) {
        self.folder = folder
        self.configuration = configuration ?? WKWebViewConfiguration()
        // 사용자가 누르지 않은 팝업은 막는다.
        self.configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        hasPage = configuration != nil
    }

    var label: String { !title.isEmpty ? title : hasPage ? (url?.host() ?? url?.lastPathComponent ?? "새 탭") : "새 탭" }

    lazy var webView: WKWebView = {
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isInspectable = true
        view.allowsBackForwardNavigationGestures = true
        observers = [
            view.observe(\.url) { [weak self] view, _ in MainActor.assumeIsolated { if let url = view.url { self?.url = url; self?.address = url.absoluteString } } },
            view.observe(\.title) { [weak self] view, _ in MainActor.assumeIsolated { self?.title = view.title ?? "" } },
            view.observe(\.isLoading) { [weak self] view, _ in MainActor.assumeIsolated { self?.isLoading = view.isLoading } },
            view.observe(\.canGoBack) { [weak self] view, _ in MainActor.assumeIsolated { self?.canGoBack = view.canGoBack } },
            view.observe(\.canGoForward) { [weak self] view, _ in MainActor.assumeIsolated { self?.canGoForward = view.canGoForward } },
        ]
        return view
    }()

    func load(_ url: URL) {
        hasPage = true
        error = nil
        self.url = url
        title = ""
        address = url.absoluteString
        if url.isFileURL {
            let inside = url.path.hasPrefix(folder.path + "/")
            webView.loadFileURL(url, allowingReadAccessTo: inside ? folder : url)
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    func reload() {
        guard let url = URL(string: address) else { return }
        // 오류 화면이거나 file://이면 처음부터 다시 연다.
        if error != nil || webView.url == nil || url.isFileURL { load(url) } else { error = nil; webView.reloadFromOrigin() }
    }

    func submitAddress() {
        if let url = Self.url(from: address) { load(url) }
    }

    nonisolated static func url(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if text.contains("://") { return URL(string: text) }
        let isLocal = text.firstMatch(of: /^(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\])(:|\/|$)/) != nil
        if isLocal { return URL(string: "http://" + text) }
        if !text.contains(" "), text.contains(".") { return URL(string: "https://" + text) }
        var search = URLComponents(string: "https://www.google.com/search")!
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        return search.url
    }

    /// 닫은 탭에서 소리나 스크립트가 계속 돌지 않게 한다.
    func unload() {
        guard hasPage else { return }
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    func openExternally() { if let url = URL(string: address) { NSWorkspace.shared.open(url) } }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { error = nil }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let code = (error as NSError).code
        if code == NSURLErrorCancelled || code == 102 { return }
        self.error = error.localizedDescription
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, action.modifierFlags.contains(.command), let url = action.request.url, let page = onNewPage?(nil) {
            decisionHandler(.cancel)
            page.load(url)
        } else { decisionHandler(.allow) }
    }
    func webViewDidClose(_ webView: WKWebView) { onClose?() }
    // 새 창 링크는 새 탭으로 연다. 로그인 팝업이 원래 페이지와 통신할 수 있게 같은 설정을 이어받는다.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        onNewPage?(configuration).webView
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        _ = dialog(message, frame, buttons: ["확인"])
        completionHandler()
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        completionHandler(dialog(message, frame, buttons: ["확인", "취소"]) == .alertFirstButtonReturn)
    }
    private func dialog(_ message: String, _ frame: WKFrameInfo, buttons: [String]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = "\(frame.securityOrigin.host.isEmpty ? "로컬 파일" : frame.securityOrigin.host)의 메시지"
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert.runModal()
    }
}

struct WebViewHost: NSViewRepresentable {
    let model: BrowserModel
    func makeNSView(context: Context) -> WKWebView { model.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

private struct PageTab: View {
    @ObservedObject var page: BrowserModel
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
    var body: some View {
        HStack(spacing: 5) {
            Button(action: select) { Text(page.label).lineLimit(1).frame(minWidth: 50, maxWidth: 150, alignment: .leading).contentShape(Rectangle()) }.buttonStyle(.plain)
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("탭 닫기 (⌘W)").accessibilityLabel("탭 닫기")
        }
        .font(.system(size: 11.5)).foregroundStyle(selected ? .primary : .secondary)
        .padding(.leading, 9).padding(.trailing, 5).padding(.vertical, 4)
        .background(Color.primary.opacity(selected ? 0.12 : 0.04), in: RoundedRectangle(cornerRadius: 6))
        .help(page.url?.absoluteString ?? "").accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct BrowserPane: View {
    @ObservedObject var session: Session
    @ObservedObject var model: BrowserModel

    var body: some View {
        VStack(spacing: 0) {
            if session.pages.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(session.pages, id: \.self) { page in PageTab(page: page, selected: page === model) { session.browser = page } close: { session.closePage(page) } }
                    }.padding(.horizontal, 8).padding(.top, 6)
                }
            }
            HStack(spacing: 4) {
                IconButton("chevron.left", "뒤로") { model.webView.goBack() }.disabled(!model.canGoBack)
                IconButton("chevron.right", "앞으로") { model.webView.goForward() }.disabled(!model.canGoForward)
                IconButton(model.isLoading ? "xmark" : "arrow.clockwise", model.isLoading ? "중지" : "새로고침") {
                    model.isLoading ? model.webView.stopLoading() : model.reload()
                }.disabled(!model.hasPage)
                TextField("주소 입력 (예: localhost:3000)", text: $model.address)
                    .textFieldStyle(.plain).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .onSubmit { model.submitAddress() }
                Menu {
                    let links = session.chatLinks
                    if links.isEmpty { Text("대화에 나온 링크가 없습니다") }
                    ForEach(links, id: \.self) { url in Button(url.absoluteString) { model.load(url) } }
                } label: { Image(systemName: "link") }
                    .menuStyle(.borderlessButton).fixedSize().help("대화에 나온 링크")
                IconButton("safari", "기본 브라우저로 열기") { model.openExternally() }.disabled(!model.hasPage)
                IconButton("plus", "새 탭 (⌘T)") { session.newPage() }
            }.padding(8)
            Divider()
            if let error = model.error {
                EmptyState(icon: "wifi.exclamationmark", title: "페이지를 열 수 없습니다", message: error) {
                    Button("다시 시도") { model.reload() }
                }
            } else if model.hasPage {
                WebViewHost(model: model).id(ObjectIdentifier(model))
            } else {
                EmptyState(icon: "globe", title: "열린 페이지가 없습니다", message: "대화의 링크를 누르거나 위에 주소를 입력하세요.") {}
            }
        }
    }
}

/// CodeHTML 결과를 보여 준다. 같은 key로 내용만 바뀌면 스크롤 위치를 유지한다.
struct CodeWebView: NSViewRepresentable {
    let key: String
    let html: String
    var line: Int?
    var onLink: ((URL) -> Void)?

    final class Coordinator: NSObject, WKNavigationDelegate {
        var key = "", html = "", line: Int?
        var afterLoad = ""
        var onLink: ((URL) -> Void)?
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard action.navigationType == .linkActivated else { decisionHandler(.allow); return }
            decisionHandler(.cancel)
            if let url = action.request.url { onLink?(url) }
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            if !afterLoad.isEmpty { view.evaluateJavaScript(afterLoad) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.underPageBackgroundColor = .textBackgroundColor
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        let c = context.coordinator
        c.onLink = onLink
        guard c.key != key || c.html != html || c.line != line else { return }
        let sameDocument = c.key == key && c.line == line
        (c.key, c.html, c.line) = (key, html, line)
        let focus = line.map { "var r=document.getElementById('L\($0)');if(r){r.classList.add('focus');r.scrollIntoView({block:'center'})}" } ?? ""
        guard sameDocument else {
            c.afterLoad = focus
            view.loadHTMLString(html, baseURL: nil)
            return
        }
        let html = html
        view.evaluateJavaScript("[scrollX,scrollY]") { value, _ in
            let position = value as? [Double] ?? [0, 0]
            c.afterLoad = "scrollTo(\(position[0]),\(position[1]))"
            view.loadHTMLString(html, baseURL: nil)
        }
    }
}
