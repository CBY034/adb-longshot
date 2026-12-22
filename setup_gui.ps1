param(
    [switch]$ShowDevicePage
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { [System.AppDomain]::CurrentDomain.BaseDirectory.TrimEnd("\") }
if (-not $ScriptDir) { $ScriptDir = (Get-Location).Path }
$ConfigPath = Join-Path $ScriptDir "config.json"

$BG      = [System.Drawing.Color]::FromArgb(30, 31, 34)
$PANEL   = [System.Drawing.Color]::FromArgb(40, 42, 46)
$FG      = [System.Drawing.Color]::FromArgb(242, 243, 245)
$SUB     = [System.Drawing.Color]::FromArgb(157, 163, 174)
$ACCENT  = [System.Drawing.Color]::FromArgb(76, 154, 255)
$GREEN   = [System.Drawing.Color]::FromArgb(74, 222, 128)
$GREEN_B = [System.Drawing.Color]::FromArgb(34, 197, 94)
$WARN    = [System.Drawing.Color]::FromArgb(251, 191, 36)

$DefaultSaveDir = Join-Path ([Environment]::GetFolderPath("MyPictures")) "adb截圖"

$Items = @(
    @{ Id = "adb_exe";   Name = "adb.exe";             Group = "adb"; TargetVer = "35.0.2"; Desc = "Android 除錯橋接主程式" }
    @{ Id = "adb_api";   Name = "AdbWinApi.dll";       Group = "adb"; TargetVer = $null;    Desc = "ADB Windows API 函式庫" }
    @{ Id = "adb_usb";   Name = "AdbWinUsbApi.dll";    Group = "adb"; TargetVer = $null;    Desc = "ADB USB 驅動介面函式庫" }
    @{ Id = "python";    Name = "python.exe";          Group = "py";  TargetVer = "3.12.0"; Desc = "Python 3 執行環境" }
    @{ Id = "opencv";    Name = "opencv-python (cv2)"; Group = "pkg"; Pkg = "opencv-python"; Import = "cv2";   TargetVer = "4.10.0"; Desc = "長截圖拼接套件" }
    @{ Id = "numpy";     Name = "numpy";               Group = "pkg"; Pkg = "numpy";         Import = "numpy"; TargetVer = "1.26.0"; Desc = "影像陣列運算套件" }
    @{ Id = "pillow";    Name = "pillow (PIL)";        Group = "pkg"; Pkg = "pillow";        Import = "PIL";   TargetVer = "10.4.0"; Desc = "圖片存檔與圖示套件" }
)

$script:LoadedConnMode = "usb"
$script:LoadedWirelessIp = ""
$script:LoadedWirelessPort = ""
$script:LoadedSelectedSerial = ""
$script:SuppressDeviceComboEvent = $false
$script:IsBusy = $false
$script:LastDevicesSignature = ""
$script:LastDetailSignature = ""
$script:DeviceStateMap = @{}

function Parse-SemVer([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $m = [regex]::Match($raw, '(\d+\.\d+(?:\.\d+)?)')
    if (-not $m.Success) { return $null }
    $parts = $m.Groups[1].Value.Split('.')
    while ($parts.Count -lt 3) { $parts += "0" }
    try { return [version]("$($parts[0]).$($parts[1]).$($parts[2])") } catch { return $null }
}

function Compare-Ver([string]$actual, [string]$target) {
    $a = Parse-SemVer $actual
    $t = Parse-SemVer $target
    if (-not $a -or -not $t) { return 0 }
    if ($a -lt $t) { return -1 }
    if ($a -gt $t) { return 1 }
    return 0
}

function Get-PythonCandidates {
    $list = @()
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { $list += $cmd.Source }
    $list += @(
        (Join-Path $env:USERPROFILE "miniconda3\python.exe"),
        (Join-Path $env:USERPROFILE "anaconda3\python.exe")
    )
    $local = Get-ChildItem "$env:LOCALAPPDATA\Programs\Python\Python3*\python.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending
    if ($local) { $list += $local.FullName }
    return ($list | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique)
}

function Get-PythonInfo {
    foreach ($p in (Get-PythonCandidates)) {
        $ver = & $p -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}')" 2>$null
        if ($LASTEXITCODE -eq 0 -and $ver -match '^3\.') {
            return @{ Path = $p; Version = $ver.Trim() }
        }
    }
    return $null
}

function Get-PythonPath {
    $info = Get-PythonInfo
    if ($info) { return $info.Path }
    return $null
}

function Get-AdbDir {
    if ($txtAdbDir -and -not [string]::IsNullOrWhiteSpace($txtAdbDir.Text)) { return $txtAdbDir.Text.Trim() }
    return $ScriptDir
}

function Get-SaveDir {
    if ($txtSaveDir -and -not [string]::IsNullOrWhiteSpace($txtSaveDir.Text)) { return $txtSaveDir.Text.Trim() }
    return $DefaultSaveDir
}

function Get-SelectedConnMode {
    if ($rbWireless -and $rbWireless.Checked) { return "wireless" }
    return "usb"
}

function Get-WirelessIp {
    if ($txtWirelessIp -and -not [string]::IsNullOrWhiteSpace($txtWirelessIp.Text)) {
        return $txtWirelessIp.Text.Trim()
    }
    return $script:LoadedWirelessIp
}

function Get-WirelessPort {
    if ($txtWirelessPort -and -not [string]::IsNullOrWhiteSpace($txtWirelessPort.Text)) {
        return $txtWirelessPort.Text.Trim()
    }
    return $script:LoadedWirelessPort
}

function Get-WirelessAddr {
    $ip = Get-WirelessIp
    $port = Get-WirelessPort
    if ([string]::IsNullOrWhiteSpace($ip)) { return "" }
    if ([string]::IsNullOrWhiteSpace($port)) { return $ip }
    return "$ip`:$port"
}

function Parse-SerialFromComboText([string]$text) {
    if ([string]::IsNullOrWhiteSpace($text) -or $text.Trim() -eq "無裝置") { return "" }
    $t = $text.Trim()
    $m = [regex]::Match($t, '^(\S+)\s+\(')
    if ($m.Success) { return $m.Groups[1].Value }
    if ($t -match '^(\S+)$') { return $matches[1] }
    return ""
}

function Get-SelectedSerial {
    if ($cmbDevices -and $cmbDevices.SelectedIndex -ge 0 -and $cmbDevices.SelectedIndex -lt $cmbDevices.Items.Count) {
        $s = Parse-SerialFromComboText ([string]$cmbDevices.Items[$cmbDevices.SelectedIndex])
        if ($s) { return $s }
    }
    return $script:LoadedSelectedSerial
}

function Get-AdbBin {
    $adbDir = Get-AdbDir
    foreach ($d in @($adbDir, $ScriptDir)) {
        $p = Join-Path $d "adb.exe"
        if (Test-Path $p) { return $p }
    }
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Save-Config {
    $mode = if ($rbWireless) { Get-SelectedConnMode } else { $script:LoadedConnMode }
    $ip   = Get-WirelessIp
    $port = Get-WirelessPort
    $addr = Get-WirelessAddr
    $sel  = Get-SelectedSerial
    $cfg = [ordered]@{
        adb_dir         = Get-AdbDir
        save_dir        = Get-SaveDir
        conn_mode       = $mode
        wireless_ip     = $ip
        wireless_port   = $port
        wireless_addr   = $addr
        selected_serial = $sel
    }
    $json = $cfg | ConvertTo-Json
    [System.IO.File]::WriteAllText($ConfigPath, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Load-Config {
    if (-not (Test-Path $ConfigPath)) { return }
    try {
        $cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.adb_dir)         { $txtAdbDir.Text = $cfg.adb_dir }
        if ($cfg.save_dir)        { $txtSaveDir.Text = $cfg.save_dir }
        if ($cfg.conn_mode -in @("usb", "wireless")) { $script:LoadedConnMode = $cfg.conn_mode }
        if ($cfg.wireless_ip)     { $script:LoadedWirelessIp = [string]$cfg.wireless_ip }
        if ($cfg.wireless_port)   { $script:LoadedWirelessPort = [string]$cfg.wireless_port }
        if ($cfg.selected_serial) { $script:LoadedSelectedSerial = [string]$cfg.selected_serial }
        if ((-not $script:LoadedWirelessIp -or -not $script:LoadedWirelessPort) -and $cfg.wireless_addr) {
            $rawAddr = [string]$cfg.wireless_addr
            if ($rawAddr -match "^(.+):(\d+)$") {
                if (-not $script:LoadedWirelessIp)   { $script:LoadedWirelessIp = $matches[1] }
                if (-not $script:LoadedWirelessPort) { $script:LoadedWirelessPort = $matches[2] }
            } elseif (-not $script:LoadedWirelessIp) {
                $script:LoadedWirelessIp = $rawAddr
            }
        }
        if ($rbUsb -and $rbWireless) {
            if ($script:LoadedConnMode -eq "wireless") { $rbWireless.Checked = $true } else { $rbUsb.Checked = $true }
        }
        if ($txtWirelessIp)   { $txtWirelessIp.Text = $script:LoadedWirelessIp }
        if ($txtWirelessPort) { $txtWirelessPort.Text = $script:LoadedWirelessPort }
        Update-ConnModeUI
    } catch {}
}

function Test-ItemState($item) {
    switch ($item.Group) {
        "adb" {
            $adbDir = Get-AdbDir
            $path = $null
            foreach ($d in @($adbDir, $ScriptDir)) {
                $p = Join-Path $d $item.Name
                if (Test-Path $p) { $path = $p; break }
            }
            if (-not $path) {
                $cmd = Get-Command adb -ErrorAction SilentlyContinue
                if ($cmd) {
                    $p = Join-Path (Split-Path -Parent $cmd.Source) $item.Name
                    if (Test-Path $p) { $path = $p }
                }
            }
            if (-not $path) { return @{ State = "missing"; Text = "$($item.Name) — $($item.Desc)" } }
            if ($item.Name -eq "adb.exe" -and $item.TargetVer) {
                $out = & $path version 2>$null
                $verLine = $out | Where-Object { $_ -match '^Version\s+' } | Select-Object -First 1
                $parsed = if ($verLine) { Parse-SemVer $verLine } else { Parse-SemVer ($out -join " ") }
                if ($parsed) {
                    $verStr = "$($parsed.Major).$($parsed.Minor).$($parsed.Build)"
                    $cmp = Compare-Ver $verStr $item.TargetVer
                    if ($cmp -gt 0) { return @{ State = "newer";    Text = "$($item.Name) — 具新版本 $verStr" } }
                    if ($cmp -lt 0) { return @{ State = "outdated"; Text = "$($item.Name) — 需更新（目前 $verStr）" } }
                    return @{ State = "ok"; Text = "$($item.Name) — $($item.Desc) ($verStr)" }
                }
            }
            return @{ State = "ok"; Text = "$($item.Name) — $($item.Desc)" }
        }
        "py" {
            $pyInfo = Get-PythonInfo
            if (-not $pyInfo) { return @{ State = "missing"; Text = "$($item.Name) — $($item.Desc)" } }
            $cmp = Compare-Ver $pyInfo.Version $item.TargetVer
            if ($cmp -gt 0) { return @{ State = "newer";    Text = "$($item.Name) — 具新版本 $($pyInfo.Version)" } }
            if ($cmp -lt 0) { return @{ State = "outdated"; Text = "$($item.Name) — 需更新（目前 $($pyInfo.Version)）" } }
            return @{ State = "ok"; Text = "$($item.Name) — $($item.Desc) ($($pyInfo.Version))" }
        }
        "pkg" {
            $pyInfo = Get-PythonInfo
            if (-not $pyInfo) { return @{ State = "missing"; Text = "$($item.Name) — $($item.Desc)" } }
            $code = "import importlib.metadata as m, $($item.Import); print(m.version('$($item.Pkg)'))"
            $ver = & $pyInfo.Path -c $code 2>$null
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ver)) {
                return @{ State = "missing"; Text = "$($item.Name) — $($item.Desc)" }
            }
            $ver = $ver.Trim()
            $cmp = Compare-Ver $ver $item.TargetVer
            if ($cmp -gt 0) { return @{ State = "newer";    Text = "$($item.Name) — 具新版本 $ver" } }
            if ($cmp -lt 0) { return @{ State = "outdated"; Text = "$($item.Name) — 需更新（目前 $ver）" } }
            return @{ State = "ok"; Text = "$($item.Name) — $($item.Desc) ($ver)" }
        }
    }
    return @{ State = "missing"; Text = "$($item.Name) — $($item.Desc)" }
}

function Invoke-AdbQuiet([string]$adbBin, [string[]]$argsList) {
    $enc = [System.Text.Encoding]::Default
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $adbBin
    $psi.Arguments = ($argsList -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $enc
    $psi.StandardErrorEncoding = $enc
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ([string]::IsNullOrWhiteSpace($out)) { return $err }
    if ([string]::IsNullOrWhiteSpace($err)) { return $out }
    return "$out`r`n$err"
}

function Get-AdbDeviceList([string]$adbBin, [string]$mode) {
    $raw = Invoke-AdbQuiet $adbBin @("devices")
    $list = New-Object System.Collections.ArrayList
    foreach ($line in ($raw -split "(\r\n|\n|\r)")) {
        $t = $line.Trim()
        if (-not $t -or $t -like "List of devices attached*") { continue }
        $m = [regex]::Match($t, '^(\S+)\s+(device|offline|unauthorized|authorizing|recovery|sideload|no permissions\S*)$')
        if (-not $m.Success) { continue }
        $s  = [string]$m.Groups[1].Value.Trim()
        $st = [string]$m.Groups[2].Value.Trim()
        if (-not $s) { continue }
        $isWireless = ($s -match ":")
        if ($mode -eq "usb" -and $isWireless) { continue }
        if ($mode -eq "wireless" -and (-not $isWireless)) { continue }
        [void]$list.Add(@{ Serial = $s; State = $st })
    }
    return $list
}

function Update-ConnModeUI {
    if (-not $rbWireless -or -not $txtWirelessIp -or -not $txtWirelessPort -or -not $btnConnectWireless) { return }
    $isWireless = $rbWireless.Checked
    $txtWirelessIp.Enabled = $isWireless
    $txtWirelessPort.Enabled = $isWireless
    $btnConnectWireless.Enabled = $isWireless
}

function Connect-WirelessAdb {
    $adbBin = Get-AdbBin
    if (-not $adbBin) {
        $devBadge.Text = "未找到 ADB"; $devBadge.ForeColor = $WARN
        $txtDeviceInfo.Text = "找不到 adb.exe，請先確認 ADB 位置。"
        return
    }
    $ip   = Get-WirelessIp
    $port = Get-WirelessPort
    if ([string]::IsNullOrWhiteSpace($ip) -or [string]::IsNullOrWhiteSpace($port)) {
        [System.Windows.Forms.MessageBox]::Show("請分別輸入 IP 位址與連接埠（例如 192.168.0.103 與 39127）。", "提示") | Out-Null
        return
    }
    $addr = "$ip`:$port"
    $script:LoadedSelectedSerial = $addr
    $script:IsBusy = $true
    try {
        $devBadge.Text = "連線中..."; $devBadge.ForeColor = $ACCENT
        [System.Windows.Forms.Application]::DoEvents()
        $out = (Invoke-AdbQuiet $adbBin @("connect", $addr)).Trim()
        Save-Config
        $script:LastDevicesSignature = ""
        $script:LastDetailSignature = ""
        Sync-DeviceList -ForceDetails
        if ($out) {
            $txtDeviceInfo.Text = "adb connect 輸出：$out`r`n`r`n" + $txtDeviceInfo.Text
        }
    } finally {
        $script:IsBusy = $false
    }
}

function Show-DeviceDetails([string]$adbBin, [string]$serial, [string]$state) {
    $mode = Get-SelectedConnMode
    if (-not $serial) {
        $devBadge.Text = "未偵測到裝置"; $devBadge.ForeColor = $WARN
        if ($mode -eq "wireless") {
            $txtDeviceInfo.Text = "模式：無線 ADB（有變更才刷新）`r`n狀態：未連線`r`n請在上方分別輸入 IP 與連接埠後按「連線」。"
        } else {
            $txtDeviceInfo.Text = "模式：USB（有變更才刷新）`r`n狀態：未連線`r`n請確認 USB 傳輸線已接上並開啟「USB 偵錯」。"
        }
        return
    }
    if ($state -ne "device") {
        $devBadge.Text = "未授權"; $devBadge.ForeColor = $WARN
        $txtDeviceInfo.Text = "序號：$serial`r`n狀態：$state`r`n請在手機上勾選「允許 USB 偵錯」後等待自動刷新。"
        return
    }
    $connType = if ($serial -match ":") { "無線 ADB ($serial)" } else { "USB" }
    $brand    = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "getprop", "ro.product.brand")).Trim()
    $model    = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "getprop", "ro.product.model")).Trim()
    $android  = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "getprop", "ro.build.version.release")).Trim()
    $sdk      = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "getprop", "ro.build.version.sdk")).Trim()
    $buildId  = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "getprop", "ro.build.id")).Trim()
    $secPatch = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "getprop", "ro.build.version.security_patch")).Trim()
    $wmSize   = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "wm", "size")).Trim()
    $sizeLine = (($wmSize -split "`r?`n" | Select-Object -Last 1) -replace "^Physical size:\s*", "")
    $wmDens   = (Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "wm", "density")).Trim()
    $densVal  = (($wmDens -split "`r?`n" | Select-Object -Last 1) -replace "^Physical density:\s*", "")
    $batRaw   = Invoke-AdbQuiet $adbBin @("-s", $serial, "shell", "dumpsys", "battery")
    $lvlMatch = [regex]::Match($batRaw, "level:\s*(\d+)")
    $stMatch  = [regex]::Match($batRaw, "status:\s*(\d+)")
    $lvlText  = if ($lvlMatch.Success) { "$($lvlMatch.Groups[1].Value)%" } else { "N/A" }
    $stText   = switch ($stMatch.Groups[1].Value) { "2" { "充電中" } "3" { "放電中" } "4" { "未充電" } "5" { "已充滿" } default { "未知" } }
    $devBadge.Text = "已連線"; $devBadge.ForeColor = $GREEN
    $txtDeviceInfo.Text = @(
        "序號：$serial"
        "連線方式：$connType"
        "廠牌／型號：$brand $model"
        "Android 版本：$android (API $sdk)"
        "系統建構：$buildId"
        "安全修補：$(if ($secPatch) { $secPatch } else { 'N/A' })"
        "螢幕解析度：$sizeLine"
        "螢幕密度：$(if ($densVal) { "$densVal dpi" } else { 'N/A' })"
        "電池狀態：$lvlText（$stText）"
        "輸出資料夾：$(Get-SaveDir)"
    ) -join "`r`n"
}

function Sync-DeviceList([switch]$ForceDetails) {
    if ($script:IsBusy) { return }
    if ($cmbDevices -and $cmbDevices.DroppedDown) { return }
    $adbBin = Get-AdbBin
    if (-not $adbBin) {
        if ($script:LastDetailSignature -ne "NO_ADB") {
            $script:LastDetailSignature = "NO_ADB"
            $devBadge.Text = "未找到 ADB"; $devBadge.ForeColor = $WARN
            $txtDeviceInfo.Text = "找不到 adb.exe，請先確認 ADB 位置。"
        }
        return
    }

    $mode = Get-SelectedConnMode
    $devices = @(Get-AdbDeviceList $adbBin $mode | Where-Object { $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Serial) })
    $sigParts = New-Object System.Collections.Generic.List[string]
    $script:DeviceStateMap = @{}
    foreach ($d in $devices) {
        $s  = [string]$d.Serial
        $st = [string]$d.State
        $script:DeviceStateMap[$s] = $st
        $sigParts.Add("$s`:$st")
    }
    $sig = "$mode|" + ($sigParts -join ",")

    $listChanged = ($sig -ne $script:LastDevicesSignature)
    if ($listChanged) {
        $script:LastDevicesSignature = $sig
        $currentPick = Get-SelectedSerial
        $script:SuppressDeviceComboEvent = $true
        try {
            $cmbDevices.BeginUpdate()
            $cmbDevices.Items.Clear()
            $labels = New-Object System.Collections.ArrayList
            $targetIdx = -1
            for ($i = 0; $i -lt $devices.Count; $i++) {
                $s  = [string]$devices[$i].Serial
                $st = [string]$devices[$i].State
                [void]$labels.Add([string]::Format("{0} ({1})", $s, $st))
                if ($currentPick -and $s -eq $currentPick) { $targetIdx = $i }
            }
            if ($labels.Count -gt 0) {
                [void]$cmbDevices.Items.AddRange($labels.ToArray())
            }
            if ($targetIdx -lt 0 -and $mode -eq "wireless") {
                $addr = Get-WirelessAddr
                for ($i = 0; $i -lt $devices.Count; $i++) {
                    if ($addr -and ([string]$devices[$i].Serial) -eq $addr) { $targetIdx = $i; break }
                }
            }
            if ($targetIdx -lt 0 -and $devices.Count -gt 0) { $targetIdx = 0 }
            if ($targetIdx -ge 0) { $cmbDevices.SelectedIndex = $targetIdx }
        } finally {
            $cmbDevices.EndUpdate()
            $script:SuppressDeviceComboEvent = $false
        }
    }

    if ($devices.Count -eq 0) {
        $emptySig = "$mode|EMPTY"
        if ($ForceDetails -or $script:LastDetailSignature -ne $emptySig) {
            $script:LastDetailSignature = $emptySig
            Show-DeviceDetails $adbBin "" ""
        }
        return
    }

    $chosenSerial = Get-SelectedSerial
    if (-not $script:DeviceStateMap.ContainsKey($chosenSerial)) {
        $chosenSerial = [string]$devices[0].Serial
    }
    $chosenState = [string]$script:DeviceStateMap[$chosenSerial]
    $script:LoadedSelectedSerial = $chosenSerial

    $detailSig = "$mode|$chosenSerial|$chosenState|$(Get-SaveDir)"
    if ($ForceDetails -or $listChanged -or ($detailSig -ne $script:LastDetailSignature) -or [string]::IsNullOrWhiteSpace($txtDeviceInfo.Text)) {
        $script:LastDetailSignature = $detailSig
        Show-DeviceDetails $adbBin $chosenSerial $chosenState
    }
}

function Create-FolderAndDesktopShortcut {
    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $psScript = Join-Path $ScriptDir "setup_gui.ps1"
    $vbsPath = Join-Path $ScriptDir "launch_device_page.vbs"
    $shortcutName = "ADB 長截圖.lnk"
    $folderLnk = Join-Path $ScriptDir $shortcutName
    $desktopLnk = Join-Path ([Environment]::GetFolderPath("Desktop")) $shortcutName
    $iconFile = Join-Path $ScriptDir "app.ico"

    $vbs = 'Set shell = CreateObject("WScript.Shell")' + "`r`n" +
           'shell.Run Chr(34) & "' + $psExe + '" & Chr(34) & " -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File " & Chr(34) & "' + $psScript + '" & Chr(34) & " -ShowDevicePage", 0, False' + "`r`n"
    [System.IO.File]::WriteAllText($vbsPath, $vbs, [System.Text.Encoding]::Default)

    $ws = New-Object -ComObject WScript.Shell
    foreach ($lnkPath in @($folderLnk, $desktopLnk)) {
        if (Test-Path $lnkPath) { Remove-Item $lnkPath -Force -ErrorAction SilentlyContinue }
        $sc = $ws.CreateShortcut($lnkPath)
        $exePath = Join-Path $ScriptDir "ADB長截圖.exe"
        if (Test-Path $exePath) {
            $sc.TargetPath = $exePath
            $sc.Arguments = "-ShowDevicePage"
        } else {
            $sc.TargetPath = "wscript.exe"
            $sc.Arguments = "`"$vbsPath`""
        }
        $sc.WorkingDirectory = $ScriptDir
        $sc.WindowStyle = 7
        if (Test-Path $iconFile) { $sc.IconLocation = $iconFile }
        $sc.Save()
    }
    return $desktopLnk
}

function Start-LongShotApp {
    Save-Config
    $py = Get-PythonPath
    if (-not $py) { [System.Windows.Forms.MessageBox]::Show("找不到 Python 3 執行檔。", "錯誤") | Out-Null; return }
    $pyw = Join-Path (Split-Path -Parent $py) "pythonw.exe"
    if (-not (Test-Path $pyw)) { $pyw = $py }
    $script = Join-Path $ScriptDir "auto_long_universal.pyw"
    if (-not (Test-Path $script)) {
        [System.Windows.Forms.MessageBox]::Show("找不到 auto_long_universal.pyw，請確認與此檔案在同一資料夾。", "錯誤") | Out-Null
        return
    }
    Start-Process -FilePath $pyw -ArgumentList "`"$script`""
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "ADB 長截圖 — 環境偵測與安裝"
$form.Size = New-Object System.Drawing.Size(520, 600)
$form.StartPosition = "CenterScreen"
$form.BackColor = $BG; $form.ForeColor = $FG
$form.FormBorderStyle = "FixedDialog"; $form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 9.5)

$iconFile = Join-Path $ScriptDir "app.ico"
if (Test-Path $iconFile) { $form.Icon = New-Object System.Drawing.Icon($iconFile) }

$page1 = New-Object System.Windows.Forms.Panel
$page1.Location = New-Object System.Drawing.Point(0, 0); $page1.Size = New-Object System.Drawing.Size(506, 562); $page1.BackColor = $BG
$form.Controls.Add($page1)

$title = New-Object System.Windows.Forms.Label
$title.Text = "請確認要安裝／下載的項目"; $title.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 12, [System.Drawing.FontStyle]::Bold)
$title.Location = New-Object System.Drawing.Point(22, 16); $title.Size = New-Object System.Drawing.Size(460, 28)
$page1.Controls.Add($title)

$hint = New-Object System.Windows.Forms.Label
$hint.Text = "缺項或需更新會顯示 ○ 與勾選框；已就緒或具新版本會顯示 ✓"; $hint.ForeColor = $SUB
$hint.Location = New-Object System.Drawing.Point(22, 46); $hint.Size = New-Object System.Drawing.Size(465, 22)
$page1.Controls.Add($hint)

$listPanel = New-Object System.Windows.Forms.Panel
$listPanel.Location = New-Object System.Drawing.Point(22, 76); $listPanel.Size = New-Object System.Drawing.Size(460, 232); $listPanel.BackColor = $PANEL
$page1.Controls.Add($listPanel)

$Checks = @{}; $Labels = @{}; $Marks = @{}; $States = @{}
$SuppressCheckEvents = $false
$y = 12
foreach ($item in $Items) {
    $mark = New-Object System.Windows.Forms.Label
    $mark.Text = "…"; $mark.Location = New-Object System.Drawing.Point(12, ($y + 2)); $mark.Size = New-Object System.Drawing.Size(26, 22)
    $mark.TextAlign = "MiddleCenter"; $mark.ForeColor = $SUB; $mark.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 10, [System.Drawing.FontStyle]::Bold)
    $listPanel.Controls.Add($mark)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = "$($item.Name)  —  $($item.Desc)"; $lbl.Location = New-Object System.Drawing.Point(40, ($y + 3)); $lbl.Size = New-Object System.Drawing.Size(405, 22)
    $lbl.ForeColor = $SUB; $lbl.BackColor = $PANEL
    $listPanel.Controls.Add($lbl)

    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Text = "$($item.Name)  —  $($item.Desc)"; $chk.Location = New-Object System.Drawing.Point(40, $y); $chk.Size = New-Object System.Drawing.Size(405, 24)
    $chk.ForeColor = $FG; $chk.BackColor = $PANEL; $chk.Visible = $false
    $chk.Add_CheckedChanged({ if (-not $SuppressCheckEvents) { Update-ActionButtons } })
    $listPanel.Controls.Add($chk)

    $Marks[$item.Id] = $mark; $Labels[$item.Id] = $lbl; $Checks[$item.Id] = $chk; $States[$item.Id] = "missing"
    $y += 30
}

$lblAdb = New-Object System.Windows.Forms.Label
$lblAdb.Text = "ADB 位置："; $lblAdb.ForeColor = $SUB; $lblAdb.Location = New-Object System.Drawing.Point(22, 322); $lblAdb.Size = New-Object System.Drawing.Size(102, 24)
$page1.Controls.Add($lblAdb)

$txtAdbDir = New-Object System.Windows.Forms.TextBox
$txtAdbDir.Text = $ScriptDir; $txtAdbDir.BackColor = $PANEL; $txtAdbDir.ForeColor = $FG; $txtAdbDir.BorderStyle = "FixedSingle"
$txtAdbDir.Location = New-Object System.Drawing.Point(124, 320); $txtAdbDir.Size = New-Object System.Drawing.Size(276, 26)
$page1.Controls.Add($txtAdbDir)

$btnBrowseAdb = New-Object System.Windows.Forms.Button
$btnBrowseAdb.Text = "瀏覽…"; $btnBrowseAdb.BackColor = $PANEL; $btnBrowseAdb.ForeColor = $FG; $btnBrowseAdb.FlatStyle = "Flat"; $btnBrowseAdb.FlatAppearance.BorderSize = 0
$btnBrowseAdb.Location = New-Object System.Drawing.Point(408, 320); $btnBrowseAdb.Size = New-Object System.Drawing.Size(74, 26)
$btnBrowseAdb.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.SelectedPath = Get-AdbDir
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtAdbDir.Text = $dlg.SelectedPath; Save-Config; Refresh-Detection }
})
$page1.Controls.Add($btnBrowseAdb)

$lblSave = New-Object System.Windows.Forms.Label
$lblSave.Text = "輸出位置："; $lblSave.ForeColor = $SUB; $lblSave.Location = New-Object System.Drawing.Point(22, 356); $lblSave.Size = New-Object System.Drawing.Size(102, 24)
$page1.Controls.Add($lblSave)

$txtSaveDir = New-Object System.Windows.Forms.TextBox
$txtSaveDir.Text = $DefaultSaveDir; $txtSaveDir.BackColor = $PANEL; $txtSaveDir.ForeColor = $FG; $txtSaveDir.BorderStyle = "FixedSingle"
$txtSaveDir.Location = New-Object System.Drawing.Point(124, 354); $txtSaveDir.Size = New-Object System.Drawing.Size(276, 26)
$page1.Controls.Add($txtSaveDir)

$btnBrowseSave = New-Object System.Windows.Forms.Button
$btnBrowseSave.Text = "瀏覽…"; $btnBrowseSave.BackColor = $PANEL; $btnBrowseSave.ForeColor = $FG; $btnBrowseSave.FlatStyle = "Flat"; $btnBrowseSave.FlatAppearance.BorderSize = 0
$btnBrowseSave.Location = New-Object System.Drawing.Point(408, 354); $btnBrowseSave.Size = New-Object System.Drawing.Size(74, 26)
$btnBrowseSave.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.SelectedPath = Get-SaveDir
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $txtSaveDir.Text = $dlg.SelectedPath; Save-Config }
})
$page1.Controls.Add($btnBrowseSave)

$pnlShortcut = New-Object System.Windows.Forms.Panel
$pnlShortcut.BackColor = $PANEL; $pnlShortcut.Location = New-Object System.Drawing.Point(22, 394); $pnlShortcut.Size = New-Object System.Drawing.Size(460, 34)
$page1.Controls.Add($pnlShortcut)

$chkShortcut = New-Object System.Windows.Forms.CheckBox
$chkShortcut.Text = "建立桌面捷徑"; $chkShortcut.Checked = $true; $chkShortcut.ForeColor = $FG; $chkShortcut.BackColor = $PANEL
$chkShortcut.TextAlign = "MiddleLeft"; $chkShortcut.Location = New-Object System.Drawing.Point(12, 0); $chkShortcut.Size = New-Object System.Drawing.Size(436, 34)
$pnlShortcut.Controls.Add($chkShortcut)

$pnlRunApp = New-Object System.Windows.Forms.Panel
$pnlRunApp.BackColor = $PANEL; $pnlRunApp.Location = New-Object System.Drawing.Point(22, 434); $pnlRunApp.Size = New-Object System.Drawing.Size(460, 34)
$page1.Controls.Add($pnlRunApp)

$chkRunApp = New-Object System.Windows.Forms.CheckBox
$chkRunApp.Text = "執行 ADB 長截圖"; $chkRunApp.Checked = $false; $chkRunApp.ForeColor = $FG; $chkRunApp.BackColor = $PANEL
$chkRunApp.TextAlign = "MiddleLeft"; $chkRunApp.Location = New-Object System.Drawing.Point(12, 0); $chkRunApp.Size = New-Object System.Drawing.Size(436, 34)
$pnlRunApp.Controls.Add($chkRunApp)

$status = New-Object System.Windows.Forms.Label
$status.Text = "正在偵測系統環境..."; $status.ForeColor = $SUB; $status.Location = New-Object System.Drawing.Point(22, 478); $status.Size = New-Object System.Drawing.Size(460, 22)
$page1.Controls.Add($status)

$btnInstall = New-Object System.Windows.Forms.Button
$btnInstall.Text = "開始安裝／下載所選項目"; $btnInstall.Location = New-Object System.Drawing.Point(22, 510); $btnInstall.Size = New-Object System.Drawing.Size(215, 36)
$btnInstall.BackColor = $ACCENT; $btnInstall.ForeColor = [System.Drawing.Color]::White; $btnInstall.FlatStyle = "Flat"; $btnInstall.FlatAppearance.BorderSize = 0; $btnInstall.Visible = $false
$page1.Controls.Add($btnInstall)

$btnDone = New-Object System.Windows.Forms.Button
$btnDone.Text = "完成"; $btnDone.Location = New-Object System.Drawing.Point(22, 510); $btnDone.Size = New-Object System.Drawing.Size(215, 36)
$btnDone.BackColor = $GREEN_B; $btnDone.ForeColor = [System.Drawing.Color]::White; $btnDone.FlatStyle = "Flat"; $btnDone.FlatAppearance.BorderSize = 0; $btnDone.Visible = $false
$page1.Controls.Add($btnDone)

$btnClose1 = New-Object System.Windows.Forms.Button
$btnClose1.Text = "關閉"; $btnClose1.Location = New-Object System.Drawing.Point(382, 510); $btnClose1.Size = New-Object System.Drawing.Size(100, 36)
$btnClose1.BackColor = $PANEL; $btnClose1.ForeColor = $FG; $btnClose1.FlatStyle = "Flat"; $btnClose1.FlatAppearance.BorderSize = 0
$btnClose1.Add_Click({ Save-Config; $form.Close() })
$page1.Controls.Add($btnClose1)

$page2 = New-Object System.Windows.Forms.Panel
$page2.Location = New-Object System.Drawing.Point(0, 0); $page2.Size = New-Object System.Drawing.Size(506, 562); $page2.BackColor = $BG; $page2.Visible = $false
$form.Controls.Add($page2)

$p2Title = New-Object System.Windows.Forms.Label
$p2Title.Text = "已連線手機資訊"; $p2Title.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 12, [System.Drawing.FontStyle]::Bold)
$p2Title.Location = New-Object System.Drawing.Point(22, 16); $p2Title.Size = New-Object System.Drawing.Size(300, 28)
$page2.Controls.Add($p2Title)

$devBadge = New-Object System.Windows.Forms.Label
$devBadge.Text = "偵測中..."; $devBadge.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 10, [System.Drawing.FontStyle]::Bold)
$devBadge.TextAlign = "MiddleRight"; $devBadge.Location = New-Object System.Drawing.Point(342, 18); $devBadge.Size = New-Object System.Drawing.Size(140, 26)
$page2.Controls.Add($devBadge)

$pnlConnMode = New-Object System.Windows.Forms.Panel
$pnlConnMode.BackColor = $PANEL; $pnlConnMode.Location = New-Object System.Drawing.Point(22, 52); $pnlConnMode.Size = New-Object System.Drawing.Size(460, 74)
$page2.Controls.Add($pnlConnMode)

$rbUsb = New-Object System.Windows.Forms.RadioButton
$rbUsb.Text = "USB 連線"; $rbUsb.Checked = $true; $rbUsb.ForeColor = $FG; $rbUsb.BackColor = $PANEL
$rbUsb.Location = New-Object System.Drawing.Point(12, 10); $rbUsb.Size = New-Object System.Drawing.Size(110, 24)
$rbUsb.Add_CheckedChanged({
    Update-ConnModeUI
    if ($rbUsb.Checked) {
        $script:LastDevicesSignature = ""
        $script:LastDetailSignature = ""
        Save-Config
        Sync-DeviceList -ForceDetails
    }
})
$pnlConnMode.Controls.Add($rbUsb)

$rbWireless = New-Object System.Windows.Forms.RadioButton
$rbWireless.Text = "無線 ADB"; $rbWireless.ForeColor = $FG; $rbWireless.BackColor = $PANEL
$rbWireless.Location = New-Object System.Drawing.Point(130, 10); $rbWireless.Size = New-Object System.Drawing.Size(110, 24)
$rbWireless.Add_CheckedChanged({
    Update-ConnModeUI
    if ($rbWireless.Checked) {
        $script:LastDevicesSignature = ""
        $script:LastDetailSignature = ""
        Save-Config
        Sync-DeviceList -ForceDetails
    }
})
$pnlConnMode.Controls.Add($rbWireless)

$txtWirelessIp = New-Object System.Windows.Forms.TextBox
$txtWirelessIp.Text = ""; $txtWirelessIp.BackColor = $BG; $txtWirelessIp.ForeColor = $FG
$txtWirelessIp.BorderStyle = "FixedSingle"; $txtWirelessIp.Enabled = $false
$txtWirelessIp.Location = New-Object System.Drawing.Point(12, 40); $txtWirelessIp.Size = New-Object System.Drawing.Size(232, 26)
$pnlConnMode.Controls.Add($txtWirelessIp)

$lblColon = New-Object System.Windows.Forms.Label
$lblColon.Text = ":"; $lblColon.ForeColor = $FG; $lblColon.BackColor = $PANEL; $lblColon.TextAlign = "MiddleCenter"
$lblColon.Location = New-Object System.Drawing.Point(244, 40); $lblColon.Size = New-Object System.Drawing.Size(14, 26)
$pnlConnMode.Controls.Add($lblColon)

$txtWirelessPort = New-Object System.Windows.Forms.TextBox
$txtWirelessPort.Text = ""; $txtWirelessPort.BackColor = $BG; $txtWirelessPort.ForeColor = $FG
$txtWirelessPort.BorderStyle = "FixedSingle"; $txtWirelessPort.Enabled = $false
$txtWirelessPort.Location = New-Object System.Drawing.Point(258, 40); $txtWirelessPort.Size = New-Object System.Drawing.Size(90, 26)
$pnlConnMode.Controls.Add($txtWirelessPort)

$btnConnectWireless = New-Object System.Windows.Forms.Button
$btnConnectWireless.Text = "連線"; $btnConnectWireless.BackColor = $ACCENT; $btnConnectWireless.ForeColor = [System.Drawing.Color]::White
$btnConnectWireless.FlatStyle = "Flat"; $btnConnectWireless.FlatAppearance.BorderSize = 0; $btnConnectWireless.Enabled = $false
$btnConnectWireless.Location = New-Object System.Drawing.Point(358, 40); $btnConnectWireless.Size = New-Object System.Drawing.Size(90, 26)
$btnConnectWireless.Add_Click({ Connect-WirelessAdb })
$pnlConnMode.Controls.Add($btnConnectWireless)

$lblDevPicker = New-Object System.Windows.Forms.Label
$lblDevPicker.Text = "選擇裝置："; $lblDevPicker.ForeColor = $SUB; $lblDevPicker.Location = New-Object System.Drawing.Point(22, 136); $lblDevPicker.Size = New-Object System.Drawing.Size(82, 26)
$page2.Controls.Add($lblDevPicker)

$cmbDevices = New-Object System.Windows.Forms.ComboBox
$cmbDevices.DropDownStyle = "DropDownList"
$cmbDevices.DrawMode = "OwnerDrawFixed"
$cmbDevices.ItemHeight = 24
$cmbDevices.BackColor = $PANEL; $cmbDevices.ForeColor = $FG
$cmbDevices.Location = New-Object System.Drawing.Point(104, 134); $cmbDevices.Size = New-Object System.Drawing.Size(378, 28)
$cmbDevices.Add_DrawItem({
    param($sender, $e)
    if ($e.Index -lt 0 -or $e.Index -ge $sender.Items.Count) { return }
    $isSelected = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -eq [System.Windows.Forms.DrawItemState]::Selected)
    $bgColor = if ($isSelected) { $ACCENT } else { $PANEL }
    $fgColor = if ($isSelected) { [System.Drawing.Color]::White } else { $FG }
    $bgBrush = New-Object System.Drawing.SolidBrush($bgColor)
    $fgBrush = New-Object System.Drawing.SolidBrush($fgColor)
    try {
        $e.Graphics.FillRectangle($bgBrush, $e.Bounds)
        $text = [string]$sender.Items[$e.Index]
        $rect = New-Object System.Drawing.RectangleF(($e.Bounds.X + 8), ($e.Bounds.Y + 3), ($e.Bounds.Width - 16), ($e.Bounds.Height - 4))
        $sf = New-Object System.Drawing.StringFormat
        $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
        $e.Graphics.DrawString($text, $sender.Font, $fgBrush, $rect, $sf)
    } finally {
        $bgBrush.Dispose()
        $fgBrush.Dispose()
    }
})
$cmbDevices.Add_SelectedIndexChanged({
    if ($script:SuppressDeviceComboEvent -or $cmbDevices.SelectedIndex -lt 0) { return }
    $serial = Parse-SerialFromComboText ([string]$cmbDevices.Items[$cmbDevices.SelectedIndex])
    if (-not $serial) { return }
    $script:LoadedSelectedSerial = $serial
    Save-Config
    $script:LastDetailSignature = ""
    Sync-DeviceList -ForceDetails
})
$page2.Controls.Add($cmbDevices)

$txtDeviceInfo = New-Object System.Windows.Forms.TextBox
$txtDeviceInfo.Multiline = $true; $txtDeviceInfo.ReadOnly = $true; $txtDeviceInfo.BackColor = $PANEL; $txtDeviceInfo.ForeColor = $FG
$txtDeviceInfo.BorderStyle = "FixedSingle"; $txtDeviceInfo.Font = New-Object System.Drawing.Font("Microsoft JhengHei UI", 10)
$txtDeviceInfo.Location = New-Object System.Drawing.Point(22, 170); $txtDeviceInfo.Size = New-Object System.Drawing.Size(460, 248)
$page2.Controls.Add($txtDeviceInfo)

$lblAutoRefresh = New-Object System.Windows.Forms.Label
$lblAutoRefresh.Text = "自動監聽：裝置有變更才刷新"; $lblAutoRefresh.ForeColor = $SUB
$lblAutoRefresh.Location = New-Object System.Drawing.Point(22, 430); $lblAutoRefresh.Size = New-Object System.Drawing.Size(300, 24)
$page2.Controls.Add($lblAutoRefresh)

$btnLaunchFromDev = New-Object System.Windows.Forms.Button
$btnLaunchFromDev.Text = "立即開始長截圖"; $btnLaunchFromDev.BackColor = $GREEN_B; $btnLaunchFromDev.ForeColor = [System.Drawing.Color]::White
$btnLaunchFromDev.FlatStyle = "Flat"; $btnLaunchFromDev.FlatAppearance.BorderSize = 0
$btnLaunchFromDev.Location = New-Object System.Drawing.Point(22, 510); $btnLaunchFromDev.Size = New-Object System.Drawing.Size(215, 36)
$btnLaunchFromDev.Add_Click({ Start-LongShotApp; $form.Close() })
$page2.Controls.Add($btnLaunchFromDev)

$btnClose2 = New-Object System.Windows.Forms.Button
$btnClose2.Text = "關閉"; $btnClose2.BackColor = $PANEL; $btnClose2.ForeColor = $FG
$btnClose2.FlatStyle = "Flat"; $btnClose2.FlatAppearance.BorderSize = 0
$btnClose2.Location = New-Object System.Drawing.Point(382, 510); $btnClose2.Size = New-Object System.Drawing.Size(100, 36)
$btnClose2.Add_Click({ Save-Config; $form.Close() })
$page2.Controls.Add($btnClose2)

$tmrAutoRefresh = New-Object System.Windows.Forms.Timer
$tmrAutoRefresh.Interval = 3000
$tmrAutoRefresh.Add_Tick({
    if (-not $form.IsDisposed -and $form.Visible -and $page2.Visible) {
        Sync-DeviceList
    }
})

$form.Add_FormClosing({
    $tmrAutoRefresh.Stop()
    $tmrAutoRefresh.Dispose()
})

$script:TotalMissing = 0; $script:TotalOutdated = 0

function Update-ActionButtons {
    $selectedCount = 0; $selectedOutdated = 0
    foreach ($item in $Items) {
        $chk = $Checks[$item.Id]
        if ($chk.Visible -and $chk.Checked) {
            $selectedCount++
            if ($States[$item.Id] -eq "outdated") { $selectedOutdated++ }
        }
    }
    if ($selectedCount -gt 0) {
        $btnInstall.Text = "開始安裝／更新所選項目"
        $btnInstall.Visible = $true; $btnDone.Visible = $false
        $parts = @()
        if ($script:TotalMissing -gt 0)  { $parts += "$($script:TotalMissing) 個未安裝" }
        if ($script:TotalOutdated -gt 0) { $parts += "$($script:TotalOutdated) 個需更新" }
        $status.Text = "偵測完成：共有 $($parts -join '、')，請確認勾選後開始。"
        $status.ForeColor = $FG
    } else {
        $btnInstall.Visible = $false; $btnDone.Visible = $true
        $status.Text = if (($script:TotalMissing + $script:TotalOutdated) -eq 0) { "偵測完成：所有必要檔案與環境皆已就緒！" } else { "已略過安裝／更新，可直接按「完成」。" }
        $status.ForeColor = if (($script:TotalMissing + $script:TotalOutdated) -eq 0) { $GREEN } else { $SUB }
    }
}

function Refresh-Detection {
    $btnInstall.Visible = $false; $btnDone.Visible = $false
    $missing = 0; $outdated = 0
    $SuppressCheckEvents = $true
    try {
        foreach ($item in $Items) {
            $res = Test-ItemState $item
            $States[$item.Id] = $res.State
            $Labels[$item.Id].Text = $res.Text
            $Checks[$item.Id].Text = $res.Text
            if ($res.State -eq "ok" -or $res.State -eq "newer") {
                $Marks[$item.Id].Text = "✓"; $Marks[$item.Id].ForeColor = $GREEN
                $Checks[$item.Id].Checked = $false; $Checks[$item.Id].Visible = $false
                $Labels[$item.Id].ForeColor = $FG; $Labels[$item.Id].Visible = $true
            } else {
                $Marks[$item.Id].Text = "○"; $Marks[$item.Id].ForeColor = $WARN
                $Labels[$item.Id].Visible = $false; $Checks[$item.Id].Checked = $true; $Checks[$item.Id].Visible = $true
                if ($res.State -eq "outdated") { $outdated++ } else { $missing++ }
            }
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally { $SuppressCheckEvents = $false }
    $script:TotalMissing = $missing; $script:TotalOutdated = $outdated
    Update-ActionButtons
}

$form.Add_Shown({
    $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    $form.ShowInTaskbar = $true
    $form.TopMost = $true
    $form.Activate()
    $form.BringToFront()
    $form.Refresh()
    $form.TopMost = $false
    Load-Config
    if ($ShowDevicePage) {
        $page1.Visible = $false; $page2.Visible = $true
        Sync-DeviceList -ForceDetails
        $tmrAutoRefresh.Start()
    } else {
        [System.Windows.Forms.Application]::DoEvents()
        Refresh-Detection
    }
})

$btnDone.Add_Click({
    Save-Config
    if ($chkShortcut.Checked) { [void](Create-FolderAndDesktopShortcut) }
    if ($chkRunApp.Checked) { Start-LongShotApp }
    $form.Close()
})

$btnInstall.Add_Click({
    $btnInstall.Visible = $false; $btnDone.Visible = $false; $btnClose1.Enabled = $false
    Save-Config
    $adbDir = Get-AdbDir; if (-not (Test-Path $adbDir)) { New-Item -Path $adbDir -ItemType Directory -Force | Out-Null }
    $saveDir = Get-SaveDir; if (-not (Test-Path $saveDir)) { New-Item -Path $saveDir -ItemType Directory -Force | Out-Null }

    $needAdb = ($Checks["adb_exe"].Checked -or $Checks["adb_api"].Checked -or $Checks["adb_usb"].Checked)
    if ($needAdb) {
        $status.Text = "正在下載 platform-tools 至 $adbDir ..."; $status.ForeColor = $FG
        [System.Windows.Forms.Application]::DoEvents()
        try {
            $zip = Join-Path $env:TEMP "platform-tools.zip"
            $extractDir = Join-Path $env:TEMP "platform-tools-extract"
            if (Test-Path $extractDir) { Remove-Item $extractDir -Recurse -Force }
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri "https://dl.google.com/android/repository/platform-tools-latest-windows.zip" -OutFile $zip -UseBasicParsing
            Expand-Archive -Path $zip -DestinationPath $extractDir -Force
            foreach ($f in @("adb.exe", "AdbWinApi.dll", "AdbWinUsbApi.dll")) {
                $src = Join-Path $extractDir "platform-tools\$f"
                if (Test-Path $src) { Copy-Item $src (Join-Path $adbDir $f) -Force }
            }
            Remove-Item $zip, $extractDir -Recurse -Force -ErrorAction SilentlyContinue
        } catch { [System.Windows.Forms.MessageBox]::Show("ADB 下載失敗：`n$($_.Exception.Message)", "錯誤") | Out-Null }
    }

    if ($Checks["python"].Checked) {
        $isUpgrade = ($States["python"] -eq "outdated")
        $status.Text = if ($isUpgrade) { "正在更新 Python 3.12（winget）..." } else { "正在安裝 Python 3.12（winget）..." }
        [System.Windows.Forms.Application]::DoEvents()
        $wingetArgs = if ($isUpgrade) { "upgrade -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements" } else { "install -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements" }
        Start-Process -FilePath "winget" -ArgumentList $wingetArgs -Wait -NoNewWindow
    }

    $py = Get-PythonPath
    $installPkgs = @(); $upgradePkgs = @()
    foreach ($item in $Items | Where-Object { $_.Group -eq "pkg" }) {
        if ($Checks[$item.Id].Checked) {
            if ($States[$item.Id] -eq "outdated") { $upgradePkgs += $item.Pkg } else { $installPkgs += $item.Pkg }
        }
    }
    if ($py) {
        if ($installPkgs.Count -gt 0) {
            $status.Text = "正在安裝 Python 套件：$($installPkgs -join ', ')..."
            [System.Windows.Forms.Application]::DoEvents()
            Start-Process -FilePath $py -ArgumentList "-m pip install $($installPkgs -join ' ')" -Wait -NoNewWindow
        }
        if ($upgradePkgs.Count -gt 0) {
            $status.Text = "正在更新 Python 套件：$($upgradePkgs -join ', ')..."
            [System.Windows.Forms.Application]::DoEvents()
            Start-Process -FilePath $py -ArgumentList "-m pip install --upgrade $($upgradePkgs -join ' ')" -Wait -NoNewWindow
        }
    }

    $status.Text = "正在重新驗證所有檔案..."
    [System.Windows.Forms.Application]::DoEvents()
    Refresh-Detection

    if ($btnDone.Visible) {
        if ($chkShortcut.Checked) { [void](Create-FolderAndDesktopShortcut) }
        if ($chkRunApp.Checked) { Start-LongShotApp }
        $form.Close()
        return
    }
    $btnClose1.Enabled = $true
})

[void]$form.ShowDialog()