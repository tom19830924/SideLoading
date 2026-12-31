import SwiftUI

struct SigningView: View {
    @Bindable var model: InstallerModel

    var body: some View {
        SectionCard(
            number: "4",
            title: "選擇描述檔",
            subtitle: model.xcodeAvailable
                ? "可透過 Xcode 自動申請與配對，或手動選擇 mobileprovision。"
                : "使用你提供的 mobileprovision；會檢查憑證、手機與必要權限。"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("目標 Bundle ID（例：com.yourname.app，留空依描述檔決定）", text: $model.bundleIdentifier)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("targetBundleID")

                HStack(spacing: 10) {
                    Button("掃描本機描述檔", systemImage: "doc.text.magnifyingglass", action: model.autoMatchXcodeProfilesAction)
                        .buttonStyle(.bordered)
                        .disabled(model.ipa == nil)
                        .accessibilityIdentifier("autoMatchProfiles")

                    if model.xcodeAvailable {
                        Button("向 Xcode 申請／更新描述檔", systemImage: "arrow.triangle.2.circlepath.circle", action: model.provisionWithXcodeAction)
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canProvisionWithXcode)
                            .accessibilityIdentifier("provisionWithXcode")
                    }
                }

                if model.xcodeAvailable {
                    if let accountSummary = model.provisioningAccountSummary {
                        Label(accountSummary, systemImage: "person.badge.key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("會依上方 Bundle ID、App Groups 與權限設定，在暫存目錄背景呼叫 Xcode 申請／續期主 App 與所有 Extension 描述檔，絕不安裝空白 App 到手機。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            model.mainProfileSummary?.name ?? model.profileURL?.lastPathComponent ?? "尚未選擇主 App 描述檔",
                            systemImage: "doc.badge.gearshape"
                        )
                        .lineLimit(1).truncationMode(.middle)
                        .help(model.profileURL?.path ?? "選擇主 App 的描述檔")

                        if let summary = model.mainProfileSummary {
                            profileExpiryCaption(summary)
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 6) {
                        Button("選擇描述檔", systemImage: "folder", action: model.chooseProfile)
                            .accessibilityIdentifier("chooseMainProfile")

                        Button("在 Finder 顯示", systemImage: "arrow.up.forward.square", action: model.revealMainProfile)
                            .disabled(!model.canRevealMainProfile)
                            .help(model.profileURL.map { "在 Finder 中顯示：\($0.path)" } ?? "在 Finder 中開啟本機描述檔資料夾")
                            .accessibilityIdentifier("revealMainProfile")
                    }
                }

                if model.profileCertificateMismatch {
                    Label("所選描述檔未包含目前憑證，請點選「向 Xcode 申請／更新描述檔」或確認憑證一致。", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            ExtensionProfilesView(model: model)
            AppGroupsMappingView(model: model)
            if !model.capabilityOptions.isEmpty { CapabilityOptionsView(model: model) }

            DisclosureGroup("進階選項") {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Team ID（10 碼，通常會自動從憑證或描述檔帶入）", text: $model.teamID)
                        .textFieldStyle(.roundedBorder)
                    TextField("額外 App Group 對照（每行一筆 group.old=group.new）", text: $model.appGroupMappings, axis: .vertical)
                        .lineLimit(2...5).textFieldStyle(.roundedBorder)
                    Text("主 App 預設使用描述檔的 ID；萬用描述檔則保留原始 ID。更換 ID 會被手機視為另一個 App。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.top, 10)
            }
        }
        .disabled(model.isBusy)
    }

    @ViewBuilder
    private func profileExpiryCaption(_ summary: ProfileSummary) -> some View {
        let days = summary.remainingDays()
        let formatted = summary.expiry.formatted(date: .abbreviated, time: .shortened)
        if summary.isExpired() {
            Label("已過期（\(formatted)）", systemImage: "xmark.octagon.fill")
                .font(.caption)
                .foregroundStyle(.red)
        } else {
            Label("剩餘約 \(max(0, days)) 天 · 到期：\(formatted) · \(summary.url.lastPathComponent)", systemImage: "calendar.badge.clock")
                .font(.caption)
                .foregroundStyle(days <= 1 ? Color.orange : Color.secondary)
        }
    }
}
