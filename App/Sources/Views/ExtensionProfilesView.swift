import SwiftUI

struct ExtensionProfilesView: View {
    @Bindable var model: InstallerModel

    var body: some View {
        if let extensions = model.ipa?.extensions, !extensions.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("Extension 描述檔").font(.headline)
                Text("可由上方按鈕自動申請／配對，或為每個 Extension 手動指定描述檔。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(extensions) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.name).font(.callout).bold()
                        Text(item.bundleID).font(.caption.monospaced()).textSelection(.enabled)
                        HStack(alignment: .top, spacing: 12) {
                            if let summary = model.extensionProfileSummaries[item.bundleID] {
                                let days = max(0, summary.remainingDays())
                                Text("\(summary.name)（\(summary.isExpired() ? "已過期" : "剩餘約 \(days) 天")）")
                                    .font(.caption)
                                    .foregroundStyle(summary.isExpired() ? Color.red : Color.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(summary.url.path)
                            } else {
                                Text(model.extensionProfiles[item.bundleID]?.lastPathComponent ?? "使用主描述檔（須符合許可）")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 6) {
                                HStack(spacing: 6) {
                                    Button("選擇 \(item.name) 描述檔") { model.chooseExtensionProfile(item.bundleID) }
                                    if model.extensionProfiles[item.bundleID] != nil {
                                        Button("清除", systemImage: "xmark.circle") { model.clearExtensionProfile(item.bundleID) }
                                    }
                                }
                                if let extURL = model.extensionProfiles[item.bundleID] {
                                    Button("在 Finder 顯示", systemImage: "arrow.up.forward.square") {
                                        model.revealExtensionProfile(item.bundleID)
                                    }
                                    .help("在 Finder 中顯示：\(extURL.path)")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
