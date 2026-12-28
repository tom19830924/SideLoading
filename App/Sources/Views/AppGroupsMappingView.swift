import SwiftUI

struct AppGroupsMappingView: View {
    @Bindable var model: InstallerModel

    var body: some View {
        if !model.declaredAppGroups.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("App Groups 對照").font(.headline)
                    Spacer()
                    Button("自動填入建議", systemImage: "sparkles", action: model.applySuggestedAppGroups)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Text("此 IPA 宣告了共享群組。可直接從描述檔授權清單選取，或輸入目標名稱供 Xcode 申請描述檔使用。")
                    .font(.caption).foregroundStyle(.secondary)

                ForEach(model.declaredAppGroups, id: \.self) { original in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(original)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        HStack(spacing: 8) {
                            TextField(
                                "輸入目標 App Group（例：group.yourid.shared）",
                                text: binding(for: original)
                            )
                            .textFieldStyle(.roundedBorder)

                            if !model.availableAppGroups.isEmpty {
                                Menu("選取") {
                                    ForEach(model.availableAppGroups, id: \.self) { candidate in
                                        Button(candidate) {
                                            model.appGroupSelection[original] = candidate
                                        }
                                    }
                                }
                                .fixedSize()
                            }
                        }
                    }
                }
            }
            .padding(14)
            .background(.indigo.opacity(0.05), in: .rect(cornerRadius: 8))
        }
    }

    private func binding(for original: String) -> Binding<String> {
        Binding(
            get: { model.appGroupSelection[original] ?? "" },
            set: { model.appGroupSelection[original] = $0 }
        )
    }
}
