//
//  SCLRemoteConfigManager.swift
//  SCLAlertView - BackendControl
//
//  后台配置拉取 / 缓存 / HMAC 验签 / 激活码校验 / 本地等级状态。
//
//  刷新策略（解决"改了后台要等很久才生效"）：
//    1. 默认 15 秒轮询（可在后台配置），失败时指数退避，最长 120 秒
//    2. App 回到前台立刻刷新（didBecomeActive）
//    3. 支持 refreshNow() 主动刷新
//    4. 用 since 参数做增量：内容没变时服务端只返回 {"unchanged":true}，省流量
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 管理器配置

public struct SCLRemoteConfigOptions {
    public var configURL: URL
    public var activationURL: URL?
    /// 事件日志上报地址（可选；为空则从 configURL 推导）
    public var logURL: URL?
    public var hmacSecret: String
    public var pollInterval: TimeInterval   // 0 表示不自动轮询
    public var timeout: TimeInterval
    public var appId: String?
    public var customHeaders: [String: String]

    public init(configURL: URL,
                activationURL: URL? = nil,
                logURL: URL? = nil,
                hmacSecret: String = "",
                pollInterval: TimeInterval = 15,
                timeout: TimeInterval = 15,
                appId: String? = nil,
                customHeaders: [String: String] = [:]) {
        self.configURL = configURL
        self.activationURL = activationURL
        self.logURL = logURL
        self.hmacSecret = hmacSecret
        self.pollInterval = pollInterval
        self.timeout = timeout
        self.appId = appId
        self.customHeaders = customHeaders
    }

    /// 推导日志上报地址：把 config.php 换成 log.php
    var resolvedLogURL: URL? {
        if let u = logURL { return u }
        var s = configURL.absoluteString
        guard let r = s.range(of: "config.php") else { return nil }
        s.replaceSubrange(r, with: "log.php")
        return URL(string: s)
    }
}

// MARK: - 回调类型

public typealias SCLConfigResult = (Result<SCLRemoteConfig, Error>) -> Void
public typealias SCLActivationResult = (Result<SCLActivationResponse, Error>) -> Void

public enum SCLBackendError: LocalizedError {
    case invalidURL
    case badStatus(Int)
    case emptyData
    case decodeFailed(String)
    case signatureMismatch
    case noActivationURL
    case staleConfig
    case serverMessage(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:            return "远程地址无效"
        case .badStatus(let c):      return "服务端返回 \(c)"
        case .emptyData:             return "服务端返回空数据"
        case .decodeFailed(let m):   return "配置解析失败: \(m)"
        case .signatureMismatch:     return "配置签名校验失败"
        case .noActivationURL:       return "未配置激活码校验地址"
        case .staleConfig:           return "配置不可用且无本地缓存"
        case .serverMessage(let m):  return m
        }
    }
}

// MARK: - 管理器

open class SCLRemoteConfigManager {

    public static let shared = SCLRemoteConfigManager()

    public var options: SCLRemoteConfigOptions?
    public var deviceInfo: SCLDeviceInfo = .current

    /// 最近一次成功获取的配置
    public private(set) var currentConfig: SCLRemoteConfig?
    /// 内容指纹，用于增量请求与去重
    public private(set) var currentContentKey: String?
    /// 最近一次错误（供诊断显示，避免"没效果却查不到原因"）
    public private(set) var lastError: String?
    /// 最近一次是否用了缓存回退
    public private(set) var usedCacheFallback: Bool = false

    private let session: URLSession
    private let cache = SCLConfigCache()
    private var pollTimer: Timer?
    private var configListeners: [UUID: (SCLRemoteConfig) -> Void] = [:]
    private var foregroundObserver: NSObjectProtocol?

    private var consecutiveFailures = 0
    private var isFetching = false

    public init() {
        let conf = URLSessionConfiguration.default
        conf.timeoutIntervalForRequest = 15
        conf.requestCachePolicy = .reloadIgnoringLocalCacheData
        conf.urlCache = nil
        self.session = URLSession(configuration: conf)

        #if canImport(UIKit)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshNow()
        }
        #endif
    }

    deinit {
        pollTimer?.invalidate()
        if let o = foregroundObserver {
            NotificationCenter.default.removeObserver(o)
        }
    }

    // MARK: 缓存读取

    public var cachedConfig: SCLRemoteConfig? {
        return cache.loadConfig()
    }

    /// 激活状态内存缓存（避免每次读 UserDefaults 并重复解码）
    private var activationCache: SCLActivationState?
    private var activationLoaded = false

    private func loadActivationState() -> SCLActivationState? {
        if activationLoaded { return activationCache }
        activationCache = cache.loadActivation()
        activationLoaded = true
        return activationCache
    }

    private func setActivationState(_ s: SCLActivationState?) {
        activationCache = s
        activationLoaded = true
    }

    /// 当前生效用户等级：没有激活码 / 激活过期 => 免费用户
    public var currentTier: SCLUserTier {
        guard let state = loadActivationState(), !state.response.isExpired else { return .free }
        return state.response.tier
    }

    public var cachedActivation: SCLActivationResponse? {
        guard let state = loadActivationState(), !state.response.isExpired else { return nil }
        return state.response
    }

    // MARK: 拉取配置

    /// 立即刷新（用户操作后、回到前台时调用）
    public func refreshNow() {
        fetchConfig(completion: nil)
    }

    @discardableResult
    public func fetchConfig(completion: SCLConfigResult? = nil) -> URLSessionDataTask? {
        guard let options = options else {
            completion?(.failure(SCLBackendError.invalidURL))
            return nil
        }
        if isFetching { return nil }
        isFetching = true

        // 带上设备信息（后台据此记录设备列表 / 远程控制）
        // 以及 since 内容指纹（内容没变时服务端只回一个短响应）
        var urlString = options.configURL.absoluteString
        if var comps = URLComponents(string: urlString) {
            var items = comps.queryItems ?? []
            items.removeAll { $0.name == "since" || $0.name == "udid" }

            for (k, v) in deviceInfo.queryItems {
                items.removeAll { $0.name == k }
                items.append(URLQueryItem(name: k, value: v))
            }
            if let key = currentContentKey ?? cache.loadContentKey(), !key.isEmpty {
                items.append(URLQueryItem(name: "since", value: key))
            }
            comps.queryItems = items
            if let u = comps.url { urlString = u.absoluteString }
        }

        guard let url = URL(string: urlString) else {
            isFetching = false
            completion?(.failure(SCLBackendError.invalidURL))
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = options.timeout
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        options.customHeaders.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }

        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            defer { self.isFetching = false }

            if let error = error {
                self.finishFromCache(error, completion: completion)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                self.finishFromCache(SCLBackendError.emptyData, completion: completion)
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                self.finishFromCache(SCLBackendError.badStatus(http.statusCode), completion: completion)
                return
            }
            guard let data = data, !data.isEmpty else {
                self.finishFromCache(SCLBackendError.emptyData, completion: completion)
                return
            }

            // 服务端告知"内容未变化"
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               (obj["unchanged"] as? Bool) == true {
                self.consecutiveFailures = 0
                self.lastError = nil
                self.usedCacheFallback = false
                // 保证 completion 一定被调用：无当前配置时清空 since 重试一次完整拉取
                if let cur = self.currentConfig ?? self.cache.loadConfig() {
                    DispatchQueue.main.async { completion?(.success(cur)) }
                } else {
                    self.cache.clearContentKey()
                    self.currentContentKey = nil
                    // 等本轮 isFetching 释放后再重拉完整配置
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        self.fetchConfig(completion: completion)
                    }
                }
                return
            }

            // 客户隔离校验：响应里的 app_id 必须与当前客户一致，否则视为串包
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let respApp = obj["app_id"] as? String, !respApp.isEmpty {
                let myApp = options.appId
                    ?? (SCLCustomerConfig.isEmbedded ? SCLCustomerConfig.appID : "")
                if !myApp.isEmpty && respApp != myApp {
                    self.lastError = "配置串包：请求 \(myApp) 却收到 \(respApp) 的配置，已丢弃。请检查服务器/CDN 缓存。"
                    self.finishFromCache(SCLBackendError.serverMessage(self.lastError!), completion: completion)
                    return
                }
            }

            do {
                let config = try JSONDecoder().decode(SCLRemoteConfig.self, from: data)
                guard SCLHMAC.verify(key: options.hmacSecret,
                                     message: config.signingPayload,
                                     signature: config.signature) else {
                    self.lastError = "签名校验失败：服务端签名串与客户端不一致。常见原因是 dylib 与后台 PHP 版本不匹配，请重新打包并注入最新 dylib。"
                    self.finishFromCache(SCLBackendError.signatureMismatch, completion: completion)
                    return
                }

                let key = config.contentKey
                let changed = (key != self.currentContentKey)

                self.lastError = nil
                self.usedCacheFallback = false
                self.consecutiveFailures = 0
                self.currentConfig = config
                self.currentContentKey = key
                self.cache.saveConfig(data)
                self.cache.saveContentKey(key)

                // 后台下发的轮询间隔立即生效
                self.applyRemotePollInterval(config)

                DispatchQueue.main.async { completion?(.success(config)) }
                if changed {
                    self.notifyListeners(config)
                }
            } catch let decodeError {
                self.finishFromCache(SCLBackendError.decodeFailed(decodeError.localizedDescription),
                                     completion: completion)
            }
        }
        task.resume()
        return task
    }

    private func finishFromCache(_ error: Error, completion: SCLConfigResult?) {
        consecutiveFailures += 1
        if lastError == nil { lastError = error.localizedDescription }
        usedCacheFallback = true
        if let cached = cache.loadConfig() {
            if currentConfig == nil {
                currentConfig = cached
                currentContentKey = cache.loadContentKey()
            }
            DispatchQueue.main.async { completion?(.success(cached)) }
        } else {
            DispatchQueue.main.async { completion?(.failure(error)) }
        }
    }

    // MARK: 激活码校验

    @discardableResult
    public func activate(code: String, completion: SCLActivationResult? = nil) -> URLSessionDataTask? {
        guard let options = options, let url = options.activationURL else {
            completion?(.failure(SCLBackendError.noActivationURL))
            return nil
        }
        let payload = SCLActivationRequest(
            code: code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            deviceId: deviceInfo.deviceId,
            appId: options.appId ?? deviceInfo.appId,
            bundleId: deviceInfo.bundleId,
            appVersion: deviceInfo.appVersion,
            build: deviceInfo.build,
            ts: Date().timeIntervalSince1970,
            nonce: UUID().uuidString
        )

        var request = URLRequest(url: url)
        request.timeoutInterval = options.timeout
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        options.customHeaders.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.httpBody = try? JSONEncoder().encode(payload)

        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async { completion?(.failure(error)) }
                return
            }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                DispatchQueue.main.async { completion?(.failure(SCLBackendError.badStatus(status))) }
                return
            }
            guard let data = data, !data.isEmpty else {
                DispatchQueue.main.async { completion?(.failure(SCLBackendError.emptyData)) }
                return
            }
            do {
                let result = try JSONDecoder().decode(SCLActivationResponse.self, from: data)
                guard SCLHMAC.verify(key: options.hmacSecret,
                                     message: result.signingPayload,
                                     signature: result.signature) else {
                    DispatchQueue.main.async { completion?(.failure(SCLBackendError.signatureMismatch)) }
                    return
                }
                if result.valid && !result.isExpired {
                    self.cache.saveActivation(result, code: payload.code)
                    // 同步内存缓存，让 currentTier 立即反映新等级
                    self.setActivationState(SCLActivationState(
                        response: result,
                        code: payload.code,
                        activatedAt: Date().timeIntervalSince1970
                    ))
                }
                DispatchQueue.main.async { completion?(.success(result)) }
                // 不在内部刷新配置：由 SCLBackendController 的单一状态机统一处理，
                // 避免激活回调与配置监听同时渲染造成弹窗混乱。
            } catch let decodeError {
                DispatchQueue.main.async {
                    completion?(.failure(SCLBackendError.decodeFailed(decodeError.localizedDescription)))
                }
            }
        }
        task.resume()
        return task
    }

    public func clearActivation() {
        cache.clearActivation()
        setActivationState(nil)
        refreshNow()
    }

    // MARK: 事件日志上报

    /// 上报一条事件到后台（异步、失败静默，不影响主流程）
    /// 事件名如：launch / config_ok / config_fail / gate_shown / activate_ok / kill_hit
    public func reportEvent(_ event: String, detail: String = "") {
        guard let options = options, let url = options.resolvedLogURL else { return }
        let payload: [String: Any] = [
            "app_id": options.appId ?? deviceInfo.appId,
            "udid":   deviceInfo.udid,
            "event":  String(event.prefix(64)),
            "detail": String(detail.prefix(500)),
            "ver":    deviceInfo.appVersion
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        options.customHeaders.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }

        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    // MARK: 版本号 / 监听

    /// 是否需要强制升级：优先按 min_version（支持小数点）比较 appVersion，
    /// 没有 min_version 时回退按 min_build 比较整数 build。
    public func isBuildBlocked(_ config: SCLRemoteConfig) -> Bool {
        if let mv = config.minVersion, !mv.trimmingCharacters(in: .whitespaces).isEmpty {
            return SCLVersion.isOlder(deviceInfo.appVersion, than: mv)
        }
        guard let minBuild = config.minBuild, minBuild > 0 else { return false }
        return deviceInfo.build < minBuild
    }

    public func addConfigListener(_ listener: @escaping (SCLRemoteConfig) -> Void) -> UUID {
        let id = UUID()
        DispatchQueue.main.async { self.configListeners[id] = listener }
        return id
    }

    public func removeConfigListener(_ id: UUID) {
        DispatchQueue.main.async { self.configListeners[id] = nil }
    }

    private func notifyListeners(_ config: SCLRemoteConfig) {
        DispatchQueue.main.async {
            self.configListeners.values.forEach { $0(config) }
        }
    }

    // MARK: 自动轮询（间隔由后台下发，动态生效）

    /// 后台下发的轮询间隔（秒）；0 表示用 dylib 内置的默认值
    private var remotePollInterval: TimeInterval = 0

    /// 当前生效的间隔
    private var effectiveInterval: TimeInterval {
        let fallback = options?.pollInterval ?? 15
        return remotePollInterval > 0 ? remotePollInterval : max(1, fallback)
    }

    /// 收到新配置后调用：若间隔变了，立刻按新值重排定时器
    public func applyRemotePollInterval(_ config: SCLRemoteConfig) {
        let newVal = config.pollInterval
        let changed = (newVal != remotePollInterval)
        remotePollInterval = newVal
        if changed {
            NSLog("[SCLDylib] 轮询间隔更新为 \(effectiveInterval) 秒")
            // 立即按新间隔重排（不用等当前计时器走完）
            restartPolling()
        }
    }

    public func startPolling() {
        stopPolling()
        fetchConfig()
        scheduleNext(interval: effectiveInterval)
    }

    public func restartPolling() {
        guard effectiveInterval > 0 else { stopPolling(); return }
        stopPolling()
        scheduleNext(interval: effectiveInterval)
    }

    private func scheduleNext(interval: TimeInterval) {
        pollTimer?.invalidate()
        let base = effectiveInterval
        // 失败退避上限 = max(30, 4×间隔)，避免一次抖动就等两分钟
        let cap = max(30, base * 4)
        let t = Timer(timeInterval: max(1, interval), repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.fetchConfig()
            let next: TimeInterval
            if self.consecutiveFailures == 0 {
                next = self.effectiveInterval
            } else {
                next = min(cap, self.effectiveInterval * pow(2, Double(min(self.consecutiveFailures, 3))))
            }
            self.scheduleNext(interval: next)
        }
        pollTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    public func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}

// MARK: - 本地缓存

/// 本地缓存：所有 key 都按 appId 隔离，避免多客户共用一个 UserDefaults 时串台。
private final class SCLConfigCache {
    private let defaults = UserDefaults.standard
    /// 当前客户的命名空间（appId + bundleId），空则退化为全局（旧版本兼容）
    private let scope: String

    private var configKey: String    { "com.sclalertview.\(scope).remote_config" }
    private var contentKeyKey: String{ "com.sclalertview.\(scope).config_content_key" }
    private var activationKey: String{ "com.sclalertview.\(scope).activation" }

    init() {
        let appId = SCLCustomerConfig.isEmbedded ? SCLCustomerConfig.appID : ""
        let bundle = Bundle.main.bundleIdentifier ?? "unknown"
        // 用 appId 优先；没有固化配置时用 bundleId 区分不同 App
        let raw = appId.isEmpty ? bundle : appId
        // 只保留安全字符，避免 key 含非法字符
        self.scope = raw.replacingOccurrences(of: "/", with: "_")
                          .replacingOccurrences(of: " ", with: "_")
    }

    func saveConfig(_ data: Data) {
        defaults.set(data, forKey: configKey)
    }

    func loadConfig() -> SCLRemoteConfig? {
        guard let data = defaults.data(forKey: configKey) else { return nil }
        return try? JSONDecoder().decode(SCLRemoteConfig.self, from: data)
    }

    func saveContentKey(_ key: String) {
        defaults.set(key, forKey: contentKeyKey)
    }

    func clearContentKey() {
        defaults.removeObject(forKey: contentKeyKey)
    }

    func loadContentKey() -> String? {
        return defaults.string(forKey: contentKeyKey)
    }

    func saveActivation(_ response: SCLActivationResponse, code: String) {
        let state = SCLActivationState(response: response, code: code, activatedAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: activationKey)
        }
    }

    func loadActivation() -> SCLActivationState? {
        guard let data = defaults.data(forKey: activationKey) else { return nil }
        return try? JSONDecoder().decode(SCLActivationState.self, from: data)
    }

    func clearActivation() {
        defaults.removeObject(forKey: activationKey)
    }
}

private struct SCLActivationState: Codable {
    let response: SCLActivationResponse
    let code: String
    let activatedAt: TimeInterval
}
