import SwiftUI

struct SetupGuide: View {
    let model: InstallerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("第一次使用", systemImage: "lock.shield").font(.title2).bold()
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("支援兩種簽署方式：有安裝完整版 Xcode 可用「Xcode 自動模式」一鍵取得憑證與描述檔；未安裝 Xcode 也可使用「手動 P12 模式」純離線重簽。")
                .foregroundStyle(.secondary)
            GuideStep(
                number: "1",
                title: "選取原始 IPA",
                text: "選擇或拖入開發者提供的未加密 IPA。工具會建立工作副本，原始檔保持不變。"
            )
            GuideStep(
                number: "2",
                title: "連接並選取手機",
                text: "使用 USB 連接 iPhone 或 iPad、解鎖，並在 Finder 與手機完成「信任此電腦」。回到 App 按重新整理並選取手機。開發用簽章需在手機開啟「開發者模式」。"
            )
            GuideStep(
                number: "3",
                title: "選擇簽署憑證（Xcode 自動／手動 P12）",
                text: "Xcode 自動模式：先於 Xcode「設定 → Accounts」登入 Apple 帳號，並在「Manage Certificates…」建好一張 Apple Development 憑證，即可直接唯讀使用本機鑰匙圈憑證（免匯出 P12、免輸密碼）。手動模式：選擇含憑證與私鑰的 .p12／.pfx 並輸入密碼（無密碼可留空，密碼不會儲存）。"
            )
            GuideStep(
                number: "4",
                title: "取得描述檔並安裝",
                text: "輸入目標 Bundle ID 後，可按「向 Xcode 申請／更新描述檔」於背景一次申請主 App 與所有 Extension 描述檔並自動配對（絕不安裝空白 App），或改按「從 Xcode 自動配對」／手動選擇 .mobileprovision。若有宣告 App Groups 或額外權限，可直接在畫面下拉配對或勾選略過，最後按「簽署並安裝」。"
            )
            Divider()
            Text("新的 IPA 預設放在來源資料夾，檔名加上 -signed；同名時自動加編號。安裝失敗時，已重簽的 IPA 仍會保留。")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
    }
}
