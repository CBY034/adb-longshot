# ADB 長截圖工具

提供 Windows 圖形介面，可自動偵測並安裝 ADB / Python 環境，支援 USB 與無線 ADB 連線長截圖。

## 下載與使用

1. 前往 **[Releases](https://github.com/CBY034/adb-longshot/releases)** 下載最新版的 `adb-longshot-v1.0.0.zip`。
2. **完整解壓縮**後，開啟 `adb長截圖` 資料夾，雙擊 `ADB長截圖.exe`（若出現 Windows Defender 提醒，點「其他資訊」→「仍要執行」）。
3. 首次開啟會自動檢查環境，安裝缺少的項目後會建立桌面捷徑。
4. 手機端開啟「USB 偵錯」並連接電腦（或改用無線 ADB），即可開始使用。

## 備註

* 執行檔由 `ps2exe` 打包，未附數位簽章，部分防毒軟體可能會出現誤報。
* 請勿在未解壓縮的壓縮檔內直接執行 `.exe`。
