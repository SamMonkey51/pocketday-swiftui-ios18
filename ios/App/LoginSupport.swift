import CoreImage.CIFilterBuiltins
import SwiftUI
import WebKit

enum CaptchaChallengeMode: String, Sendable {
    case captcha
    case device
}

enum CaptchaChallengeProvider: String, Sendable {
    case heybox
    case oopz
}

struct CaptchaTicket: Sendable {
    let ticket: String
    let randstr: String
    let smDeviceID: String

    init(ticket: String, randstr: String, smDeviceID: String = "") {
        self.ticket = ticket
        self.randstr = randstr
        self.smDeviceID = smDeviceID
    }
}

struct CaptchaChallenge: Identifiable {
    let id = UUID()
    let appID: String
    let mode: CaptchaChallengeMode
    let provider: CaptchaChallengeProvider
    let finish: @MainActor (CaptchaTicket?) -> Void

    init(appID: String,
         mode: CaptchaChallengeMode = .captcha,
         provider: CaptchaChallengeProvider = .heybox,
         finish: @escaping @MainActor (CaptchaTicket?) -> Void) {
        self.appID = appID
        self.mode = mode
        self.provider = provider
        self.finish = finish
    }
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
            TencentCaptchaWebView(
                appID: challenge.appID,
                mode: challenge.mode,
                provider: challenge.provider
            ) { result in
                guard !settled else { return }
                settled = true
                challenge.finish(result)
            }
            .background(ThemeBackdrop())
            .navigationTitle(challenge.mode == .device ? "安全环境初始化" : "安全验证")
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
    let mode: CaptchaChallengeMode
    let provider: CaptchaChallengeProvider
    let onFinish: @MainActor (CaptchaTicket?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(mode: mode, onFinish: onFinish)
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
        let isOopz = (provider == .oopz)
        let deviceMode = (!isOopz && mode == .device)

        let smBootScript: String = isOopz ? "" : """
        <script>
        window._smConf = {
          organization: '0yD85BjYvGFAvHaSQ1mc',
          appId: 'heybox_website',
          publicKey: 'MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCXj9exmI4nQjmT52iwr+yf7hAQ06bfSZHTAHUfRBYiagCf/whhd8es0R79wBigpiHLd28TKA8b8mGR8OiiI1hV+qfynCWihvp3mdj8MiiH6SU3lhro2hkfYzImZB0RmWr2zE4Xt1+A6Oyp6bf+W7JSxYUXHw3nNv7Td4jw4jEFKQIDAQAB',
          staticHost: 'static.portal101.cn',
          apiHost: 'fp-it-acc.portal101.cn',
          protocol: 'https'
        };
        window._smReadyFuncs = [];
        window.SMSdk = {};
        window._vdSmId = '';
        window._vdSmReadyFired = false;
        window._smReadyFuncs.push(function() {
          window._vdSmReadyFired = true;
          try {
            if (window.SMSdk && typeof window.SMSdk.getDeviceId === 'function') {
              window._vdSmId = String(window.SMSdk.getDeviceId() || '');
            }
          } catch (_) {}
          if (typeof window._vdOnSmReady === 'function') {
            window._vdOnSmReady(window._vdSmId);
          }
        });
        </script>
        """
        let captchaScript = deviceMode ? "" : "<script src=\"https://turing.captcha.qcloud.com/TCaptcha.js\"></script>"
        let smLoaderScript = isOopz ? "" : "<script async src=\"https://static.portal101.cn/dist/web/v3.0.0/fp.min.js\"></script>"
        let heading = isOopz ? "Oopz 登录安全验证" : (deviceMode ? "小黑盒安全环境初始化" : "小黑盒登录安全验证")
        let initialMsg = deviceMode ? "正在通过官方安全组件初始化设备标识…" : "正在加载腾讯安全验证，请按提示完成验证…"
        let retryLabel = deviceMode ? "重新初始化" : "重新打开验证"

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
        \(smBootScript)
        \(captchaScript)
        \(smLoaderScript)
        </head>
        <body>
        <div class="card">
          <h3>\(heading)</h3>
          <p id="msg">\(initialMsg)</p>
          <div>
            <button id="retry" type="button" style="display:none">\(retryLabel)</button>
            <button id="cancel" type="button" class="sec" style="display:none">取消</button>
          </div>
        </div>
        <script>
        const APPID = "\(effectiveID)";
        const DEVICE_MODE = \(deviceMode ? "true" : "false");
        const COLLECT_SM = \(isOopz ? "false" : "true");
        const msg = document.getElementById('msg');
        const retry = document.getElementById('retry');
        const cancelBtn = document.getElementById('cancel');
        let finished = false;
        let pollTimer = null;
        let fallbackTimer = null;
        let timeoutTimer = null;

        function clearDeviceTimers() {
          if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
          if (fallbackTimer) { clearTimeout(fallbackTimer); fallbackTimer = null; }
          if (timeoutTimer) { clearTimeout(timeoutTimer); timeoutTimer = null; }
        }

        function post(obj) {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.captchaResult) {
            window.webkit.messageHandlers.captchaResult.postMessage(obj);
          }
        }

        function readSmId() {
          if (!COLLECT_SM) return '';
          try {
            if (window.SMSdk && typeof window.SMSdk.getDeviceId === 'function') {
              const v = String(window.SMSdk.getDeviceId() || '');
              if (v) return v;
            }
          } catch (_) {}
          return String(window._vdSmId || '');
        }

        function submitDeviceId(rawId) {
          if (!COLLECT_SM || !DEVICE_MODE || finished) return;
          const id = rawId || readSmId();
          if (!id) return;
          finished = true;
          clearDeviceTimers();
          msg.textContent = '安全标识已生成，正在返回…';
          retry.style.display = 'none';
          cancelBtn.style.display = 'none';
          post({ ret: 0, ticket: '', randstr: '', sm_device_id: id });
        }

        function startDeviceMode(isRetry) {
          if (finished) return;
          clearDeviceTimers();
          retry.style.display = 'none';
          cancelBtn.style.display = 'none';
          const existing = readSmId();
          if (existing && (existing.charAt(0) === 'B' || window._vdSmReadyFired)) {
            submitDeviceId(existing);
            return;
          }
          msg.textContent = '正在通过官方安全组件初始化设备标识…';
          if (isRetry) {
            window._vdSmReadyFired = false;
            let triggered = false;
            try {
              if (window.SMSdk && typeof window.SMSdk.createDeviceId === 'function') {
                window.SMSdk.createDeviceId();
                triggered = true;
              }
            } catch (_) {}
            if (!triggered) {
              const s = document.createElement('script');
              s.async = true;
              s.src = 'https://static.portal101.cn/dist/web/v3.0.0/fp.min.js?t=' + Date.now();
              document.head.appendChild(s);
            }
          }
          pollTimer = setInterval(function() {
            const id = readSmId();
            if (id && (id.charAt(0) === 'B' || window._vdSmReadyFired)) {
              submitDeviceId(id);
            }
          }, 250);
          fallbackTimer = setTimeout(function() {
            if (finished) return;
            const id = readSmId();
            if (id) submitDeviceId(id);
          }, 6000);
          timeoutTimer = setTimeout(function() {
            if (finished) return;
            const id = readSmId();
            if (id) {
              submitDeviceId(id);
              return;
            }
            clearDeviceTimers();
            msg.textContent = '初始化超时，请检查网络后点击“重新初始化”重试。';
            retry.style.display = 'inline-block';
            cancelBtn.style.display = 'inline-block';
          }, 15000);
        }

        function startCaptcha() {
          if (finished) return;
          retry.style.display = 'none';
          cancelBtn.style.display = 'none';
          if (typeof window.TencentCaptcha !== 'function') {
            msg.textContent = '无法加载腾讯安全验证组件，请检查网络后重试。';
            retry.style.display = 'inline-block';
            cancelBtn.style.display = 'inline-block';
            return;
          }
          msg.textContent = '请按提示完成安全验证…';
          const captcha = new window.TencentCaptcha(APPID, function(res) {
            if (res && res.ret === 0 && res.ticket && res.randstr) {
              finished = true;
              msg.textContent = '验证通过，正在返回…';
              const payload = { ret: 0, ticket: String(res.ticket), randstr: String(res.randstr) };
              if (COLLECT_SM) {
                payload.sm_device_id = readSmId();
              }
              post(payload);
            } else {
              msg.textContent = '验证未完成，可点击重试或取消。';
              retry.style.display = 'inline-block';
              cancelBtn.style.display = 'inline-block';
            }
          });
          captcha.show();
        }

        if (COLLECT_SM) {
          window._vdOnSmReady = function(id) {
            if (DEVICE_MODE && id) submitDeviceId(id);
          };
        }

        retry.addEventListener('click', function() {
          if (DEVICE_MODE) {
            startDeviceMode(true);
          } else {
            startCaptcha();
          }
        });
        cancelBtn.addEventListener('click', function() {
          finished = true;
          clearDeviceTimers();
          post({ ret: 2, ticket: '', randstr: '', sm_device_id: '' });
        });

        if (DEVICE_MODE) {
          startDeviceMode(false);
        } else {
          window.addEventListener('load', function() { setTimeout(startCaptcha, 150); });
        }
        </script>
        </body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "https://chat.xiaoheihe.cn/"))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "captchaResult")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let mode: CaptchaChallengeMode
        let onFinish: @MainActor (CaptchaTicket?) -> Void

        init(mode: CaptchaChallengeMode, onFinish: @escaping @MainActor (CaptchaTicket?) -> Void) {
            self.mode = mode
            self.onFinish = onFinish
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let ret = (body["ret"] as? NSNumber)?.intValue ?? -1
            let ticket = (body["ticket"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let randstr = (body["randstr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let smDeviceID = (body["sm_device_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mode = self.mode
            let finish = onFinish
            Task { @MainActor in
                if mode == .device {
                    if ret == 0 && !smDeviceID.isEmpty {
                        finish(CaptchaTicket(ticket: "", randstr: "", smDeviceID: smDeviceID))
                    } else {
                        finish(nil)
                    }
                    return
                }
                if ret == 0 && !ticket.isEmpty && !randstr.isEmpty {
                    finish(CaptchaTicket(ticket: ticket, randstr: randstr, smDeviceID: smDeviceID))
                } else {
                    finish(nil)
                }
            }
        }
    }
}
