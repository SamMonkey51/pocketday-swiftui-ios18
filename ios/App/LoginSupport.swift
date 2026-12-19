import CoreImage.CIFilterBuiltins
import SwiftUI
import WebKit

struct CaptchaTicket: Sendable {
    let ticket: String
    let randstr: String
}

struct CaptchaChallenge: Identifiable {
    let id = UUID()
    let appID: String
    let finish: @MainActor (CaptchaTicket?) -> Void
}

struct QRCodeView: View {
    let content: String

    private static let context = CIContext()

    private var qrImage: UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = Self.context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    var body: some View {
        if let image = qrImage {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
        }
    }
}

struct TencentCaptchaSheet: View {
    let challenge: CaptchaChallenge
    @State private var settled = false

    var body: some View {
        NavigationStack {
            TencentCaptchaWebView(appID: challenge.appID) { result in
                guard !settled else { return }
                settled = true
                challenge.finish(result)
            }
            .background(VDTheme.bg.ignoresSafeArea())
            .navigationTitle("安全验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        guard !settled else { return }
                        settled = true
                        challenge.finish(nil)
                    }
                }
            }
        }
        .onDisappear {
            if !settled {
                settled = true
                challenge.finish(nil)
            }
        }
    }
}

private struct TencentCaptchaWebView: UIViewRepresentable {
    let appID: String
    let onFinish: @MainActor (CaptchaTicket?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: "captchaResult")
        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.websiteDataStore = .nonPersistent()

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(VDTheme.bg)
        webView.scrollView.backgroundColor = UIColor(VDTheme.bg)

        let safeAppID = appID.filter(\.isNumber)
        let effectiveID = safeAppID.isEmpty ? "2061805035" : safeAppID
        let html = """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style>
        body{background:#0f141b;color:#f1f5f9;font-family:-apple-system,BlinkMacSystemFont,sans-serif;display:flex;align-items:center;justify-content:center;min-height:88vh;margin:0;padding:20px;box-sizing:border-box}
        .card{background:#19222e;border:1px solid rgba(255,255,255,.08);border-radius:16px;padding:24px;max-width:340px;width:100%;text-align:center}
        h3{margin:0 0 8px;font-size:17px}
        p{margin:0 0 18px;color:#94a3b8;font-size:13px;line-height:1.5}
        button{background:#34d399;color:#000;border:0;border-radius:10px;padding:10px 18px;font-size:14px;font-weight:600;margin:4px}
        button.sec{background:rgba(255,255,255,.1);color:#f1f5f9}
        </style>
        <script src="https://turing.captcha.qcloud.com/TCaptcha.js"></script>
        </head>
        <body>
        <div class="card">
          <h3>小黑盒登录安全验证</h3>
          <p id="msg">正在加载腾讯安全验证，请按提示完成验证…</p>
          <div>
            <button id="retry" type="button" style="display:none">重新打开验证</button>
            <button id="cancel" type="button" class="sec" style="display:none">取消</button>
          </div>
        </div>
        <script>
        const APPID = "\(effectiveID)";
        const msg = document.getElementById('msg');
        const retry = document.getElementById('retry');
        const cancelBtn = document.getElementById('cancel');
        function post(obj) {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.captchaResult) {
            window.webkit.messageHandlers.captchaResult.postMessage(obj);
          }
        }
        function start() {
          retry.style.display = 'none';
          cancelBtn.style.display = 'none';
          if (typeof window.TencentCaptcha !== 'function') {
            msg.textContent = '无法加载腾讯安全验证组件，请检查网络后重试。';
            retry.style.display = 'inline-block';
            cancelBtn.style.display = 'inline-block';
            return;
          }
          const captcha = new window.TencentCaptcha(APPID, function(res) {
            if (res && res.ret === 0 && res.ticket && res.randstr) {
              msg.textContent = '验证通过，正在返回…';
              post({ ret: 0, ticket: String(res.ticket), randstr: String(res.randstr) });
            } else {
              msg.textContent = '验证未完成，可点击重试或取消。';
              retry.style.display = 'inline-block';
              cancelBtn.style.display = 'inline-block';
            }
          });
          captcha.show();
        }
        retry.addEventListener('click', start);
        cancelBtn.addEventListener('click', function() { post({ ret: 2, ticket: '', randstr: '' }); });
        window.addEventListener('load', start);
        </script>
        </body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "https://chat.xiaoheihe.cn/"))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "captchaResult")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let onFinish: @MainActor (CaptchaTicket?) -> Void

        init(onFinish: @escaping @MainActor (CaptchaTicket?) -> Void) {
            self.onFinish = onFinish
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let ret = (body["ret"] as? NSNumber)?.intValue ?? -1
            let ticket = (body["ticket"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let randstr = (body["randstr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let finish = onFinish
            Task { @MainActor in
                if ret == 0 && !ticket.isEmpty && !randstr.isEmpty {
                    finish(CaptchaTicket(ticket: ticket, randstr: randstr))
                } else {
                    finish(nil)
                }
            }
        }
    }
}
