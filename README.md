# catalyst-probe

一个独立的最小工程，用来回答一个问题：**Mac Catalyst 能不能在 GitHub 托管的 macOS runner 上验证？**

它不碰 `app_faicad` 的任何代码，只用一个空壳 App + 一个 XCTest Bundle + 一段 JS 探针，把这件事拆成四道门禁和一组数据点。

## 四道门禁

| 门 | 验什么 | 判据 |
|---|---|---|
| 1. SDK | runner 的 macOS SDK 里有没有 `System/iOSSupport`（Catalyst 用的那份 UIKit） | 目录存在 |
| 2. 三元组 | `arm64-apple-ios17.0-macabi` / `x86_64-…-macabi` 能不能编 C / C++ / Swift | 双架构全过 |
| 3. 构建 | `xcodebuild build -destination 'platform=macOS,variant=Mac Catalyst'` 出 .app | 产物 Mach-O 的 `LC_BUILD_VERSION` 里写着 `MACCATALYST` |
| 4. 测试 | `xcodebuild test` 在 Catalyst destination 上能不能真跑起来并给出结果 | `test01`（进程确为 macCatalyst）+ `test05`（WKWebView 能加载并执行 JS） |

四道全绿 = **CI 可以承担 Catalyst 的编译门禁和逻辑测试**。

## 一组数据点（记录但不设门禁）

这些是"CI 能验证到什么程度"的边界数据，写进 `probe-report/*.json`，汇总在 Actions 的 Summary 里：

- `metal_available` / `metal_device`：runner 有没有 Metal 设备。没有 = 渲染路径在 CI 上验不了。
- `hasWebGL` / `webglRenderer` / `webglUnmaskedRenderer`：WKWebView 里 WebGL 是否可用、走的是哪套渲染器。
- `raf.frames` / `raf.timedOut`：`requestAnimationFrame` 是否被驱动，`timedOut: true` 说明没有真实的显示刷新。
- `application_state` / `window_is_key` / `screen_bounds` / `screen_scale`：有没有前台 UI 会话、虚拟屏分辨率与缩放。
- `app_host`：测试带着 host app 跑起来时，SwiftUI 生命周期里跑通 WebKit 的结果（说明"真实 App 进程"这一层没问题）。
- `app_launch`：单独启动 GUI 进程时写回的结果；没有就是 `::warning::`，不算失败。
- `swiftpm_macabi`：SwiftPM 能不能直接产 macabi 的诊断结果，只记录不设门禁。

## 怎么跑

1. 把这整个目录拷成一个**独立的 GitHub 仓库**（私有即可）：

   ```bash
   cp -r catalyst-probe ~/repos/catalyst-probe
   cd ~/repos/catalyst-probe
   git init && git add -A && git commit -m "catalyst probe"
   git remote add origin git@github.com:<you>/catalyst-probe.git
   git push -u origin main
   ```

2. 打开 Actions → `Catalyst Probe` → 等两个 job（`macos-15` arm64、`macos-15-intel` x86_64）跑完。
3. 看 Summary 里的表格；需要细节就看 `probe-<arch>` artifact 里的 `*.json` 和 `test.log`。

> 注意：`app_faicad` 已经在 gitcode 上，且根目录的 `.github/workflows/ci.yml` 只跑 ubuntu。**GitHub 只认仓库根的 `.github/workflows/`**，所以这个目录里的 workflow 放进 `app_faicad` 子目录不会被执行——它要么是独立仓，要么把 yml 提到根目录。

## 本地跑（有 Mac 时）

```bash
brew install xcodegen
xcodegen generate --spec project.yml
# 注意是 TEST_RUNNER_ 前缀：xcodebuild 会把它剥掉再交给 test runner。
TEST_RUNNER_PROBE_REPORT_DIR="$PWD/probe-report" xcodebuild test \
  -project CatalystProbe.xcodeproj \
  -scheme CatalystProbe \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath build \
  CODE_SIGN_IDENTITY=-
```

没有环境变量时，探针会把结果写到 `$TMPDIR/probe-report/`，并在控制台打印 `PROBE_REPORT_DIR 未设置，回退到 …`。

## 工程结构

```
project.yml                        xcodegen 定义（App + 单测，开 Catalyst）
Sources/CatalystProbeApp.swift     SwiftUI 空壳，跑一遍探针并展示
Sources/Probe.swift                探针本体：环境 / Metal / WKWebView+WebGL / 落盘
Tests/CatalystProbeTests.swift     5 个用例，2 个是门禁，3 个只记数据
.github/workflows/catalyst-probe.yml
```

## 每个失败对应什么结论

| 红在哪 | 说明什么 | 该怎么办 |
|---|---|---|
| 门 1：找不到 `iOSSupport/UIKit.framework` | 这台 runner 的镜像不带 Catalyst 的 SDK 组件（异常情况） | 换 `macos-26` 或 `xcode-27` 镜像再试 |
| 门 2：`macabi` 编译失败 | 三元组/部署目标写错，或 SDK 版本与 iOS 部署目标不兼容 | 改 `IOS_DEPLOYMENT_TARGET`（见下） |
| 门 3 构建失败 | 工程配置问题：`SUPPORTS_MACCATALYST` / `SUPPORTED_PLATFORMS` / 签名 | 看 `build-*.log`，九成是 `SUPPORTED_PLATFORMS` 少了 `macosx` |
| 门 3 产物不是 `MACCATALYST` | 实际按 iOS 编了，destination 没生效 | 检查 `-destination` 是否带 `variant=Mac Catalyst` |
| 门 4 `test01` 失败 | 测试进程不是 Catalyst 目标 | 同上，destination 或 scheme 的 test action 不对 |
| 门 4 `test05` 失败 | WKWebView 起不来或 JS 不执行 | 这是硬结论：**CI 验不了这条**，只能真机 |
| 门 4 报 `TEST_HOST` 相关错误 | 路径写成了 iOS 形状（`.app/` 下直接是二进制） | 我们已在 `project.yml` 里显式写成 `.app/Contents/MacOS/…` |
| `app_launch` warning | 没有 Aqua 会话，GUI 进程起不来 | 不影响门禁；GUI 交互本来就得上真机 |
| `screencapture` warning | runner 缺屏幕录制权限 | 别在 CI 上依赖截图，用 XCTest 断言 |

`macabi` 三元组里的版本号是 **iOS 版本**，不是 macOS 版本（`ios17.0-macabi` 对应 macOS 14）。Xcode 16.4 的 SDK 编 `ios17.0` 没问题；如果换到只带新 SDK 的镜像发现编不过，把 `IOS_DEPLOYMENT_TARGET` 调到 SDK 支持的最低值。

## 已知坑（都已在工程里规避）

1. **环境变量进不了测试进程**：`xcodebuild test` 不会把 shell 的 env 原样传进 test runner。用 `TEST_RUNNER_` 前缀，xcodebuild 会剥掉前缀再传给 runner。workflow 里是 `export TEST_RUNNER_PROBE_REPORT_DIR=…`，代码里两个名字都读。
2. **Catalyst 的 `TEST_HOST` 形状不同**：iOS 是 `App.app/App`，Catalyst 是 `App.app/Contents/MacOS/App`。让 xcodegen 自动推断会写成 iOS 形状。
3. **签名**：不用任何证书，`CODE_SIGN_IDENTITY=-`（ad-hoc）就够 macOS 执行与跑测试。公证/分发是另一回事，本工程不涉及。
4. **`macos-14` 已退役**：2026-11-02 起不可用，别写这个 label。Intel 用 `macos-15-intel`。
5. **成本**：macOS 分钟约 $0.062，Linux 是 $0.006。这个 workflow 只在需要时手动触发（`workflow_dispatch`），别挂在每次 push 上。

## 边界

不覆盖（这些得另做验证或上真机）：

- OCCT / CMake 的 `macabi` 交叉编译与链接（本工程只验了 `clang` / `clang++` 单文件编译能过）
- 真实 GPU 性能、帧率、Metal 特性集（CI 是虚拟机）
- 窗口拖拽缩放、多显示器、触控板手势、菜单栏、输入法
- Developer ID 签名、公证、DMG 打包
- SwiftPM 直接产 `macabi`（workflow 里作为**诊断项**跑一次，结果写进 `swiftpm.json`，不计入成败）
