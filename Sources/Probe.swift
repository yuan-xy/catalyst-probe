import Foundation
import Metal
import UIKit
import WebKit

// MARK: - 落盘通道

/// 每项检查写一个独立 JSON 文件，workflow 用 `jq -s add` 合并。
/// 这样既不依赖测试执行顺序，也不依赖 xcodebuild 是否把测试 stdout 带出来。
enum ProbeStore {
    static var directory: URL {
        let env = ProcessInfo.processInfo.environment
        // TEST_RUNNER_ 前缀是 xcodebuild 官方的传参方式：前缀会被剥掉再交给 test runner。
        for key in ["PROBE_REPORT_DIR", "TEST_RUNNER_PROBE_REPORT_DIR"] {
            if let raw = env[key], !raw.isEmpty {
                return URL(fileURLWithPath: raw, isDirectory: true)
            }
        }
        let fallback = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("probe-report", isDirectory: true)
        print("PROBE_REPORT_DIR 未设置，回退到 \(fallback.path)")
        return fallback
    }

    static func record(_ check: String, _ fields: [String: Any]) {
        let dir = directory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var body = fields
            body["check"] = check
            body["recorded_at"] = ISO8601DateFormatter().string(from: Date())
            let data = try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: dir.appendingPathComponent("\(check).json"), options: .atomic)
        } catch {
            // 不吞异常：写不进去必须在 CI 日志里看得见。
            print("PROBE_RECORD_ERROR check=\(check) error=\(error)")
        }
    }
}

// MARK: - 环境事实

@MainActor
enum EnvironmentFacts {
    static func snapshot() -> [String: Any] {
        let process = ProcessInfo.processInfo
        var facts: [String: Any] = [:]

        #if targetEnvironment(macCatalyst)
        facts["build_target"] = "macCatalyst"
        #else
        facts["build_target"] = "not_macCatalyst"
        #endif

        facts["is_mac_catalyst_app"] = process.isMacCatalystApp
        facts["is_ios_app_on_mac"] = process.isiOSAppOnMac
        facts["os_version"] = process.operatingSystemVersionString
        facts["processor_count"] = process.processorCount
        facts["active_processor_count"] = process.activeProcessorCount
        facts["physical_memory_mb"] = Int(process.physicalMemory / 1_048_576)
        facts["host_name"] = process.hostName
        facts["home_dir"] = NSHomeDirectory()
        facts["bundle_id"] = Bundle.main.bundleIdentifier ?? "nil"

        facts["idiom"] = idiomName(UIDevice.current.userInterfaceIdiom)
        facts["app_state"] = applicationStateName(UIApplication.shared.applicationState)
        facts["screen_bounds"] = rectString(UIScreen.main.bounds)
        // CGFloat 直接塞进 JSONSerialization 不稳，统一转 Double。
        facts["screen_scale"] = Double(UIScreen.main.scale)
        facts["screen_native_scale"] = Double(UIScreen.main.nativeScale)
        facts["screen_native_bounds"] = rectString(UIScreen.main.nativeBounds)
        return facts
    }

    static func idiomName(_ idiom: UIUserInterfaceIdiom) -> String {
        switch idiom {
        case .phone: return "phone"
        case .pad: return "pad"
        case .mac: return "mac"
        case .tv: return "tv"
        case .carPlay: return "carPlay"
        case .vision: return "vision"
        case .unspecified: return "unspecified"
        @unknown default: return "unknown(\(idiom.rawValue))"
        }
    }
}

func applicationStateName(_ state: UIApplication.State) -> String {
    switch state {
    case .active: return "active"
    case .inactive: return "inactive"
    case .background: return "background"
    @unknown default: return "unknown(\(state.rawValue))"
    }
}

/// NSStringFromCGRect 在 macCatalyst 上不可用（被 NSCoder.string(for:) 取代），这里手拼 "x,y,w,h"。
func rectString(_ rect: CGRect) -> String {
    "\(rect.origin.x),\(rect.origin.y),\(rect.size.width),\(rect.size.height)"
}

// MARK: - Metal

@MainActor
enum MetalFacts {
    static func snapshot() -> [String: Any] {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return ["metal_available": false]
        }
        return [
            "metal_available": true,
            "metal_device": device.name,
            "metal_has_unified_memory": device.hasUnifiedMemory,
            "metal_is_headless": device.isHeadless,
            "metal_is_low_power": device.isLowPower,
            "metal_max_threads_per_group": device.maxThreadsPerThreadgroup.width,
        ]
    }
}

// MARK: - WKWebView / WebGL 探针

@MainActor
enum WebProbe {
    /// 保活：WebProbeRunner 被释放掉，窗口和 WKWebView 就一起没了，回调永远不来。
    private static var retained: WebProbeRunner?

    static func run(completion: @escaping ([String: Any]) -> Void) {
        let runner = WebProbeRunner { report in
            completion(report)
            // 不能在 finish() 栈里释放 runner（那是 self 自己的方法），推到下一个 runloop。
            Task { @MainActor in retained = nil }
        }
        retained = runner
        runner.start()
    }

    static func runAsync() async -> [String: Any] {
        await withCheckedContinuation { continuation in
            run { report in
                continuation.resume(returning: report)
            }
        }
    }
}

final class WebProbeRunner: NSObject, WKNavigationDelegate {
    private let window: UIWindow
    private let webView: WKWebView
    private let completion: ([String: Any]) -> Void
    private var finished = false
    private var startedAt = Date()

    init(completion: @escaping ([String: Any]) -> Void) {
        let bounds = UIScreen.main.bounds
        self.window = UIWindow(frame: bounds)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        self.webView = WKWebView(frame: bounds, configuration: configuration)
        self.completion = completion
        super.init()

        let root = UIViewController()
        root.view.backgroundColor = .white
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.view.addSubview(webView)
        window.rootViewController = root
        webView.navigationDelegate = self
    }

    func start() {
        startedAt = Date()
        window.makeKeyAndVisible()
        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1"></head>
        <body style="margin:0;background:#fff">
        <canvas id="gl" width="128" height="128"></canvas>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    private static let script = """
    const result = {};
    result.ua = navigator.userAgent;
    result.visibility = document.visibilityState;
    result.dpr = window.devicePixelRatio;
    result.innerWidth = window.innerWidth;
    result.innerHeight = window.innerHeight;
    result.hardwareConcurrency = navigator.hardwareConcurrency;
    result.hasWebGL = false;
    result.webglLevel = 0;
    try {
      const canvas = document.getElementById('gl');
      const gl2 = canvas.getContext('webgl2');
      const gl = gl2 || canvas.getContext('webgl') || canvas.getContext('experimental-webgl');
      result.webglLevel = gl2 ? 2 : (gl ? 1 : 0);
      if (gl) {
        result.hasWebGL = true;
        result.webglVersion = gl.getParameter(gl.VERSION);
        result.webglVendor = gl.getParameter(gl.VENDOR);
        result.webglRenderer = gl.getParameter(gl.RENDERER);
        result.webglMaxTexture = gl.getParameter(gl.MAX_TEXTURE_SIZE);
        const debug = gl.getExtension('WEBGL_debug_renderer_info');
        if (debug) {
          result.webglUnmaskedRenderer = gl.getParameter(debug.UNMASKED_RENDERER_WEBGL);
        }
        gl.clearColor(0.2, 0.4, 0.6, 1.0);
        gl.clear(gl.COLOR_BUFFER_BIT);
      }
    } catch (error) {
      result.webglError = String(error);
    }

    // 有没有真实的显示刷新驱动：rAF 不 tick 会由 setTimeout 兜底并标记 timedOut。
    result.raf = await new Promise((resolve) => {
      let frames = 0;
      let settled = false;
      const start = performance.now();
      const deadline = start + 700;
      const finish = (extra) => {
        if (settled) { return; }
        settled = true;
        resolve(Object.assign({ frames: frames, elapsedMs: performance.now() - start }, extra || {}));
      };
      const tick = () => {
        if (settled) { return; }
        frames += 1;
        if (performance.now() >= deadline) { finish({}); return; }
        requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
      setTimeout(() => finish({ timedOut: true }), 2500);
    });

    result.bodyBackground = getComputedStyle(document.body).backgroundColor;
    return JSON.stringify(result);
    """

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let windowInfo: [String: Any] = [
            "window_is_key": window.isKeyWindow,
            "window_screen_present": window.screen != nil,
            "webview_in_hierarchy": webView.superview != nil,
        ]
        webView.callAsyncJavaScript(
            Self.script,
            arguments: [:],
            in: nil,
            in: .page,
            completionHandler: { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .failure(let error):
                    self.finish(windowInfo.merging(["js_error": error.localizedDescription]) { _, new in new })
                case .success(let value):
                    guard
                        let text = value as? String,
                        let data = text.data(using: .utf8),
                        let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else {
                        self.finish(windowInfo.merging(["js_raw": String(describing: value)]) { _, new in new })
                        return
                    }
                    self.finish(windowInfo.merging(parsed) { _, new in new })
                }
            }
        )
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(["navigation_error": error.localizedDescription])
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        finish(["provisional_error": error.localizedDescription])
    }

    private func finish(_ report: [String: Any]) {
        guard !finished else { return }
        finished = true
        var payload = report
        payload["load_seconds"] = Date().timeIntervalSince(startedAt)
        completion(payload)
    }
}

// MARK: - 汇总

@MainActor
enum ProbeReport {
    static func collect() async -> [String: Any] {
        var report = EnvironmentFacts.snapshot()
        report.merge(MetalFacts.snapshot()) { _, new in new }
        let web = await WebProbe.runAsync()
        report.merge(web) { _, new in new }
        return report
    }

    static func display(_ value: Any?) -> String {
        guard let value = value else { return "nil" }
        if let bool = value as? Bool { return bool ? "true" : "false" }
        if let number = value as? NSNumber { return number.stringValue }
        if let text = value as? String { return text }
        return String(describing: value)
    }
}
