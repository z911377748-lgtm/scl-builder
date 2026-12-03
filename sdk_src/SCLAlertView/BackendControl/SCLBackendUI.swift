//
//  SCLBackendUI.swift
//  SCLAlertView - BackendControl
//
//  弹窗层：一个状态 = 一个方法 = 一个弹窗，功能明确分离。
//    showDisabledOverlay  禁用
//    showForceUpdate      强制升级
//    showGate             收费门禁（只有激活按钮）
//    showNotice           公告 + 后台按钮（正常内容）
//    showKillMessage      终止提示
//    showActivationDialog 激活码输入
//
//  任何时刻最多一个弹窗；closeAll() 统一清理。
//

import Foundation
import UIKit

// MARK: - 样式映射

public extension SCLAlertViewStyle {
    init(_ string: String?) {
        switch (string ?? "").lowercased() {
        case "success", "ok":   self = .success
        case "error", "danger": self = .error
        case "notice":          self = .notice
        case "warning", "warn": self = .warning
        case "edit", "input":   self = .edit
        case "wait", "loading": self = .wait
        case "question":        self = .question
        default:                self = .info
        }
    }
}

// MARK: - 按钮回调

public enum SCLRemoteActionResult {
    case handled
    case needsActivation
    case custom(String)
}

public typealias SCLRemoteActionHandler = (SCLRemoteAction, SCLRemoteConfigManager) -> SCLRemoteActionResult

// MARK: - 弹窗层

open class SCLBackendUI {

    public static let shared = SCLBackendUI()

    /// 业务层可注入：type=custom 的按钮处理
    public var actionHandler: SCLRemoteActionHandler?

    /// 已展示公告记录：按客户隔离，避免不同客户之间互相"已读"
    private var shownKey: String {
        let appId = SCLCustomerConfig.isEmbedded ? SCLCustomerConfig.appID : ""
        let bundle = Bundle.main.bundleIdentifier ?? "unknown"
        let raw = appId.isEmpty ? bundle : appId
        let scope = raw.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
        return "com.sclalertview.\(scope).shown_notice_v5"
    }

    /// 当前唯一弹窗
    private var current: SCLAlertViewResponder?

    public init() {}

    // MARK: 统一展示入口（避免 showTitle 重载歧义）

    @discardableResult
    private func present(_ alert: SCLAlertView,
                         title: String,
                         subTitle: String,
                         style: SCLAlertViewStyle,
                         animation: SCLAnimationStyle,
                         window: UIWindow?) -> SCLAlertViewResponder {
        switch style {
        case .success: return alert.showSuccess(title, subTitle: subTitle, closeButtonTitle: nil,
                                                animationStyle: animation, window: window)
        case .error:   return alert.showError(title, subTitle: subTitle, closeButtonTitle: nil,
                                              animationStyle: animation, window: window)
        case .notice:  return alert.showNotice(title, subTitle: subTitle, closeButtonTitle: nil,
                                               animationStyle: animation, window: window)
        case .warning: return alert.showWarning(title, subTitle: subTitle, closeButtonTitle: nil,
                                                animationStyle: animation, window: window)
        case .edit:    return alert.showEdit(title, subTitle: subTitle, closeButtonTitle: nil,
                                             animationStyle: animation, window: window)
        case .wait:    return alert.showWait(title, subTitle: subTitle, closeButtonTitle: nil,
                                             animationStyle: animation, window: window)
        case .info, .question:
            return alert.showInfo(title, subTitle: subTitle, closeButtonTitle: nil,
                                  animationStyle: animation, window: window)
        }
    }

    /// 当前是否有弹窗在显示
    public var hasVisibleAlert: Bool { current != nil }

    /// 关闭当前所有弹窗（状态机切换时调用）
    public func closeAll() {
        current?.close()
        current = nil
    }

    // MARK: 1. 禁用

    @discardableResult
    public func showDisabledOverlay(config: SCLRemoteConfig,
                                    window: UIWindow? = nil) -> SCLAlertViewResponder? {
        // 参数顺序按 SCLAppearance 声明顺序
        let appearance = SCLAlertView.SCLAppearance(
            showCloseButton: false,
            showCircularIcon: true,
            shouldAutoDismiss: false,
            hideWhenBackgroundViewIsTapped: false,
            disableTapGesture: true,
            buttonsLayout: .vertical
        )
        let alert = SCLAlertView(appearance: appearance)
        let r = present(alert,
                        title: config.disabledTitle ?? "服务已暂停",
                        subTitle: config.disabledMessage ?? "本应用已被管理员禁用，请联系客服。",
                        style: SCLAlertViewStyle.error,
                        animation: SCLAnimationStyle.noAnimation,
                        window: window)
        current = r
        return r
    }

    // MARK: 2. 强制升级

    @discardableResult
    public func showForceUpdate(config: SCLRemoteConfig,
                                window: UIWindow? = nil) -> SCLAlertViewResponder? {
        let appearance = SCLAlertView.SCLAppearance(
            showCloseButton: false,
            shouldAutoDismiss: false,
            hideWhenBackgroundViewIsTapped: false,
            disableTapGesture: true
        )
        let alert = SCLAlertView(appearance: appearance)

        if let urlString = config.forceUpdateURL, let url = URL(string: urlString) {
            alert.addButton("前往更新") {
                if UIApplication.shared.canOpenURL(url) {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            }
        }

        let updateTitle = (config.updateTitle?.isEmpty == false) ? config.updateTitle! : "需要更新"
        let updateMsg = (config.updateMessage?.isEmpty == false) ? config.updateMessage! : "当前版本过低，请升级到最新版本后继续使用。"
        let r = present(alert,
                        title: updateTitle,
                        subTitle: updateMsg,
                        style: SCLAlertViewStyle.warning,
                        animation: SCLAnimationStyle.noAnimation,
                        window: window)
        current = r
        return r
    }

    // MARK: 3. 收费门禁（只有激活，无公告、无业务按钮）

    /// 收费模式且未激活：屏幕上只出现这一个弹窗，内容明确。
    public func showGate(config: SCLRemoteConfig,
                         manager: SCLRemoteConfigManager,
                         window: UIWindow? = nil,
                         onResult: ((Result<SCLActivationResponse, Error>) -> Void)? = nil) {
        let locked = config.licenseBlockClose
        let appearance = SCLAlertView.SCLAppearance(
            showCloseButton: false,
            shouldAutoDismiss: !locked,
            hideWhenBackgroundViewIsTapped: false,
            disableTapGesture: locked,
            buttonsLayout: .vertical
        )
        let alert = SCLAlertView(appearance: appearance)
        let placeholder = (config.activationMessage?.isEmpty == false) ? config.activationMessage! : "请输入激活码"
        let field = alert.addTextField(placeholder)
        field.autocapitalizationType = .allCharacters
        field.autocorrectionType = .no
        field.returnKeyType = .done

        var responder: SCLAlertViewResponder?

        let actBtn = (config.activationButtonTitle?.isEmpty == false) ? config.activationButtonTitle! : "激活"
        alert.addButton(actBtn) {
            let code = field.text ?? ""
            guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                responder?.setSubTitle("激活码不能为空")
                return
            }
            responder?.setSubTitle("正在校验…")
            manager.activate(code: code) { result in
                switch result {
                case .success(let resp) where resp.valid:
                    responder?.setTitle("激活成功")
                    responder?.setSubTitle(self.describe(resp))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        onResult?(result)   // 状态机会关闭本弹窗并进入正常内容
                    }
                case .success(let resp):
                    responder?.setTitle("激活失败")
                    responder?.setSubTitle(resp.message ?? "激活码无效或已过期")
                case .failure(let err):
                    responder?.setTitle("校验失败")
                    responder?.setSubTitle(err.localizedDescription)
                }
                if case .success(let r) = result, !r.valid { onResult?(result) }
            }
        }

        // 不勾"禁止关闭"时给跳过入口
        if !locked {
            alert.addButton("暂不激活") { [weak self] in
                self?.closeAll()
            }
        }

        let gateTitle = (config.activationTitle?.isEmpty == false) ? config.activationTitle! : "需要激活"
        let gateSub = (config.activationMessage?.isEmpty == false) ? config.activationMessage! : "本应用需要激活码才能使用，请在下方输入。"
        responder = present(alert,
                            title: gateTitle,
                            subTitle: gateSub,
                            style: SCLAlertViewStyle.edit,
                            animation: SCLAnimationStyle.topToBottom,
                            window: window)
        current = responder
    }

    // MARK: 4. 公告 + 后台按钮（正常内容，绝不出现激活按钮）

    @discardableResult
    public func showNotice(config: SCLRemoteConfig,
                           manager: SCLRemoteConfigManager,
                           window: UIWindow? = nil,
                           force: Bool = false) -> SCLAlertViewResponder? {
        let ann = config.announcement
        let tier = manager.currentTier
        let visible = config.buttons.filter { $0.visible(for: tier) }

        guard ann != nil || !visible.isEmpty else { return nil }

        // 去重指纹：公告 + 按钮内容
        let fingerprint = noticeFingerprint(ann: ann, buttons: visible)
        if let a = ann, a.showOnce, !force, alreadyShown(fingerprint) {
            return nil
        }
        if let a = ann, a.showOnce { markShown(fingerprint) }

        let appearance = SCLAlertView.SCLAppearance(
            showCloseButton: false,
            hideWhenBackgroundViewIsTapped: false,
            buttonsLayout: .vertical
        )
        let alert = SCLAlertView(appearance: appearance)

        for action in visible {
            alert.addButton(action.title) { [weak self] in
                self?.handle(action: action, manager: manager)
            }
        }

        if let confirm = ann?.confirmTitle, !confirm.isEmpty {
            alert.addButton(confirm) { [weak self] in self?.closeAll() }
        } else {
            alert.addButton("我知道了") { [weak self] in self?.closeAll() }
        }

        let title = ann?.title ?? "提示"
        let body = ann?.body ?? "请选择下方操作"

        let r = present(alert,
                        title: title,
                        subTitle: body,
                        style: SCLAlertViewStyle(ann?.style),
                        animation: SCLAnimationStyle.topToBottom,
                        window: window)
        current = r
        return r
    }

    // MARK: 5. 终止提示

    public func showKillMessage(_ message: String, window: UIWindow? = nil) {
        let alert = SCLAlertView()
        let r = alert.showError("应用已停止",
                                subTitle: message,
                                closeButtonTitle: nil,
                                animationStyle: SCLAnimationStyle.noAnimation,
                                window: window)
        current = r
    }

    // MARK: 6. 独立激活对话框（手动调用，总是可取消）

    public func showActivationDialog(manager: SCLRemoteConfigManager,
                                     window: UIWindow? = nil,
                                     locked: Bool = false,
                                     onResult: ((Result<SCLActivationResponse, Error>) -> Void)? = nil) {
        let appearance = SCLAlertView.SCLAppearance(
            kTitleFont: UIFont.boldSystemFont(ofSize: 19),
            showCloseButton: !locked,
            shouldAutoDismiss: false,
            hideWhenBackgroundViewIsTapped: false,
            disableTapGesture: locked,
            buttonsLayout: .vertical
        )
        let alert = SCLAlertView(appearance: appearance)
        let field = alert.addTextField("请输入激活码")
        field.autocapitalizationType = .allCharacters
        field.autocorrectionType = .no
        field.returnKeyType = .done

        var responder: SCLAlertViewResponder?

        alert.addButton("激活") {
            let code = field.text ?? ""
            guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                responder?.setSubTitle("激活码不能为空")
                return
            }
            responder?.setSubTitle("正在校验…")
            manager.activate(code: code) { result in
                switch result {
                case .success(let resp) where resp.valid:
                    responder?.setTitle("激活成功")
                    responder?.setSubTitle(self.describe(resp))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { responder?.close() }
                case .success(let resp):
                    responder?.setTitle("激活失败")
                    responder?.setSubTitle(resp.message ?? "激活码无效或已过期")
                case .failure(let err):
                    responder?.setTitle("校验失败")
                    responder?.setSubTitle(err.localizedDescription)
                }
                onResult?(result)
            }
        }

        if !locked {
            alert.addButton("取消") { responder?.close() }
        }

        responder = alert.showEdit("激活码",
                                   subTitle: "输入激活码解锁专业版功能。",
                                   closeButtonTitle: nil,
                                   animationStyle: SCLAnimationStyle.topToBottom,
                                   window: window)
    }

    // MARK: 工具

    private func describe(_ resp: SCLActivationResponse) -> String {
        let expire: String
        if let exp = resp.expiresAt, exp > 0 {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .short
            expire = "有效期至 " + f.string(from: Date(timeIntervalSince1970: exp))
        } else {
            expire = "永久有效"
        }
        var text = "等级：\(resp.tier.displayName)\n\(expire)"
        if let msg = resp.message, !msg.isEmpty { text += "\n\(msg)" }
        return text
    }

    private func noticeFingerprint(ann: SCLAnnouncement?, buttons: [SCLRemoteAction]) -> String {
        var parts: [String] = []
        if let a = ann {
            parts = ["a", a.id, a.title, a.body, a.confirmTitle ?? ""]
        } else {
            parts = ["-"]
        }
        for b in buttons {
            parts.append([b.id, b.title, b.type.rawValue].joined(separator: "\u{1}"))
        }
        let raw = parts.joined(separator: "\u{1E}")
        return String(SCLHMAC.sha256(key: "notice", message: raw).prefix(16))
    }

    private func alreadyShown(_ key: String) -> Bool {
        return (UserDefaults.standard.stringArray(forKey: shownKey) ?? []).contains(key)
    }

    private func markShown(_ key: String) {
        var shown = UserDefaults.standard.stringArray(forKey: shownKey) ?? []
        if shown.contains(key) { return }
        shown.append(key)
        if shown.count > 200 { shown = Array(shown.suffix(200)) }
        UserDefaults.standard.set(shown, forKey: shownKey)
    }

    // MARK: 按钮行为（只用于 notice 弹窗）

    public func handle(action: SCLRemoteAction, manager: SCLRemoteConfigManager) {
        if let custom = actionHandler?(action, manager) {
            switch custom {
            case .handled:         return
            case .needsActivation: showActivationDialog(manager: manager); return
            case .custom:          return
            }
        }

        switch action.type {
        case .activateDialog:
            showActivationDialog(manager: manager)

        case .close:
            closeAll()

        case .url, .deepLink:
            guard let value = action.value, let url = URL(string: value) else { return }
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            } else if action.type == .deepLink {
                let tip = SCLAlertView()
                tip.showWarning("提示",
                                subTitle: "无法打开：\(value)",
                                closeButtonTitle: nil,
                                animationStyle: SCLAnimationStyle.topToBottom,
                                window: nil)
            }

        case .custom:
            break
        }
    }
}
