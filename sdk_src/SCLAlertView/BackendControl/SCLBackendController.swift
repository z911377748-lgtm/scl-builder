//
//  SCLBackendController.swift
//  SCLAlertView - BackendControl
//
//  统一门面：单一状态机。同一时刻只渲染【一个】明确状态的弹窗。
//
//  状态优先级（互斥，从上到下）：
//    killed → disabled → forceUpdate → gated → notice → idle
//
//  设计约束：
//    1. 所有渲染必须走 render()，它是唯一入口
//    2. 切换状态先 closeAll()，屏幕上永远只有一个弹窗
//    3. kill 只执行一次（幂等），避免每次轮询都崩溃
//    4. 延迟任务可取消；延迟期间配置变化会取消旧任务
//

import Foundation
import UIKit
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 状态枚举

public enum SCLDisplayState: String {
    case idle
    case killed
    case disabled
    case forceUpdate
    case gated
    case notice
}

open class SCLBackendController {

    public static let shared = SCLBackendController()

    public let remote = SCLRemoteConfigManager.shared
    public let ui = SCLBackendUI.shared

    /// 业务层可注入：远程按钮里 type=custom 的处理
    public var actionHandler: SCLRemoteActionHandler? {
        set { ui.actionHandler = newValue }
        get { ui.actionHandler }
    }

    private weak var window: UIWindow?
    private var didBootstrap = false

    /// 当前状态（唯一真相来源）
    public private(set) var state: SCLDisplayState = .idle
    /// 当前状态对应的指纹，用于避免重复渲染同一状态
    private var stateKey: String?
    /// 延迟任务（仅 notice 用）
    private var pendingWork: DispatchWorkItem?
    /// 最近一次配置
    private var latestConfig: SCLRemoteConfig?

    /// kill 是否已执行（幂等保护，防止轮询反复触发崩溃）
    private var killPerformed = false
    /// 已执行 kill 时的配置指纹（配置变了才允许重新判定）
    private var killFingerprint: String?

    public init() {}

    public func configure(_ options: SCLRemoteConfigOptions) {
        remote.options = options
    }

    // MARK: - 自动配置

    @discardableResult
    public func autoConfigureFromBundle(plistName: String = "SCLConfig") -> Bool {
        if SCLCustomerConfig.isEmbedded,
           let url = URL(string: SCLCustomerConfig.configURL) {
            remote.options = SCLRemoteConfigOptions(
                configURL: url,
                activationURL: URL(string: SCLCustomerConfig.activateURL),
                hmacSecret: SCLCustomerConfig.hmacSecret,
                pollInterval: SCLCustomerConfig.pollInterval,
                timeout: 15,
                appId: SCLCustomerConfig.appID
            )
            return true
        }

        for url in candidatePlistURLs(plistName) {
            guard let d = NSDictionary(contentsOf: url) as? [String: Any],
                  let s = d["SCLConfigURL"] as? String,
                  let configURL = URL(string: s) else { continue }

            let activation: URL? = {
                if let a = d["SCLActivateURL"] as? String, !a.isEmpty { return URL(string: a) }
                return nil
            }()
            let interval: TimeInterval = (d["SCLPollInterval"] as? NSNumber)?.doubleValue ?? 15

            remote.options = SCLRemoteConfigOptions(
                configURL: configURL,
                activationURL: activation,
                hmacSecret: (d["SCLHMACSecret"] as? String) ?? "",
                pollInterval: interval,
                timeout: 15,
                appId: d["SCLAppID"] as? String
            )
            return true
        }
        return false
    }

    private func candidatePlistURLs(_ name: String) -> [URL] {
        var urls: [URL] = []
        if let u = Bundle.main.url(forResource: name, withExtension: "plist") { urls.append(u) }
        if let u = Bundle(for: SCLAlertView.self).url(forResource: name, withExtension: "plist") { urls.append(u) }
        if let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let u = doc.appendingPathComponent(name + ".plist")
            if FileManager.default.fileExists(atPath: u.path) { urls.append(u) }
        }
        return urls
    }

    // MARK: - 启动

    public func bootstrap(on window: UIWindow?) {
        self.window = window
        guard !didBootstrap else {
            remote.refreshNow()
            return
        }
        didBootstrap = true

        // 1) 缓存先渲染（不阻塞）
        if let cached = remote.cachedConfig {
            latestConfig = cached
            render(cached)
        }

        // 2) 配置变化监听
        _ = remote.addConfigListener { [weak self] config in
            guard let self = self else { return }
            self.render(config)
        }

        // 3) 拉最新
        remote.fetchConfig { [weak self] result in
            guard let self = self else { return }
            if case .success(let config) = result {
                self.render(config)
            }
        }

        // 4) 轮询
        if (remote.options?.pollInterval ?? 15) > 0 {
            remote.startPolling()
        }
    }

    // MARK: - 状态机（唯一渲染入口）

    public func render(_ config: SCLRemoteConfig) {
        latestConfig = config

        // 1) 远程终止（幂等：同一指纹只执行一次）
        if let k = config.kill, k.hits(udid: remote.deviceInfo.udid) {
            let fp = "\(k.mode.rawValue)|\(k.message ?? "")|\(k.targets.joined(separator: ","))|\(k.allDevices ? 1 : 0)"
            if killPerformed && killFingerprint == fp {
                return   // 已执行过，静默等待进程被杀
            }
            killPerformed = true
            killFingerprint = fp
            remote.reportEvent("kill_hit", detail: k.mode.rawValue)
            transition(to: .killed, config: config, key: "kill|" + fp)
            performKill(k)
            return
        }
        // 不再命中：复位 kill 状态
        if killPerformed {
            killPerformed = false
            killFingerprint = nil
        }

        // 2) 禁用
        if config.disabled {
            transition(to: .disabled, config: config,
                       key: "disabled|\(config.disabledTitle ?? "")|\(config.disabledMessage ?? "")")
            return
        }

        // 3) 强制升级
        if remote.isBuildBlocked(config) {
            transition(to: .forceUpdate, config: config,
                       key: "update|\(config.minBuild ?? 0)|\(config.minVersion ?? "")|\(config.forceUpdateURL ?? "")")
            return
        }

        // 4) 收费门禁：paid 模式且未激活
        let tier = remote.currentTier
        if config.licenseMode == .paid && tier.rank < SCLUserTier.paid.rank {
            transition(to: .gated, config: config,
                       key: "gated|\(config.licenseBlockClose ? 1 : 0)")
            return
        }

        // 5) 公告 + 按钮（正常内容）
        let ann = config.announcement
        let visible = config.buttons.filter { $0.visible(for: tier) }
        if ann != nil || !visible.isEmpty {
            let key = config.contentKey + "|notice"
            schedule(delay: config.delay, config: config, key: key)
            return
        }

        // 6) 无内容
        transition(to: .idle, config: config, key: nil)
    }

    // MARK: - 状态切换

    private func transition(to newState: SCLDisplayState, config: SCLRemoteConfig, key: String?) {
        // 同状态且指纹相同 -> 不重复渲染
        if state == newState && key == stateKey { return }

        pendingWork?.cancel()
        pendingWork = nil

        // 先清场，再渲染
        ui.closeAll()
        state = newState
        stateKey = key

        // 记录状态切换（便于后台排查设备行为）
        if newState != .idle {
            remote.reportEvent("state_" + newState.rawValue)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            switch newState {
            case .idle, .killed:
                break   // killed 由 performKill 处理

            case .disabled:
                self.ui.showDisabledOverlay(config: config, window: self.window)

            case .forceUpdate:
                self.ui.showForceUpdate(config: config, window: self.window)

            case .gated:
                self.ui.showGate(config: config, manager: self.remote, window: self.window) { [weak self] result in
                    guard let self = self else { return }
                    if case .success(let r) = result, r.valid {
                        self.stateKey = nil
                        if let cfg = self.latestConfig {
                            self.render(cfg)
                        } else {
                            self.refreshUI()
                        }
                    }
                }

            case .notice:
                self.ui.showNotice(config: config, manager: self.remote, window: self.window)
            }
        }
    }

    /// 延迟渲染（仅正常内容弹窗）
    private func schedule(delay: TimeInterval, config: SCLRemoteConfig, key: String) {
        if delay <= 0 {
            transition(to: .notice, config: config, key: key)
            return
        }
        if state == .notice && stateKey == key { return }

        pendingWork?.cancel()
        NSLog("[SCLDylib] 弹窗延迟 \(Int(delay)) 秒")
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let cfg = self.latestConfig ?? config
            self.transition(to: .notice, config: cfg, key: cfg.contentKey + "|notice")
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - 远程终止

    private func performKill(_ k: SCLKillSwitch) {
        let message = k.message ?? ""
        if message.isEmpty {
            doKill(k)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.ui.showKillMessage(message, window: self.window)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.doKill(k) }
        }
    }

    private func doKill(_ k: SCLKillSwitch) {
        switch k.mode {
        case .crash:
            DispatchQueue.main.async { fatalError("SCL: application remotely terminated") }
        case .exit:
            exit(0)
        }
    }

    // MARK: - 对外便利方法

    /// 强制重新渲染（激活成功、手动刷新时用）
    public func refreshUI() {
        forceRender()
    }

    /// 忽略去重，强制按当前状态重新弹一次
    public func forceRender() {
        stateKey = nil
        pendingWork?.cancel()
        pendingWork = nil
        ui.closeAll()
        state = .idle
        if let cfg = latestConfig ?? remote.currentConfig ?? remote.cachedConfig {
            render(cfg)
        } else {
            remote.refreshNow()
        }
    }

    /// 手动弹出公告/菜单（忽略只弹一次）
    public func presentMenu() {
        guard let cfg = latestConfig ?? remote.currentConfig ?? remote.cachedConfig else {
            remote.refreshNow()
            return
        }
        ui.showNotice(config: cfg, manager: remote, window: window, force: true)
    }

    /// 手动弹出激活对话框（总是可取消）
    public func presentActivation(onResult: ((Result<SCLActivationResponse, Error>) -> Void)? = nil) {
        ui.showActivationDialog(manager: remote, window: window, locked: false) { [weak self] result in
            onResult?(result)
            if case .success(let r) = result, r.valid { self?.refreshUI() }
        }
    }

    public var tier: SCLUserTier { remote.currentTier }

    public func isFeatureAllowed(_ minTier: SCLUserTier) -> Bool {
        tier.rank >= minTier.rank
    }

    /// 判断某功能 ID 是否被激活码的 features 列表授权
    public func isFeatureGranted(_ feature: String) -> Bool {
        guard let resp = remote.cachedActivation else { return false }
        return resp.features.contains(feature)
    }
}
