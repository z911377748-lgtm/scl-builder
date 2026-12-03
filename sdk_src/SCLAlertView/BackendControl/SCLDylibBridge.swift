//
//  SCLDylibBridge.swift
//  SCLAlertView - dylib 自动运行桥接
//
//  dylib 被加载/注入后，由 SCLDylibEntry.m 的 constructor 调用本桥接。
//  设计原则：绝不静默失败——每一步都 NSLog，关键失败直接弹诊断窗，
//  并提供一个"自检"入口，把当前状态/配置/连通性一次性显示出来。
//

import Foundation
import UIKit

// MARK: - 补丁引擎 C 接口（来自 SCLDylibEntry.m）

@_silgen_name("SCLActivationPatchInstall")
func SCLActivationPatchInstall() -> Int32

@_silgen_name("SCLActivationPatchInstalled")
func SCLActivationPatchInstalled() -> Int32

@_silgen_name("SCLActivationPatchOkCount")
func SCLActivationPatchOkCount() -> Int32

@_silgen_name("SCLActivationPatchBadCount")
func SCLActivationPatchBadCount() -> Int32

@objc public class SCLDylibBridge: NSObject {

    private static let instance = SCLDylibBridge()
    private var started = false
    private var probeReported = false
    private var lines: [String] = []

    @objc public class func sharedInstance() -> SCLDylibBridge {
        return instance
    }

    @objc public func start() {
        log("constructor 已触发（dylib 已被加载）")
        DispatchQueue.main.async { [weak self] in
            self?.bootstrap(attempt: 0)
        }
    }

    // MARK: 主流程

    private func bootstrap(attempt: Int) {
        guard !started else { return }

        let windows = UIApplication.shared.windows
        let win = windows.first(where: { $0.isKeyWindow }) ?? windows.first

        if win == nil {
            if attempt < 60 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.bootstrap(attempt: attempt + 1)
                }
                return
            }
            started = true
            log("未找到可用 window（等了 15 秒）")
            showDiag("SCL 已注入但未找到窗口",
                     "dylib 已加载，但拿不到 App 的 window。\n\(summary())")
            return
        }

        started = true
        log("拿到 window，开始初始化")

        // 0) 双向绑定：补丁必须已装成功，否则不弹窗
        //
        //    SCLDylibEntry.m 的 constructor 会在调用 start() 之前先装补丁，
        //    这里再确认一次。装不上说明主二进制不是 AirIPCC v1.3 build 1.3，
        //    或者 __text 无法改保护（Hardened Runtime）。
        //    这种情况下弹窗没有任何意义 —— 用户想要的「去验证」并没有生效。
        if SCLActivationPatchInstalled() == 0 {
            let ok = SCLActivationPatchOkCount()
            let bad = SCLActivationPatchBadCount()
            log("补丁未安装 ok=\(ok) bad=\(bad)，跳过弹窗")
            showDiag("激活补丁未生效",
                     "检测到本 dylib 的激活校验补丁没有安装成功。\n"
                     + "命中 \(ok) 处，失败 \(bad) 处。\n\n"
                     + "可能原因：\n"
                     + "1. 主程序不是 AirIPCC v1.3 build 1.3\n"
                     + "2. 重签时开启了 Hardened Runtime\n\n"
                     + summary())
            return
        }
        log("补丁已安装 ok=\(SCLActivationPatchOkCount())")

        // 1) 检查配置是否固化
        let embedded = SCLCustomerConfig.isEmbedded
        log("配置已固化=\(embedded)  configURL=\(SCLCustomerConfig.configURL)")
        guard embedded else {
            showDiag("SCL 配置未固化",
                     "dylib 里域名仍是占位符：\(SCLCustomerConfig.configURL)\n"
                     + "说明构建时没替换客户配置，请重新在后台「在线打包」生成 dylib。\n\(summary())")
            return
        }

        // 2) 应用配置
        let ok = SCLBackendController.shared.autoConfigureFromBundle()
        log("autoConfigureFromBundle=\(ok)")
        guard ok else {
            showDiag("SCL 配置读取失败", "未能读取到有效域名配置。\n\(summary())")
            return
        }

        // 3) 连通性探测（异步，失败会弹诊断窗）
        probeBackend()

        // 4) 启动状态机
        SCLBackendController.shared.bootstrap(on: win)
        log("bootstrap 完成，当前状态=\(SCLBackendController.shared.state.rawValue)")

        // 5) 兜底：3 秒后如果屏幕上没有任何弹窗，弹自检窗说明为什么
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            let ctrl = SCLBackendController.shared
            let state = ctrl.state.rawValue
            let has = ctrl.ui.hasVisibleAlert
            self.log("3 秒检查: state=\(state) hasVisibleAlert=\(has)")
            if state == "idle" && !has && !self.probeReported {
                self.showDiag("SCL 已启动但无弹窗",
                              "状态机为 idle 且没有弹窗。常见原因：\n"
                              + "• 后台没配公告也没配按钮\n"
                              + "• 或配置验签失败回退了缓存\n"
                              + "• 或授权/拦截条件都不满足\n\n\(self.summary())")
            } else if !has && !self.probeReported {
                self.showDiag("SCL 状态=\(state) 但没有弹窗",
                              "状态机认为该弹，但界面没有窗口。\n\(self.summary())")
            }
        }
    }

    // MARK: 连通性探测

    private func probeBackend() {
        guard let url = URL(string: SCLCustomerConfig.configURL) else {
            showDiag("SCL 配置地址无效", SCLCustomerConfig.configURL)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self, !self.probeReported else { return }
            self.probeReported = true

            if let err = err {
                self.log("后台连接失败: \(err.localizedDescription)")
                self.showDiag("SCL 无法连接后台",
                              "地址：\(url.absoluteString)\n错误：\(err.localizedDescription)\n\n"
                              + "请确认手机能访问该 https 域名、证书有效。\n\(self.summary())")
                return
            }
            guard let http = resp as? HTTPURLResponse else {
                self.log("后台返回非 HTTP 响应")
                return
            }
            if http.statusCode != 200 {
                self.log("后台 HTTP \(http.statusCode)")
                self.showDiag("SCL 后台返回异常",
                              "地址：\(url.absoluteString)\nHTTP \(http.statusCode)\n\(self.summary())")
                return
            }

            let bytes = data?.count ?? 0
            self.log("后台连通正常，返回 \(bytes) 字节")

            // 尝试解析，看看服务端到底下发了什么
            if let d = data, let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                let disabled = (obj["disabled"] as? Bool) ?? false
                let mode = (obj["license_mode"] as? String) ?? "free"
                let btns = (obj["buttons"] as? [Any])?.count ?? 0
                let ann = obj["announcement"] != nil ? "有" : "无"
                let unchanged = (obj["unchanged"] as? Bool) ?? false
                self.log("下发: disabled=\(disabled) license=\(mode) buttons=\(btns) ann=\(ann) unchanged=\(unchanged)")
            }
        }.resume()
    }

    // MARK: 诊断

    private func log(_ s: String) {
        lines.append(s)
        NSLog("[SCLDylib] " + s)
    }

    private func summary() -> String {
        let ctrl = SCLBackendController.shared
        return [
            "--- 自检 ---",
            "域名: \(SCLCustomerConfig.configURL)",
            "AppID: \(SCLCustomerConfig.appID)",
            "密钥长度: \(SCLCustomerConfig.hmacSecret.count)",
            "状态: \(ctrl.state.rawValue)",
            "等级: \(ctrl.tier.rawValue)",
            "有弹窗: \(ctrl.ui.hasVisibleAlert)",
            "缓存回退: \(ctrl.remote.usedCacheFallback)",
            "最近错误: \(ctrl.remote.lastError ?? "无")",
            "日志:",
            lines.suffix(8).joined(separator: "\n")
        ].joined(separator: "\n")
    }

    /// 手动唤出自检（供 Frida / 调试调用）
    @objc public func diagnose() {
        DispatchQueue.main.async {
            self.showDiag("SCL 自检", self.summary())
        }
    }

    private func showDiag(_ title: String, _ message: String) {
        log("诊断弹窗: \(title)")
        DispatchQueue.main.async {
            let alert = SCLAlertView(appearance: SCLAlertView.SCLAppearance(
                showCloseButton: true,
                hideWhenBackgroundViewIsTapped: true,
                buttonsLayout: .vertical
            ))
            alert.showWarning(title,
                              subTitle: message,
                              closeButtonTitle: "知道了",
                              animationStyle: SCLAnimationStyle.topToBottom,
                              window: nil)
        }
    }
}
