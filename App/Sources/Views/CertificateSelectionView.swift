import SwiftUI

struct CertificateSelectionView: View {
    @Bindable var model: InstallerModel

    var body: some View {
        SectionCard(
            number: "3",
            title: "選擇簽署憑證",
            subtitle: model.xcodeAvailable
                ? "可使用本機 Xcode 鑰匙圈憑證，或手動提供 P12／PFX。"
                : "提供含憑證與私鑰的 P12／PFX；不需要登入 Apple 帳號。"
        ) {
            if model.xcodeAvailable {
                Picker("簽署方式", selection: Binding(
                    get: { model.signingMode },
                    set: { model.selectSigningMode($0) }
                )) {
                    Text("Xcode 自動（鑰匙圈憑證）").tag(SigningMode.xcodeAutomatic)
                    Text("手動選擇 P12／PFX").tag(SigningMode.manualP12)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("signingModePicker")
            }

            switch model.signingMode {
            case .xcodeAutomatic:
                HStack {
                    Picker("開發者憑證", selection: Binding(
                        get: {
                            model.keychainIdentities.contains { $0.id == model.selectedIdentitySHA1 }
                                ? model.selectedIdentitySHA1
                                : ""
                        },
                        set: { model.selectIdentity($0) }
                    )) {
                        if model.keychainIdentities.isEmpty {
                            Text("本機鑰匙圈尚無有效開發者憑證").tag("")
                        } else {
                            ForEach(model.keychainIdentities) { identity in
                                Text(identity.displayLabel).tag(identity.id)
                            }
                        }
                    }
                    Button("重新整理", systemImage: "arrow.clockwise", action: model.refreshXcodeIdentitiesAction)
                }
                if model.keychainIdentities.isEmpty {
                    Label(
                        "請開啟 Xcode「設定 → Accounts」登入 Apple 帳號並確認已建立 Apple Development 憑證，或改用手動 P12 模式。",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                } else {
                    Text("直接使用本機登入鑰匙圈中的 Apple Development 憑證簽署，無須匯出 P12 或輸入密碼；本工具不會修改你的鑰匙圈。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .manualP12:
                HStack {
                    Label(model.certificateURL?.lastPathComponent ?? "尚未選擇 P12／PFX", systemImage: "key")
                        .lineLimit(1).truncationMode(.middle)
                        .help(model.certificateURL?.path ?? "選擇你提供的簽署憑證")
                    Spacer()
                    Button("選擇憑證", systemImage: "folder", action: model.chooseCertificate)
                        .accessibilityIdentifier("chooseCertificate")
                }
                SecureField("P12 密碼（無密碼可留空）", text: $model.password)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("certificatePassword")
                Text("密碼只用於本次作業，不會儲存。私鑰會放入暫存鑰匙圈供簽署使用，結束後清理。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(model.isBusy)
    }
}
