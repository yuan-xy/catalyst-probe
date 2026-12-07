import Foundation
import SwiftUI

@main
struct CatalystProbeApp: App {
    var body: some Scene {
        WindowGroup {
            ProbeScreen()
        }
    }
}

struct ProbeScreen: View {
    @State private var lines: [String] = ["探测中…"]
    @State private var finished = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Catalyst Probe").font(.headline)
            Text(finished ? "已完成，结果已落盘" : "探测中，首次加载 WebKit 可能要几秒")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 360)
        .task { await runOnce() }
    }

    @MainActor
    private func runOnce() async {
        let report = await ProbeReport.collect()
        // 被 xcodebuild test 当 host 拉起时是 app_host；CI 的单独启动冒烟才是 app_launch。
        // 分开写，避免测试跑完后冒烟步骤读到旧文件而误判通过。
        let isSmoke = ProcessInfo.processInfo.environment["PROBE_EXIT_AFTER_RUN"] == "1"
        ProbeStore.record(isSmoke ? "app_launch" : "app_host", report)
        lines = report.keys.sorted().map { key in
            "\(key): \(ProbeReport.display(report[key]))"
        }
        finished = true

        // CI 的启动冒烟：跑完即退，让 workflow 用报告文件判断"GUI 进程有没有起来"。
        if isSmoke {
            try? await Task.sleep(nanoseconds: 500_000_000)
            exit(0)
        }
    }
}
