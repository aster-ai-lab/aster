import AppKit
import WebKit

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let frame = NSRect(x: -1198, y: 0, width: 1200, height: 780)
let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
window.ignoresMouseEvents = true
window.alphaValue = 0.02
let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()
let view = WKWebView(frame: frame, configuration: config)
window.contentView = view
window.orderFrontRegardless()
let script = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)
final class Delegate: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.callAsyncJavaScript(script, arguments: ["kind": CommandLine.arguments[3]], in: nil, in: .page) { result in
            switch result {
            case .success(let value): print(value); exit(0)
            case .failure(let error): print(error); exit(1)
            }
        }
    }
}
let delegate = Delegate()
view.navigationDelegate = delegate
view.load(URLRequest(url: URL(string: CommandLine.arguments[1])!))
DispatchQueue.main.asyncAfter(deadline: .now() + 30) { print("WebKit timeout"); exit(1) }
app.run()
