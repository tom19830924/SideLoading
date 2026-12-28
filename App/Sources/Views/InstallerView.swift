import SwiftUI

struct InstallerView: View {
    @Bindable var model: InstallerModel

    var body: some View {
        HStack(spacing: 0) {
            SidebarView(model: model)
                .frame(width: 225)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("把 App 帶到你的 iPhone").font(.title2).bold()
                        Text("支援 Xcode 自動憑證與描述檔，或手動 P12 · 本機重簽 · USB 安裝")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(24)
                Divider()
                ScrollView {
                    VStack(spacing: 16) {
                        IPASelectionView(model: model)
                        DeviceSelectionView(model: model)
                        CertificateSelectionView(model: model)
                        SigningView(model: model)
                        if let error = model.errorMessage {
                            ErrorPanel(message: error)
                        }
                        if let receipt = model.receipt {
                            ReceiptView(receipt: receipt)
                        }
                        if !model.logs.isEmpty {
                            DisclosureGroup("作業紀錄") {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(model.logs.joined(separator: "\n"))
                                        .font(.callout.monospaced()).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    HStack(spacing: 10) {
                                        Button("複製紀錄", systemImage: "doc.on.doc", action: model.copyLogs)
                                        Button("清空作業紀錄", systemImage: "trash", action: model.clearLogs)
                                            .accessibilityIdentifier("clearLogs")
                                    }
                                }.padding(.top, 12)
                            }.padding(.horizontal, 4)
                        }
                    }.padding(24)
                }
                .background(.quaternary.opacity(0.35))
                InstallFooter(model: model)
            }
        }
        .tint(.indigo)
    }
}
