//
//  SCLRemoteModels.swift
//  SCLAlertView - BackendControl
//
//  后台协议数据模型。所有枚举/可选字段都做容错解码：
//  服务端可能下发空字符串（如 min_tier:""），标准 Codable 会直接抛错，
//  导致整份配置解析失败 —— 表现为"后台改了客户端不生效"。
//

import Foundation

// MARK: - 授权模式（后台控制）

public enum SCLLicenseMode: String, Codable {
    case free = "free"   // 免费模式：不出现激活按钮，不拦截
    case paid = "paid"   // 收费模式：显示激活按钮，未激活不可进入

    public static func parse(_ raw: String?) -> SCLLicenseMode {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return .free }
        return SCLLicenseMode(rawValue: raw.lowercased()) ?? .free
    }
}

// MARK: - 用户等级（免费 / 收费）

public enum SCLUserTier: String, Codable {
    case unknown = "unknown"
    case free    = "free"
    case paid    = "paid"

    public var rank: Int {
        switch self {
        case .paid:    return 2
        case .free:    return 1
        case .unknown: return 0
        }
    }

    public var displayName: String {
        switch self {
        case .paid:    return "专业版"
        case .free:    return "免费版"
        case .unknown: return "未激活"
        }
    }

    /// 容错：空串 / 未知值 一律按 free 处理，不抛错
    public static func parse(_ raw: String?) -> SCLUserTier? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        return SCLUserTier(rawValue: raw.lowercased()) ?? nil
    }
}

// MARK: - 远程按钮

public struct SCLRemoteAction: Codable {
    public enum ActionType: String, Codable {
        case url
        case deepLink
        case activateDialog
        case close
        case custom

        public static func parse(_ raw: String?) -> ActionType {
            guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return .custom }
            return ActionType(rawValue: raw) ?? .custom
        }
    }

    public let id: String
    public let title: String
    public let type: ActionType
    public let value: String?
    public let style: String?
    public let minTier: SCLUserTier?

    enum CodingKeys: String, CodingKey {
        case id, title, type, value, style
        case minTier = "min_tier"
    }

    public init(id: String,
                title: String,
                type: ActionType,
                value: String? = nil,
                style: String? = nil,
                minTier: SCLUserTier? = nil) {
        self.id = id
        self.title = title
        self.type = type
        self.value = value
        self.style = style
        self.minTier = minTier
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id    = (try c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        title = (try c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        type  = ActionType.parse(try c.decodeIfPresent(String.self, forKey: .type))
        value = try c.decodeIfPresent(String.self, forKey: .value)
        style = try c.decodeIfPresent(String.self, forKey: .style)
        minTier = SCLUserTier.parse(try c.decodeIfPresent(String.self, forKey: .minTier))
    }

    public func visible(for tier: SCLUserTier) -> Bool {
        guard let minTier = minTier else { return true }
        return tier.rank >= minTier.rank
    }
}

// MARK: - 公告

public struct SCLAnnouncement: Codable {
    public let id: String
    public let title: String
    public let body: String
    public let style: String?
    public let showOnce: Bool
    public let confirmTitle: String?

    enum CodingKeys: String, CodingKey {
        case id, title, body, style
        case showOnce = "show_once"
        case confirmTitle = "confirm_title"
    }

    public init(id: String,
                title: String,
                body: String,
                style: String? = nil,
                showOnce: Bool = true,
                confirmTitle: String? = nil) {
        self.id = id
        self.title = title
        self.body = body
        self.style = style
        self.showOnce = showOnce
        self.confirmTitle = confirmTitle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id    = (try c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        title = (try c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        body  = (try c.decodeIfPresent(String.self, forKey: .body)) ?? ""
        style = try c.decodeIfPresent(String.self, forKey: .style)
        showOnce = (try c.decodeIfPresent(Bool.self, forKey: .showOnce)) ?? true
        confirmTitle = try c.decodeIfPresent(String.self, forKey: .confirmTitle)
    }
}

// MARK: - 远程终止（闪退控制）

public struct SCLKillSwitch: Codable {
    public enum Mode: String, Codable {
        case exit   // 直接退出，表现为闪退
        case crash  // 触发崩溃，产生崩溃日志

        public static func parse(_ raw: String?) -> Mode {
            guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return .exit }
            return Mode(rawValue: raw) ?? .exit
        }
    }

    public let enabled: Bool
    public let mode: Mode
    public let targets: [String]
    /// 是否对所有设备生效（显式开关，避免"空 targets = 全杀"的歧义）
    public let allDevices: Bool
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case enabled, mode, targets, message
        case allDevices = "all_devices"
    }

    public init(enabled: Bool = false,
                mode: Mode = .exit,
                targets: [String] = [],
                allDevices: Bool = false,
                message: String? = nil) {
        self.enabled = enabled
        self.mode = mode
        self.targets = targets
        self.allDevices = allDevices
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        mode = Mode.parse(try c.decodeIfPresent(String.self, forKey: .mode))
        targets = (try c.decodeIfPresent([String].self, forKey: .targets)) ?? []
        allDevices = (try c.decodeIfPresent(Bool.self, forKey: .allDevices)) ?? false
        message = try c.decodeIfPresent(String.self, forKey: .message)
    }

    /// 该设备是否命中。
    /// 注意：targets 为空时【不】表示全部命中——那会导致"解封后仍然闪退"。
    /// 要终止全部设备，必须显式设置 allDevices=true。
    public func hits(udid: String) -> Bool {
        guard enabled else { return false }
        if allDevices { return true }
        if targets.isEmpty { return false }   // 空列表 = 谁都不杀
        return targets.contains { $0.caseInsensitiveCompare(udid) == .orderedSame }
    }
}

// MARK: - 远程总配置

public struct SCLRemoteConfig: Codable {
    public let schemaVersion: Int
    public let generatedAt: TimeInterval
    public let disabled: Bool
    public let disabledTitle: String?
    public let disabledMessage: String?
    public let announcement: SCLAnnouncement?
    public let buttons: [SCLRemoteAction]
    public let minBuild: Int?
    /// 最低版本号（支持小数点，如 1.2.3）；非空时按版本号比较，优先于 minBuild
    public let minVersion: String?
    public let forceUpdateURL: String?
    /// 更新弹窗自定义标题/提示（为空用默认）
    public let updateTitle: String?
    public let updateMessage: String?
    /// 激活弹窗自定义文案
    public let activationTitle: String?
    public let activationMessage: String?
    public let activationButtonTitle: String?
    public let signature: String?
    /// 服务端计算的内容指纹，用于增量请求（since）与去重
    public let key: String?
    /// 远程终止（闪退）控制
    public let kill: SCLKillSwitch?
    /// 弹窗延迟展示时间（秒），0 = 立即弹出
    public let delay: TimeInterval
    /// 授权模式：free 免费（无激活按钮）/ paid 收费（未激活必须激活）
    public let licenseMode: SCLLicenseMode
    /// 收费模式下未激活时，是否禁止关闭弹窗（默认 true）
    public let licenseBlockClose: Bool
    /// 客户端轮询间隔（秒），由后台下发，动态调整；0 表示让客户端用默认值
    public let pollInterval: TimeInterval

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "v"
        case generatedAt   = "ts"
        case disabled
        case disabledTitle = "disabled_title"
        case disabledMessage = "disabled_message"
        case announcement
        case buttons
        case minBuild      = "min_build"
        case minVersion    = "min_version"
        case forceUpdateURL = "force_update_url"
        case updateTitle   = "update_title"
        case updateMessage = "update_message"
        case activationTitle = "activation_title"
        case activationMessage = "activation_message"
        case activationButtonTitle = "activation_button_title"
        case signature
        case key
        case kill
        case delay
        case licenseMode     = "license_mode"
        case licenseBlockClose = "license_block_close"
        case pollInterval    = "poll_interval"
    }

    public init(schemaVersion: Int,
                generatedAt: TimeInterval,
                disabled: Bool,
                disabledTitle: String? = nil,
                disabledMessage: String? = nil,
                announcement: SCLAnnouncement? = nil,
                buttons: [SCLRemoteAction] = [],
                minBuild: Int? = nil,
                minVersion: String? = nil,
                forceUpdateURL: String? = nil,
                updateTitle: String? = nil,
                updateMessage: String? = nil,
                activationTitle: String? = nil,
                activationMessage: String? = nil,
                activationButtonTitle: String? = nil,
                signature: String? = nil,
                key: String? = nil,
                kill: SCLKillSwitch? = nil,
                delay: TimeInterval = 0,
                licenseMode: SCLLicenseMode = .free,
                licenseBlockClose: Bool = true,
                pollInterval: TimeInterval = 0) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.disabled = disabled
        self.disabledTitle = disabledTitle
        self.disabledMessage = disabledMessage
        self.announcement = announcement
        self.buttons = buttons
        self.minBuild = minBuild
        self.minVersion = minVersion
        self.forceUpdateURL = forceUpdateURL
        self.updateTitle = updateTitle
        self.updateMessage = updateMessage
        self.activationTitle = activationTitle
        self.activationMessage = activationMessage
        self.activationButtonTitle = activationButtonTitle
        self.signature = signature
        self.key = key
        self.kill = kill
        self.delay = delay
        self.licenseMode = licenseMode
        self.licenseBlockClose = licenseBlockClose
        self.pollInterval = pollInterval
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        generatedAt   = (try c.decodeIfPresent(TimeInterval.self, forKey: .generatedAt)) ?? 0
        disabled      = (try c.decodeIfPresent(Bool.self, forKey: .disabled)) ?? false
        disabledTitle = try c.decodeIfPresent(String.self, forKey: .disabledTitle)
        disabledMessage = try c.decodeIfPresent(String.self, forKey: .disabledMessage)
        announcement  = try c.decodeIfPresent(SCLAnnouncement.self, forKey: .announcement)
        buttons       = (try c.decodeIfPresent([SCLRemoteAction].self, forKey: .buttons)) ?? []
        minBuild      = try c.decodeIfPresent(Int.self, forKey: .minBuild)
        // min_version 可能是数字或字符串，都容错成字符串
        if let s = try? c.decodeIfPresent(String.self, forKey: .minVersion) { minVersion = s }
        else if let n = try? c.decodeIfPresent(Double.self, forKey: .minVersion) { minVersion = String(n) }
        else { minVersion = nil }
        forceUpdateURL = try c.decodeIfPresent(String.self, forKey: .forceUpdateURL)
        updateTitle   = try c.decodeIfPresent(String.self, forKey: .updateTitle)
        updateMessage = try c.decodeIfPresent(String.self, forKey: .updateMessage)
        activationTitle = try c.decodeIfPresent(String.self, forKey: .activationTitle)
        activationMessage = try c.decodeIfPresent(String.self, forKey: .activationMessage)
        activationButtonTitle = try c.decodeIfPresent(String.self, forKey: .activationButtonTitle)
        signature     = try c.decodeIfPresent(String.self, forKey: .signature)
        key           = try c.decodeIfPresent(String.self, forKey: .key)
        kill          = try c.decodeIfPresent(SCLKillSwitch.self, forKey: .kill)
        let rawDelay  = (try c.decodeIfPresent(Double.self, forKey: .delay)) ?? 0
        delay         = max(0, min(rawDelay, 86400))   // 上限 24 小时，防误填
        licenseMode   = SCLLicenseMode.parse(try c.decodeIfPresent(String.self, forKey: .licenseMode))
        licenseBlockClose = (try c.decodeIfPresent(Bool.self, forKey: .licenseBlockClose)) ?? true
        let rawPoll   = (try c.decodeIfPresent(Double.self, forKey: .pollInterval)) ?? 0
        pollInterval  = rawPoll <= 0 ? 0 : max(1, min(rawPoll, 300))
    }
}

// MARK: - 激活码

public struct SCLActivationRequest: Codable {
    public let code: String
    public let deviceId: String
    public let appId: String
    public let bundleId: String
    public let appVersion: String
    public let build: Int
    public let ts: TimeInterval
    public let nonce: String

    enum CodingKeys: String, CodingKey {
        case code
        case deviceId = "device_id"
        case appId    = "app_id"
        case bundleId = "bundle_id"
        case appVersion = "app_version"
        case build, ts, nonce
    }
}

public struct SCLActivationResponse: Codable {
    public let valid: Bool
    public let tier: SCLUserTier
    public let expiresAt: TimeInterval?
    public let message: String?
    public let features: [String]
    public let ts: TimeInterval?
    public let signature: String?

    enum CodingKeys: String, CodingKey {
        case valid, tier, message, features, ts, signature
        case expiresAt = "expires_at"
    }

    public init(valid: Bool,
                tier: SCLUserTier,
                expiresAt: TimeInterval? = nil,
                message: String? = nil,
                features: [String] = [],
                ts: TimeInterval? = nil,
                signature: String? = nil) {
        self.valid = valid
        self.tier = tier
        self.expiresAt = expiresAt
        self.message = message
        self.features = features
        self.ts = ts
        self.signature = signature
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        valid = (try c.decodeIfPresent(Bool.self, forKey: .valid)) ?? false
        tier = SCLUserTier.parse(try c.decodeIfPresent(String.self, forKey: .tier)) ?? .free
        expiresAt = try c.decodeIfPresent(TimeInterval.self, forKey: .expiresAt)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        features = (try c.decodeIfPresent([String].self, forKey: .features)) ?? []
        ts = try c.decodeIfPresent(TimeInterval.self, forKey: .ts)
        signature = try c.decodeIfPresent(String.self, forKey: .signature)
    }

    public var isExpired: Bool {
        guard let expiresAt = expiresAt, expiresAt > 0 else { return false }
        return Date().timeIntervalSince1970 > expiresAt
    }
}

// MARK: - 版本号比较

public enum SCLVersion {
    /// 把 "1.2.3" / "v1.2" / "1.2.3.4" 拆成整数数组，忽略非数字段
    public static func parts(_ raw: String) -> [Int] {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "v", with: "")
        return cleaned.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
    }

    /// current < required 返回 true（需要升级）；支持小数点和不同段数
    public static func isOlder(_ current: String, than required: String) -> Bool {
        let a = parts(current)
        let b = parts(required)
        let n = max(a.count, b.count)
        for i in 0..<n {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av < bv }
        }
        return false
    }
}

// MARK: - 内容指纹

extension SCLRemoteConfig {
    /// 不含 ts 的内容指纹；优先用服务端下发的 key（与服务端一致，可让 since 生效）
    public var contentKey: String {
        if let k = key, !k.isEmpty { return k }

        var parts: [String] = [
            "v=\(schemaVersion)",
            "disabled=\(disabled ? 1 : 0)",
            disabledTitle ?? "",
            disabledMessage ?? "",
            String(minBuild ?? 0),
            minVersion ?? "",
            forceUpdateURL ?? "",
            updateTitle ?? "",
            updateMessage ?? "",
            activationTitle ?? "",
            activationMessage ?? "",
            activationButtonTitle ?? "",
            String(Int(delay)),
            licenseMode.rawValue,
            licenseBlockClose ? "1" : "0",
            String(Int(pollInterval))
        ]
        if let a = announcement {
            parts += ["a", a.id, a.title, a.body, a.style ?? "", a.confirmTitle ?? "", a.showOnce ? "1" : "0"]
        } else {
            parts.append("-")
        }
        for b in buttons {
            parts.append([b.id, b.title, b.type.rawValue, b.value ?? "", b.style ?? "", b.minTier?.rawValue ?? ""].joined(separator: "\u{1}"))
        }
        parts.append(killSummary)
        let raw = parts.joined(separator: "\u{1E}")
        return SCLHMAC.sha256(key: "scl-content-key", message: raw)
    }

    private var killSummary: String {
        guard let k = kill else { return "k=-" }
        return "k=\(k.enabled ? 1 : 0)|\(k.mode.rawValue)|\(k.allDevices ? 1 : 0)|\(k.targets.joined(separator: ","))"
    }
}

// MARK: - 签名规范化串（服务端必须使用完全相同的规则）

extension SCLRemoteConfig {
    public var signingPayload: String {
        let ann = announcement?.id ?? ""
        let btnList = buttons.map { "\($0.id):\($0.type.rawValue):\($0.minTier?.rawValue ?? "")" }
                             .joined(separator: ",")
        let killEnabled = (kill?.enabled ?? false) ? 1 : 0
        let killMode = kill?.mode.rawValue ?? ""
        let killAll = (kill?.allDevices ?? false) ? 1 : 0
        let killTargets = (kill?.targets ?? []).joined(separator: ",")

        return [
            "v=\(schemaVersion)",
            "ts=\(Int(generatedAt))",
            "disabled=\(disabled ? 1 : 0)",
            "dt=\(disabledTitle ?? "")",
            "dm=\(disabledMessage ?? "")",
            "ann=\(ann)",
            "at=\(announcement?.title ?? "")",
            "ab=\(announcement?.body ?? "")",
            "as=\(announcement?.style ?? "")",
            "btns=\(btnList)",
            "mb=\(minBuild ?? 0)",
            "mv=\(minVersion ?? "")",
            "fu=\(forceUpdateURL ?? "")",
            "ut=\(updateTitle ?? "")",
            "um=\(updateMessage ?? "")",
            "at1=\(activationTitle ?? "")",
            "am=\(activationMessage ?? "")",
            "ab1=\(activationButtonTitle ?? "")",
            "kill=\(killEnabled)",
            "kill_mode=\(killMode)",
            "kill_all=\(killAll)",
            "kill_targets=\(killTargets)",
            "delay=\(Int(delay))",
            "license_mode=\(licenseMode.rawValue)",
            "license_block_close=\(licenseBlockClose ? 1 : 0)",
            "poll_interval=\(Int(pollInterval))"
        ].joined(separator: "|")
    }
}

extension SCLActivationResponse {
    public var signingPayload: String {
        return [
            "valid=\(valid ? 1 : 0)",
            "tier=\(tier.rawValue)",
            "exp=\(Int(expiresAt ?? 0))",
            "msg=\(message ?? "")",
            "ts=\(Int(ts ?? 0))",
            "features=\(features.sorted().joined(separator: ","))"
        ].joined(separator: "|")
    }
}
