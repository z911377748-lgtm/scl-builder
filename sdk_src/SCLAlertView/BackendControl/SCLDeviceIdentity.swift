//
//  SCLDeviceIdentity.swift
//  SCLAlertView - BackendControl
//
//  设备标识（稳定版 v2）：
//  - 优先从 Keychain 读取，Keychain 存在系统钥匙串，App 重启、重装（同签名/团队）都不丢。
//  - UserDefaults 作为旧数据迁移与兜底。
//  - iOS 读不到硬件 UDID，这里用「稳定设备标识」：IDFV 或生成一次并永久保存的随机 ID。
//  - 统一以 udid 字段上报，后台据此识别设备、绑定、远程控制。
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Keychain 简易封装

private enum SCLKeychain {
    private static let service = "com.sclalertview.identity"

    static func read(_ account: String) -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
        #else
        return nil
        #endif
    }

    static func save(_ account: String, _ value: String) {
        #if canImport(Security)
        let data = Data(value.utf8)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        var add = base
        for (k, v) in attrs { add[k] = v }
        if SecItemAdd(add as CFDictionary, nil) != errSecSuccess {
            // 已存在则更新
            SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        }
        #endif
    }
}

// MARK: - 硬件指纹（跨重装/换签名稳定）

private enum SCLHardware {
    /// 读取 sysctl 硬件标识（如 hw.model / machdep.cpu.brand_string 组合），
    /// 同一台设备恒定，重启、重装、换证书都不变。
    static func fingerprint() -> String {
        #if canImport(Darwin)
        var size = 0
        var raw = ""
        for key in ["hw.model", "hw.machine"] {
            sysctlbyname(key, nil, &size, nil, 0)
            if size > 0 {
                var buf = [CChar](repeating: 0, count: size)
                if sysctlbyname(key, &buf, &size, nil, 0) == 0 {
                    raw = String(cString: buf)
                    if !raw.isEmpty { break }
                }
            }
        }
        guard !raw.isEmpty else { return "" }
        // 哈希成 16 位十六进制字符串
        let digest = SCLSHA256.hash(Data(raw.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        #else
        return ""
        #endif
    }
}

// MARK: - 设备信息

public struct SCLDeviceInfo {
    /// 稳定设备标识（上报给后台的 udid）
    public let udid: String
    public let appId: String
    public let bundleId: String
    public let appVersion: String
    public let build: Int
    public let model: String
    public let osVersion: String
    public let vendorId: String

    /// 兼容旧字段名
    public var deviceId: String { udid }

    public init(udid: String,
                appId: String,
                bundleId: String,
                appVersion: String,
                build: Int,
                model: String,
                osVersion: String,
                vendorId: String = "") {
        self.udid = udid
        self.appId = appId
        self.bundleId = bundleId
        self.appVersion = appVersion
        self.build = build
        self.model = model
        self.osVersion = osVersion
        self.vendorId = vendorId
    }

    public static var current: SCLDeviceInfo {
        let bundle = Bundle.main
        let bundleId = bundle.bundleIdentifier ?? "unknown.bundle"
        let appId = bundle.object(forInfoDictionaryKey: "SCLAppID") as? String ?? bundleId
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let buildString = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"

        #if canImport(UIKit)
        let model = UIDevice.current.model
        let os = UIDevice.current.systemVersion
        let idfv = UIDevice.current.identifierForVendor?.uuidString
            .replacingOccurrences(of: "-", with: "").lowercased() ?? ""
        #else
        let model = "unknown"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let idfv = ""
        #endif

        let uddKey = "com.sclalertview.device_udid"
        let kcAccount = "device_udid"

        // 1) Keychain（最稳定，重启/重装保留）
        var udid: String = SCLKeychain.read(kcAccount) ?? ""

        // 2) 迁移旧 UserDefaults 数据到 Keychain
        if udid.isEmpty {
            let old = UserDefaults.standard.string(forKey: uddKey) ?? ""
            if !old.isEmpty { udid = old }
        }

        // 3) 都没有则生成：优先硬件指纹（跨重装/换签名稳定）→ IDFV → 随机
        if udid.isEmpty {
            let hw = SCLHardware.fingerprint()
            if !hw.isEmpty {
                // 用硬件指纹做确定性 ID，Keychain 丢失后仍能重建同一个值
                udid = SCLSHA256.hash(Data(("scl:" + hw).utf8)).prefix(16)
                    .map { String(format: "%02x", $0) }.joined()
            } else if !idfv.isEmpty {
                udid = idfv
            } else {
                udid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            }
        }

        // 4) 同时写入 Keychain + UserDefaults，后续稳定读取
        SCLKeychain.save(kcAccount, udid)
        UserDefaults.standard.set(udid, forKey: uddKey)

        return SCLDeviceInfo(udid: udid,
                             appId: appId,
                             bundleId: bundleId,
                             appVersion: version,
                             build: Int(buildString) ?? 0,
                             model: model,
                             osVersion: os,
                             vendorId: idfv)
    }

    /// 上报表单用的查询参数
    public var queryItems: [String: String] {
        return [
            "udid": udid,
            "model": model,
            "os": osVersion,
            "ver": appVersion,
            "build": String(build)
        ]
    }
}
