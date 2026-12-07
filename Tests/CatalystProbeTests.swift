import XCTest
import UIKit

@testable import CatalystProbe

/// Xcode 16 起 XCTest 默认在后台线程跑用例，而 UIKit / WKWebView 必须在主线程碰。
/// 这里整类标 @MainActor，否则 Main Thread Checker 会直接 abort 进程。
@MainActor
final class CatalystTargetTests: XCTestCase {

    /// 门禁：测试进程本身确实是 macCatalyst 目标。
    /// 这一条红，说明 -destination 的 variant=Mac Catalyst 没生效，后面的数据都没意义。
    func test01BuildTargetIsMacCatalyst() {
        #if targetEnvironment(macCatalyst)
        XCTAssertTrue(
            ProcessInfo.processInfo.isMacCatalystApp,
            "isMacCatalystApp 应为 true"
        )
        ProbeStore.record("gate_target", [
            "verdict": "pass",
            "build_target": "macCatalyst",
            "swift_condition": "targetEnvironment(macCatalyst)",
        ])
        #else
        ProbeStore.record("gate_target", [
            "verdict": "fail",
            "build_target": "not_macCatalyst",
        ])
        XCTFail("测试进程不是 macCatalyst 目标：-destination 的 variant=Mac Catalyst 没生效")
        #endif
    }

    /// 数据点：环境事实（OS 版本、内存、idiom、屏幕尺寸与缩放、沙箱路径）。
    func test02EnvironmentFacts() {
        ProbeStore.record("environment", EnvironmentFacts.snapshot())
    }

    /// 数据点：runner 有没有 Metal 设备。
    /// 没有的话，GPU / WebGL 性能这类问题在 CI 上根本验不了，只能真机。
    func test03MetalDevice() {
        ProbeStore.record("metal", MetalFacts.snapshot())
    }

    /// 数据点：有没有前台 UI 会话（窗口能不能成为 key window）。
    func test04WindowSession() {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()

        ProbeStore.record("window_session", [
            "application_state": applicationStateName(UIApplication.shared.applicationState),
            "window_is_key": window.isKeyWindow,
            "window_screen_present": window.screen != nil,
            "screen_bounds": rectString(UIScreen.main.bounds),
            "screen_scale": Double(UIScreen.main.scale),
            "screen_native_scale": Double(UIScreen.main.nativeScale),
        ])
    }

    /// 门禁：WKWebView 能不能起来并执行 JS；顺带把 WebGL / rAF 的数据带出来。
    func test05WKWebViewRunsJSAndWebGL() {
        let done = expectation(description: "WKWebView 探针")
        var recorded = false

        WebProbe.run { report in
            recorded = true
            ProbeStore.record("webview", report)

            if let error = report["js_error"] as? String {
                XCTFail("WKWebView JS 执行失败：\(error)")
            } else if let navigationError = report["navigation_error"] as? String {
                XCTFail("WKWebView 加载失败：\(navigationError)")
            } else if report["hasWebGL"] == nil {
                XCTFail("JS 没有返回 hasWebGL 字段，说明结果没解析出来")
            } else if (report["hasWebGL"] as? Bool) == false {
                // 数据点，不是门禁：Intel runner 上 WebGL context 能建但 getParameter 全是 null。
                print("PROBE: 这台 runner 的 WebGL 不可用，渲染路径无法在 CI 上验证")
            } else if let renderer = report["webglRenderer"] as? String, renderer.isEmpty {
                XCTFail("webglRenderer 存在但为空")
            }
            done.fulfill()
        }

        wait(for: [done], timeout: 180)
        XCTAssertTrue(recorded, "180 秒内没收到 WKWebView 回调：WebKit 在 CI 上没起来")
    }
}
