# SideLoading 開發規範

SideLoading 是 Apple Silicon macOS（14+）上的本機 IPA 重簽與 USB 安裝圖形介面工具（`SideLoading.app`）。這份規範適用於整個專案，供所有 AI 開發代理與貢獻者共用。

## 專案定位與架構邊界

- **`App/`（`SideLoading.app`）是 GUI 前端、Xcode 描述檔輔助與 USB 安裝介面**：重簽與 IPA 基本檢查透過 Swift Package Manager 依賴獨立專案 [ResignIPA](https://github.com/tom19830924/ResignIPA)（`ResignKit`），**不得在 GUI 層重複實作或分叉重簽邏輯**。內附 Python（`App/Sources/Resources/device_backend.py`）只負責 USB 裝置探索與安裝傳輸。
- **重簽核心與 CLI 獨立維護於 `ResignIPA`**：任何核心重簽邏輯、描述檔驗證、權限改寫、暫存鑰匙圈、Mach-O／ZIP 檢查或 `codesign` 流程的修改，應在 `ResignIPA` 專案完成並發佈新版本 tag 後，再於本專案更新 SwiftPM 套件版本。
- **`Tools/` 與 `build_app.sh`**：負責內附 Python 執行環境準備、簽章、Release 建置與產物驗證。

## 開始工作前

- 先讀相關實作與測試，執行 `git status` 檢查工作區，保留使用者尚未提交的變更及根目錄下的本機測試檔。
- 一次處理一個可驗證的行為。發現範圍外的問題時，另列建議，不混入本次變更。
- 只有在使用者明確要求時才執行 `git commit`、`git push`、建立 tag 或發佈。

## Git 分支與合併流程

- 新功能、Bug 修復與重構都在開發分支進行。開始新工作時，以最新的 `main` 為基準建立分支，適合的既有開發分支可繼續使用。
- GitHub 的 `Protect main` Ruleset 保護 `main`，禁止直接 push、強制 push 及刪除分支。所有修改必須透過 Pull Request（PR）合併。
- 推送開發分支後，建立以 `main` 為目標的 PR。由 `tom19830924` 建立且由該帳號觸發測試的同一 Repository 非 Draft PR，會在 GitHub Actions 的 `Python and Swift tests`（[ci.yml](.github/workflows/ci.yml)）通過後由 [auto-merge.yml](.github/workflows/auto-merge.yml) 自動合併並刪除遠端分支；測試失敗時不做任何操作。其他 PR 仍須經使用者授權合併。合併後同步本機 `main`。
- 若本機 `main` 已有尚未推送的提交，先建立開發分支保留這些提交，再依 PR 流程處理。

## 測試驅動開發（TDD）

新增功能與修復 Bug 時，每個行為都依序完成 **Red → Green → Refactor**。

1. **Red｜先寫測試**：修改正式程式碼前，先用測試描述預期行為。修復 Bug 時，先寫能重現問題的回歸測試。執行目標測試，確認失敗原因符合預期；若測試意外通過、沒選到測試，或因編譯／環境失敗，先查明原因。
2. **Green｜最小實作**：只寫足以讓目標測試通過的程式碼，再重跑同一目標測試確認通過。
3. **Refactor｜整理設計**：在測試通過的前提下改善命名、消除重複與職責切分。每次小改後重跑相關測試，完成後執行受影響範圍的完整測試。

**純重構**前先執行完整測試確認基準全數通過。若既有行為缺少覆蓋，先補上特性測試（characterization tests）並在原始實作上驗證通過。重構期間維持外部行為，不刻意製造失敗；若要改變行為，另開一輪 TDD。

## 測試方式

使用 Swift Testing（`App/Tests/`）與 Python `unittest`（`App/Tests/Python/`），驗證可觀察到的行為，涵蓋正常、錯誤與邊界情境。不得刪除、跳過或弱化測試來讓測試通過。

| 測試範圍 | 執行指令 |
| --- | --- |
| Python USB 裝置與內附環境測試 | `App/.build/Runtime/bin/python3 -I -B -m unittest discover -s App/Tests/Python -v` |
| GUI App Swift 測試 | `xcodebuild test -project App/SideLoading.xcodeproj -scheme SideLoading -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/CI ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=-` |
| Release 建置與產物檢查 | `./build_app.sh` |

- 篩選執行時使用實際的 Suite 或測試函式名稱，確認輸出中確實執行了目標測試。

## 程式碼設計

- **GUI 層保持精簡**：`SideLoading.app` 只負責 UI 狀態、檔案挑選、Xcode 本機憑證／描述檔輔助，以及呼叫 `ResignKit`／USB 後端。
- **Swift 6 嚴格並行**：維持 `Sendable` 與 `@MainActor` 邊界清楚；用型別表達有效狀態，避免不必要的強制解包與強制轉型。
- **語言與錯誤顯示**：使用者訊息（GUI 文字、錯誤提示）維持繁體中文且清楚說明可採行的修正方式；系統／Apple 原始錯誤訊息須完整保留呈現；程式碼命名與註解使用英文。
- **版本號管理**：發佈新版本時，更新 `App/Sources/Info.plist` 的 `CFBundleShortVersionString` 與 git tag 一致（`release.yml` 會驗證）。

## 憑證、描述檔與敏感資料安全

- **嚴禁上傳敏感與本機資產**：任何憑證、私鑰、描述檔與 IPA 都不得提交或推送到遠端（包含 `.p12`、`.pfx`、`.mobileprovision`、`.provisionprofile`、`.cer`、`.pem`、`.key`、`.ipa`、`.app`），也不得在程式碼、測試、commit 訊息、PR 說明或文件中寫入真實憑證指紋、私鑰、密碼、裝置 UDID 或個人 Team ID。
- **禁止無差別 `git add`**：準備提交時一律明確指定檔案路徑，不可使用 `git add -A` 或 `git add .`；提交前必須檢查 `git status` 與 `git diff --cached`，確認沒有誤加入未忽略的憑證、描述檔（例如 `.provisionprofile`）或 IPA。
- **測試完全隔離**：
  - 測試只能使用暫存目錄或合成資料。
  - 嚴禁在測試中讀取專案根目錄下的真實 `.p12`、描述檔或 `.ipa`，嚴禁操作實體 iPhone／iPad，也嚴禁修改使用者的系統／登入鑰匙圈或憑證信任設定。
- **密碼與機密不落地**：P12 密碼不得出現在日誌、錯誤訊息、偏好設定或測試輸出中；UI 欄位中的密碼於使用後應立即清除。
- **原檔保護**：永遠不可修改或覆蓋原始 `.ipa`、憑證與描述檔。

## 程式碼變更完成前

- [ ] 新功能或 Bug 修復已依 TDD 驗證目標測試先因預期原因失敗，再通過；純重構已確認前後行為一致。
- [ ] 相關測試與受影響模組的完整測試皆已通過（Python 測試與 GUI Swift 測試）。
- [ ] 已檢查 `git status` 與 `git diff`，確認變更範圍聚焦，且無任何憑證、描述檔、IPA、密碼或本機設定混入。
- [ ] 若影響 App 用法、版本或建置方式，已同步更新 `README.md` 及相關腳本。
- [ ] 向使用者清楚說明修改內容、實際執行的測試指令與結果；若有未執行的檢查、失敗或限制，明確列出原因與影響。
