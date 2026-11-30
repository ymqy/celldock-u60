import Combine
import SwiftUI

/// Settings card for the wireless ZTE U60 Pro (`zte-agent`) communication module.
struct U60SettingsSection: View {
    @ObservedObject var appState: AppState

    private var store: U60ConfigStore { appState.u60ConfigStore }

    private var snapshot: ModemSnapshot { appState.u60ModemSnapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(L10n.tr("启用 ZTE U60 Pro 无线通信接入"), isOn: Binding(
                get: { store.config.isEnabled },
                set: { store.setEnabled($0) }
            ))

            Picker(L10n.tr("端点模式"), selection: Binding(
                get: { store.config.endpointMode },
                set: { mode in
                    var updated = store.config
                    updated.endpointMode = mode
                    store.updateConfig(updated)
                }
            )) {
                Text(L10n.tr("自动双栈 (推荐)")).tag(U60EndpointMode.autoDualStack)
                Text(L10n.tr("IPv6 [fd00:60::1]:9090")).tag(U60EndpointMode.ipv6Default)
                Text(L10n.tr("IPv4 192.168.0.1:9090")).tag(U60EndpointMode.ipv4Default)
                Text(L10n.tr("自定义 URL")).tag(U60EndpointMode.custom)
            }

            if store.config.endpointMode == .custom {
                TextField(L10n.tr("自定义 URL"), text: Binding(
                    get: { store.config.customBaseURL },
                    set: { value in
                        var updated = store.config
                        updated.customBaseURL = value
                        store.updateConfig(updated)
                    }
                ))
                .textFieldStyle(.roundedBorder)
            }

            SecureField(L10n.tr("管理员密码"), text: Binding(
                get: { passwordDraft },
                set: { passwordDraft = $0 }
            ))
            .textFieldStyle(.roundedBorder)

            HStack(spacing: 10) {
                Button(L10n.tr("保存到钥匙串")) {
                    store.setPassword(passwordDraft)
                    passwordDraft = ""
                    if store.config.isEnabled && store.hasPassword {
                        appState.testU60Connection()
                    }
                }
                .adaptiveGlassButton()
                Text(store.hasPassword ? L10n.tr("已保存密码") : L10n.tr("未设置密码"))
                    .font(.caption)
                    .foregroundStyle(store.hasPassword ? .green : .secondary)
            }

            Divider()

            // Connection status summary.
            VStack(alignment: .leading, spacing: 6) {
                statusRow(L10n.tr("连接状态"), connectionStateText)
                statusRow(L10n.tr("当前端点"), snapshot.endpointDescription ?? "—")
                statusRow(L10n.tr("运营商"), snapshot.operatorName ?? "—")
                statusRow(L10n.tr("网络制式"), snapshot.accessTechnology ?? appState.u60RadioNetSelect ?? "—")
                statusRow(L10n.tr("VoLTE IMS"), volteText)
                statusRow(L10n.tr("当前通话桥态"), callBridgeText)
            }

            Button(L10n.tr("测试连接并同步")) {
                appState.testU60Connection()
            }
            .adaptiveGlassButton()
            .disabled(!store.config.isEnabled)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("蜂窝制式")).font(.appBodyStrong)
                Picker(L10n.tr("蜂窝制式"), selection: Binding(
                    get: { appState.u60RadioNetSelect ?? "WL_AND_5G" },
                    set: { appState.setU60NetworkMode($0) }
                )) {
                    Text(L10n.tr("WL_AND_5G 5G/4G")).tag("WL_AND_5G")
                    Text(L10n.tr("Only_LTE 仅4G VoLTE")).tag("Only_LTE")
                    Text(L10n.tr("Only_WCDMA 仅3G WCDMA")).tag("Only_WCDMA")
                }
                .pickerStyle(.segmented)
                .disabled(appState.isChangingU60RadioMode)
                Text(L10n.tr("切换制式仅改变路由器蜂窝射频模式，不影响当前 Wi-Fi/有线局域网访问。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @State private var passwordDraft = ""

    private func statusRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).font(.caption).multilineTextAlignment(.trailing)
        }
    }

    private var connectionStateText: String {
        if !store.config.isEnabled { return L10n.tr("未启用") }
        if snapshot.isConnected { return L10n.tr("已连接") }
        if snapshot.state == .connecting { return L10n.tr("连接中") }
        return L10n.tr("未连接")
    }

    private var volteText: String {
        switch snapshot.volteSessionAvailable {
        case .some(true): return L10n.tr("IMS 已注册")
        case .some(false): return L10n.tr("IMS 未注册")
        case .none:
            return snapshot.imsMode == 0 ? L10n.tr("IMS 已关闭") : L10n.tr("未知")
        }
    }

    private var callBridgeText: String {
        let call = appState.moduleCallSnapshots[.u60Wireless] ?? CallSnapshot(moduleID: .u60Wireless)
        let phase: String
        switch call.phase {
        case .idle: phase = L10n.tr("空闲")
        case .incoming: phase = L10n.tr("来电")
        case .dialing: phase = L10n.tr("拨号中")
        case .alerting: phase = L10n.tr("等待接听")
        case .active: phase = L10n.tr("通话中")
        case .ending: phase = L10n.tr("挂断中")
        default: phase = call.phase.rawValue
        }
        let audio = call.audioActive ? L10n.tr("音频已接通") : L10n.tr("音频未接通")
        return "\(phase) · \(audio)"
    }
}
