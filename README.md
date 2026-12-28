# SideLoading

Apple Silicon macOS（14+）上的 iOS IPA 本機重簽與 USB 安裝工具（**SideLoading.app**）。底層重簽核心以 Swift Package Manager 依賴獨立專案 [ResignIPA](https://github.com/tom19830924/ResignIPA)（`ResignKit`）。

> 若只需要命令列重簽工具（不需圖形介面與 USB 安裝），請直接使用 [ResignIPA](https://github.com/tom19830924/ResignIPA)（`brew install tom19830924/tap/resign-ipa`）。

## 簽署模式與限制

- **Xcode 自動模式（推薦，選用）**：已安裝完整 Xcode、在 Xcode「設定 → Accounts」登入 Apple 帳號並建立 `Apple Development` 憑證後，可唯讀使用登入鑰匙圈憑證，並在背景透過 `xcodebuild` 申請／更新描述檔與自動配對（不收集 Apple 帳密、不安裝空白 App 至手機）。
- **手動 P12 模式（免 Xcode）**：不需要安裝 Xcode 或登入 Apple 帳號，使用自備的 `.p12`／`.pfx` 與 `.mobileprovision` 離線重簽安裝。
- 永遠保留原始 IPA 與憑證，絕不儲存 P12 密碼。不支援 App Store 加密 IPA、Watch App、App Clip 或含符號連結的 IPA；重新簽署不會延長描述檔有效期限。

## 使用方式

### 透過 Homebrew 安裝（推薦）

```sh
brew install --cask tom19830924/tap/sideloading
```

更新與移除：

```sh
brew update && brew upgrade --cask tom19830924/tap/sideloading
brew uninstall --cask tom19830924/tap/sideloading
```

> `SideLoading.app` 為本機 ad-hoc 簽章（未經 Apple 公證），首次開啟若遭 macOS 阻擋，請執行：
> ```sh
> xattr -dr com.apple.quarantine /Applications/SideLoading.app
> ```

也可直接從 [GitHub Releases](https://github.com/tom19830924/SideLoading/releases) 下載，或開啟建置好的 `dist/SideLoading.app`：

1. 拖入或選取原始 `.ipa`，並透過 USB 連接已信任此電腦的 iPhone／iPad（開發簽章需於手機開啟「開發者模式」）。
2. 選擇 **Xcode 自動**（選取本機開發者憑證與 Team，輸入目標 Bundle ID 後點「向 Xcode 申請／更新描述檔」或「從 Xcode 自動配對」），或切換為 **手動 P12**（選取 `.p12`／`.pfx`、輸入密碼與描述檔）。
3. 視需要設定 App Groups 對照或勾選略過不支援的權限，按 **「簽署並安裝」**。

## 手動建置

需求：Apple Silicon Mac、macOS 14+、完整 Xcode（Swift 6.0+）；首次建置需連網下載 `ResignIPA`（SwiftPM）與內附 Python。

```sh
git clone https://github.com/tom19830924/SideLoading.git
cd SideLoading
./build_app.sh
open ./dist/SideLoading.app
```

開發除錯可直接開啟 `App/SideLoading.xcodeproj` 選擇 `SideLoading` scheme 按 `⌘R`。

### 建置腳本說明

| 腳本 | 用途 |
| --- | --- |
| `Tools/prepare_runtime.sh` | 編譯前由 Xcode 自動呼叫，下載獨立 Python 3.12 與 `pymobiledevice3` 到 `App/.build/Runtime` 供 USB 安裝使用（備妥後自動跳過）。 |
| `Tools/sign_runtime.py` | 編譯後由 Xcode 自動呼叫，為包進 `.app` 的 Python `.dylib`／`.so` 設定 `@rpath` 與 ad-hoc 簽章，確保 Apple Silicon 簽章驗證通過。 |
| `build_app.sh` | 本機打包與 GitHub Actions 發版共用的一鍵建置腳本，以 Release 模式建置 `dist/SideLoading.app` 並驗證 `arm64`、必要資源與深層簽章。 |

## 授權

本專案採用 [MIT License](LICENSE)。重簽核心依賴 [ResignIPA](https://github.com/tom19830924/ResignIPA)（MIT 授權）；內附 Python 與 USB 工具主要上游為 [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) 與 [python-build-standalone](https://github.com/astral-sh/python-build-standalone)，相關授權檔隨執行環境保留。
