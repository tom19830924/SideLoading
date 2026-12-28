# SideLoading

macOS 上的 IPA 重簽與 USB 安裝工具，提供 **SideLoading.app** 圖形介面與 **resign-ipa** 命令列工具。

工具在 Mac 本機完成 IPA 重簽，永遠保留原始檔並產生新的 IPA。App 可接著透過 USB 將重簽後的 IPA 安裝到 iPhone／iPad；命令列工具預設只重簽並輸出檔案。

- **`resign-ipa`（CLI）與 GUI「手動 P12 模式」**：單一執行檔（CLI 不需要額外執行環境），執行時完全不需要安裝 Xcode 或登入 Apple 帳號；使用你自備的 `.p12`／`.pfx` 與 `.mobileprovision` 離線重簽。
- **GUI「Xcode 自動模式」（選用）**：若你的 Mac 已安裝完整版 Xcode、登入 Apple 帳號並透過 Xcode 建好一張 `Apple Development` 憑證，SideLoading.app 可唯讀使用本機登入鑰匙圈的開發者憑證（免匯出 P12、免輸密碼），並在背景呼叫 `xcodebuild` 一次申請／更新主 App 與所有 Extension 的描述檔並自動配對（只建置、絕不安裝空白 App 至手機，也不收集 Apple 帳密）。

支援 **Apple Silicon Mac、macOS 14 或更新版本**。

- **使用 Xcode 自動模式前**（僅一次性準備）：
  1. 安裝完整版 Xcode 並完成首次啟動設定。
  2. 開啟 Xcode「設定 → Accounts」登入 Apple 帳號（免費個人帳號或付費開發者帳號皆可）。
  3. 在該帳號點選「Manage Certificates…」，確認已建立一張 `Apple Development` 憑證。
- **使用手動 P12 模式／CLI 前**：
  - 開發者提供的未加密 `.ipa`。
  - 包含簽署憑證及私鑰的 `.p12`／`.pfx`，以及檔案密碼（若有）。
  - 符合憑證、App ID、必要權限及目標裝置的 `.mobileprovision`。含 Extension 的 IPA 可能需要額外描述檔。

不支援 App Store 加密 IPA、Watch App、App Clip 或含符號連結的 IPA。使用既有描述檔重新簽署不會延長其有效期限；若需續期，請先取得新的描述檔（或透過 Xcode 自動模式更新描述檔）再以相同 Bundle ID 重簽安裝。

## 手動建置 App 與 CLI

### 建置需求

- Apple Silicon Mac、macOS 14+。
- 完整 Xcode 與 Swift 6.0+，並完成 Xcode 首次啟動設定。
- 第一次建置時需要網路：SwiftPM 取得 CLI 的依賴，建置流程下載 App 內附的 Python。

### 專案結構

```
App/     SideLoading.app 的原始碼、測試與內附 Python
CLI/     resign-ipa 的 Swift package（含核心庫 ResignKit）
Tools/   建置、打包與發佈輔助
```

核心重簽邏輯全部集中在 `CLI/`（`ResignKit`），App 直接以 Swift package 依賴它。`App/` 裡的內附 Python 只負責透過 USB 與手機溝通。

### 建置步驟

取得原始碼並進入專案目錄：

```sh
git clone https://github.com/tom19830924/SideLoading.git
cd SideLoading
```

執行：

```sh
./build_app.sh
```

這會以 Release 設定建置 arm64 App 並編譯 CLI 執行檔。第一次執行時會自動下載 App 用於 USB 安裝的內附 Python；之後再執行就會跳過那一步。

只要開發 CLI 的話不需要內附 Python，直接 `swift build --package-path CLI` 即可，或雙擊 `CLI/Package.swift` 用 Xcode 開啟。

### 產物位置

| 產物 | 專案內位置 |
| --- | --- |
| GUI App | `dist/SideLoading.app` |
| CLI 執行檔 | `dist/resign-ipa` |

CLI 的 `resign-ipa` 是單一執行檔，可以單獨搬移或分享。GUI 則需保留完整 `SideLoading.app`。

若要在 Xcode 中開發或除錯，直接開啟 `App/SideLoading.xcodeproj`，選擇 `SideLoading` scheme 與「My Mac」，按 `⌘R`；缺少內附 Python 時建置流程會自行準備。上述固定產物位置由 `./build_app.sh` 產生。

## 使用 App 與 CLI

### App：重簽並安裝到手機

開啟建置完成的 `dist/SideLoading.app`，或在專案根目錄執行：

```sh
open ./dist/SideLoading.app
```

#### 方式一：Xcode 自動模式（推薦，本機有安裝 Xcode）

1. 拖入或選取原始 `.ipa`。
2. 使用 USB 連接 iPhone／iPad、解鎖並在 Finder 與手機完成「信任此電腦」，按「重新整理」選取目標手機（開發用簽章需在手機開啟「開發者模式」）。
3. 步驟 3 選擇「Xcode 自動（鑰匙圈憑證）」，確認已選取對應的 `Apple Development` 憑證與 Team。
4. 步驟 4 輸入目標 **Bundle ID**（例如 `com.yourname.app`）：
   - 若 IPA 宣告了 App Groups 或額外權限（例如免費帳號不支援的「記憶體增額」），可先在畫面下方調整對照或勾選略過。
   - 點選 **「向 Xcode 申請／更新描述檔」**，背景完成後會自動配對主 App 與所有 Extension 描述檔，並顯示到期日與 App Groups 下拉建議；若本機已有未過期描述檔，也可直接按 **「從 Xcode 自動配對」**。
5. 按 **「簽署並安裝」**。完成後可按「在 Finder 顯示重簽 IPA」，並在手機開啟 App 確認功能。

#### 方式二：手動 P12 模式（免 Xcode）

1. 拖入或選取原始 `.ipa`，並透過 USB 連接、選取目標手機。
2. 步驟 3 切到「手動選擇 P12／PFX」，選取 `.p12`／`.pfx` 並輸入密碼（無密碼可留空；密碼不會儲存）。
3. 步驟 4 手動選取主 App 描述檔與各 Extension 描述檔（若本機有 Xcode，也可使用「從 Xcode 自動配對」輔助），必要時在畫面設定 App Groups 對照或勾選略過額外權限。
4. 按 **「簽署並安裝」**。

App 會記住非機密的常用設定（簽署模式、Bundle ID、Team ID、P12 路徑與各 IPA 對應的 App Groups／略過權限），**絕不儲存 P12 密碼或任何 Apple 帳密**。安裝失敗時，已成功重簽的 IPA 會保留，錯誤訊息會顯示檔案位置。

### CLI：重簽並輸出 IPA

在專案根目錄執行：

```sh
./dist/resign-ipa \
  --ipa "/path/to/App.ipa" \
  --p12 "/path/to/signing.p12" \
  --profile "/path/to/App.mobileprovision"
```

`--ipa` 指定原始 IPA，`--p12` 指定憑證與私鑰，`--profile` 指定主 App 描述檔。執行後依提示輸入 P12 密碼，輸入內容不會顯示；無密碼直接按 Enter。這個範例不需要連接手機。

預設在原始 IPA 同一個資料夾產生 `App-signed.ipa`；同名時使用 `App-signed-2.ipa`、`App-signed-3.ipa` 等名稱。可用 `--output "/path/to/output/App-signed.ipa"` 指定其他輸出位置，資料夾必須已存在。

### 常用 CLI 選項

| 選項 | 用途 |
| --- | --- |
| `-v`／`--version` | 顯示 `resign-ipa` 的版號。 |
| `--output PATH`／`-o PATH` | 指定輸出 IPA 路徑。 |
| `--bundle-id ID` | 指定新的主 App Bundle ID，須符合描述檔；預設依描述檔決定。 |
| `--extension-profile ORIGINAL_ID=PATH` | 為 Extension 指定描述檔，以原始 Bundle ID 配對，可重複指定。 |
| `--app-group OLD=NEW` | 指定 App Group 對照，可重複指定。 |
| `--omit-capability NAME` | 略過 `health-records`、`healthkit-background` 或 `increased-memory`，可重複指定。 |
| `--password-env NAME` | 從指定環境變數讀取 P12 密碼，供自動化使用。 |
| `--force` | 允許覆蓋既有輸出；仍禁止覆蓋原始 IPA、憑證與描述檔。 |

查看完整用法：

```sh
./dist/resign-ipa --help
```

## 透過 Homebrew 安裝

先安裝 [Homebrew](https://brew.sh/)，再執行：

```sh
brew install tom19830924/tap/resign-ipa
```

套件名稱與終端機指令都是 **`resign-ipa`**。安裝後可直接從任何資料夾執行：

```sh
resign-ipa --version
resign-ipa --help

resign-ipa \
  --ipa "/path/to/App.ipa" \
  --p12 "/path/to/signing.p12" \
  --profile "/path/to/App.mobileprovision"
```

更新：

```sh
brew update
brew upgrade tom19830924/tap/resign-ipa
```

移除：

```sh
brew uninstall tom19830924/tap/resign-ipa
```

Homebrew 安裝的是 CLI。GUI App 的下載位置為 [GitHub Releases](https://github.com/tom19830924/SideLoading/releases)。

## 授權

本專案採用 [MIT License](LICENSE)。你可以自由使用、修改、散佈及商業使用；散佈原始碼或軟體副本時，需保留原有著作權與授權聲明。軟體依現狀提供，不附帶擔保。

CLI 使用的 Swift 套件為 [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) 與 [swift-argument-parser](https://github.com/apple/swift-argument-parser)，均為 MIT／Apache-2.0 授權。App 內附的 Python 與第三方套件依各自的授權條款發佈；相關授權檔隨執行環境保留。主要上游專案為 [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) 與 [python-build-standalone](https://github.com/astral-sh/python-build-standalone)。
