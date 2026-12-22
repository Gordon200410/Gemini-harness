# Gemini 對話台 — Windows 本機伺服器
# 只用 Windows 內建的 PowerShell（5.1 以上），不需要安裝任何東西。
# 提供對話台網頁，以及「程式代理」需要的本機功能：讀寫檔案、搜尋、執行指令、選擇資料夾、Godot 模式。
# 只接受本機（localhost）連線，且每個請求都要帶啟動時產生的權杖。
# 每個請求在自己的執行緒處理，所以長時間的指令或 Godot 檢查不會卡住其他功能。
# -Auto：由 Claude 的遙控擴充功能在背景啟動；對話台視窗關閉超過 10 分鐘就自動結束。
param([switch]$Auto)

$ErrorActionPreference = 'Stop'
$Here  = Split-Path -Parent $MyInvocation.MyCommand.Path
$BuiltIn = @(Get-ChildItem function: | ForEach-Object { $_.Name })
# 啟動紀錄：排查「點了沒反應」用
$LogFile = Join-Path $Here '啟動紀錄.txt'
function Log([string]$t) { try { Add-Content -LiteralPath $LogFile -Value ((Get-Date -Format 'MM/dd HH:mm:ss') + '  ' + $t) -Encoding UTF8 } catch { } }
Log ("啟動" + $(if ($Auto) { "（由 Claude 啟動）" }) + "，PowerShell " + $PSVersionTable.PSVersion + "，語言模式 " + $ExecutionContext.SessionState.LanguageMode)
trap { Log ("錯誤：" + $_.Exception.Message + "（第 " + $_.InvocationInfo.ScriptLineNumber + " 行）"); break }
# 拿掉「從網路下載」的標記，避免智慧型應用程式控制擋下 Start.bat 與捷徑
try { Get-ChildItem -LiteralPath $Here -File | Unblock-File -ErrorAction SilentlyContinue } catch { }
$Port  = 8765
$Url   = "http://localhost:$Port/"
$Token = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
$Utf8  = New-Object System.Text.UTF8Encoding($false)
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$Utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$OnWindows = ($PSVersionTable.PSEdition -ne 'Core') -or $IsWindows
$Shell = if ($OnWindows) { 'powershell.exe' } else { 'pwsh' }
$Skip  = @('.godot', 'node_modules', '.git', '.svn', '.hg', '__pycache__', '.venv', 'venv', '.next', 'dist', 'build', '.idea', '.vs')
$Bg    = [hashtable]::Synchronized(@{})
# 各執行緒共用的狀態
$State = [hashtable]::Synchronized(@{ Seq = 0; Tasks = [hashtable]::Synchronized(@{}); Info = $null; PageAt = [datetime]::MinValue; OpenAt = [datetime]::MinValue; Seen = [datetime]::UtcNow; GodotRunId = ''; GodotVer = [hashtable]::Synchronized(@{}); ImportSig = [hashtable]::Synchronized(@{}); MinUntil = [datetime]::MinValue; MinSkip = @(); Restore = $false })

# 找出對話台的 Edge 視窗（用 Windows 內建的 UI Automation）
function UI-Windows {
  Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
  $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ClassNameProperty, 'Chrome_WidgetWin_1')
  foreach ($w in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)) {
    try {
      $c = $w.Current
      if ($c.Name -notmatch 'Gemini 對話台' -or $c.Name -match 'Edge$') { continue }   # 一般瀏覽器分頁的標題以 Edge 結尾，不要動它
      if ((Get-Process -Id $c.ProcessId).ProcessName -ne 'msedge') { continue }
      $w
    } catch { }
  }
}
function Set-UIState($w, [string]$to) {
  $w.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState([System.Windows.Automation.WindowVisualState]$to)
}
# 主迴圈定時呼叫：Claude 開的視窗連上後縮到最小；需要使用者按允許時再叫出來
function Tidy-UI {
  if (-not $OnWindows) { return }
  $now = [datetime]::UtcNow
  try {
    if ($State.Restore) {
      $State.Restore = $false; $State.MinUntil = [datetime]::MinValue
      foreach ($w in @(UI-Windows)) { Set-UIState $w 'Normal' }
    } elseif ($State.MinUntil -gt $now -and $State.PageAt -gt $State.OpenAt) {
      if ($State.Info -and -not $State.Info.has_key) { $State.MinUntil = [datetime]::MinValue; return }   # 還沒填金鑰：留在畫面上
      foreach ($w in @(UI-Windows)) {
        if ($State.MinSkip -contains $w.Current.NativeWindowHandle) { continue }
        Set-UIState $w 'Minimized'; $State.MinUntil = [datetime]::MinValue; Log '已把對話台視窗縮到最小'
      }
    }
  } catch { $State.MinUntil = [datetime]::MinValue; Log ('無法調整對話台視窗：' + $_.Exception.Message) }
}

# $min：由 Claude 開啟時用，視窗連上後自動縮到最小（原本就開著的視窗不動）
function Open-UI([bool]$min) {
  if ($min -and $OnWindows) {
    try { $State.MinSkip = @(UI-Windows | ForEach-Object { $_.Current.NativeWindowHandle }); $State.MinUntil = [datetime]::UtcNow.AddSeconds(40) } catch { Log ('無法自動縮小：' + $_.Exception.Message) }
  }
  $State.OpenAt = [datetime]::UtcNow
  $edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") |
    Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
  # 用 Edge 的「應用程式模式」開成獨立視窗；沒有 Edge 就用預設瀏覽器
  if ($edge) { Start-Process $edge -ArgumentList "--app=$Url" } else { Start-Process $Url }
}

# 已經在執行的話，直接開視窗就好
try {
  $r = Invoke-WebRequest -UseBasicParsing -Uri ($Url + 'api/hello') -TimeoutSec 2
  if ($r.StatusCode -eq 200) { Log '伺服器已在執行，只開啟視窗'; Open-UI; exit }
} catch { }

$Listener = New-Object System.Net.HttpListener
$Listener.Prefixes.Add($Url)
try { $Listener.Start() } catch {
  Log ('無法啟動伺服器：' + $_.Exception.Message)
  Write-Host "無法使用連接埠 $Port：$($_.Exception.Message)" -ForegroundColor Red
  Write-Host '可能有其他程式正在使用它。關掉其他「Gemini 對話台」視窗後再試一次。'
  if (-not $Auto) { Read-Host '按 Enter 結束' }
  exit 1
}

function Send($ctx, [int]$code, $obj, [string]$type) {
  $res = $ctx.Response
  if ($obj -is [string]) { $body = $obj } else { $body = ConvertTo-Json -InputObject $obj -Depth 8 -Compress }
  $bytes = $Utf8.GetBytes($body)
  if (-not ($Live -and $Live.started)) {
    if (-not $type) { $type = 'application/json; charset=utf-8' }
    $res.StatusCode = $code
    $res.ContentType = $type
    $res.Headers['Cache-Control'] = 'no-store'
    $res.ContentLength64 = $bytes.Length
  }
  $res.OutputStream.Write($bytes, 0, $bytes.Length)
  $res.OutputStream.Close()
}

# 長時間的工作每 2 秒送一個空白給瀏覽器：避免連線逾時，也能發現使用者按了停止（連線斷掉時寫入會失敗）
function Beat {
  if (-not $Live) { return }
  $now = [datetime]::UtcNow
  if (($now - $Live.at).TotalSeconds -lt 2) { return }
  $Live.at = $now
  $res = $Live.ctx.Response
  if (-not $Live.started) {
    $res.StatusCode = 200
    $res.ContentType = 'application/json; charset=utf-8'
    $res.Headers['Cache-Control'] = 'no-store'
    $res.SendChunked = $true
    $Live.started = $true
  }
  $res.OutputStream.Write([byte[]](32), 0, 1)
  $res.OutputStream.Flush()
}

# 結束程式與它開啟的所有子程式
function Kill-Tree($p) {
  $ErrorActionPreference = 'Continue'
  try { if ($OnWindows) { & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null } else { $p.Kill($true) } } catch { }
}

# 等程式結束；逾時回傳 $true，使用者停止時結束程式並丟出錯誤
function Wait-Proc($p, [int]$timeout) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while (-not $p.WaitForExit(200)) {
    if ($sw.Elapsed.TotalSeconds -gt $timeout) { Kill-Tree $p; $p.WaitForExit(5000) | Out-Null; return $true }
    try { Beat } catch { Kill-Tree $p; throw '已停止。' }
  }
  return $false
}

# 把相對路徑解析到工作資料夾裡；超出工作資料夾就拒絕
function Resolve-In([string]$root, [string]$p) {
  if (-not $root) { throw '尚未選擇工作資料夾。' }
  $rootFull = [IO.Path]::GetFullPath($root).TrimEnd('\', '/')
  if (-not [IO.Directory]::Exists($rootFull)) { throw "工作資料夾不存在：$rootFull" }
  if (-not $p) { $p = '.' }
  if ([IO.Path]::IsPathRooted($p)) { $full = [IO.Path]::GetFullPath($p) }
  else { $full = [IO.Path]::GetFullPath([IO.Path]::Combine($rootFull, $p)) }
  $full = $full.TrimEnd('\', '/')
  $sep = [string][IO.Path]::DirectorySeparatorChar
  $inside = $full.Equals($rootFull, [StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($rootFull + $sep, [StringComparison]::OrdinalIgnoreCase)
  if (-not $inside) { throw "路徑超出工作資料夾：$p" }
  return $full
}
function Rel([string]$root, [string]$full) {
  $rootFull = [IO.Path]::GetFullPath($root).TrimEnd('\', '/')
  if ($full.Length -le $rootFull.Length) { return '.' }
  return $full.Substring($rootFull.Length + 1).Replace('\', '/')
}

# 逐層走訪資料夾（略過 .godot、node_modules、.git 等），最多 $max 項。$junk = $true 時也略過 Godot 自動產生的 *.import 與 *.uid
function Walk([string]$dir, [bool]$filesOnly, [int]$max, [bool]$junk, $skipDirs) {
  if ($null -eq $skipDirs) { $skipDirs = $Skip }
  $out = New-Object System.Collections.Generic.List[object]
  $queue = New-Object System.Collections.Generic.Queue[string]
  $queue.Enqueue($dir)
  $truncated = $false
  while ($queue.Count -gt 0 -and -not $truncated) {
    $di = New-Object System.IO.DirectoryInfo($queue.Dequeue())
    try { $dirs = $di.GetDirectories(); $files = $di.GetFiles() } catch { continue }
    foreach ($it in $dirs) {
      if ($skipDirs -contains $it.Name) { continue }
      $queue.Enqueue($it.FullName)
      if (-not $filesOnly) { $out.Add($it); if ($out.Count -ge $max) { $truncated = $true; break } }
    }
    if ($truncated) { break }
    foreach ($it in $files) {
      if ($junk -and ($it.Extension -eq '.import' -or $it.Extension -eq '.uid')) { continue }
      $out.Add($it)
      if ($out.Count -ge $max) { $truncated = $true; break }
    }
  }
  return @{ items = $out; truncated = $truncated }
}

# 讀文字檔並記住原本的編碼，存回去時才不會把 BOM 弄丟或把 Big5 檔案變成亂碼
function Read-File([string]$path) {
  if ((New-Object System.IO.FileInfo($path)).Length -gt 3000000) { throw '檔案太大（超過 3 MB），請改用 search 找需要的部分。' }
  $bytes = [IO.File]::ReadAllBytes($path)
  $n = $bytes.Length
  if ($n -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { return @{ text = $Utf8.GetString($bytes, 3, $n - 3); enc = $Utf8Bom } }
  if ($n -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { return @{ text = [Text.Encoding]::Unicode.GetString($bytes, 2, $n - 2); enc = [Text.Encoding]::Unicode } }
  if ([Array]::IndexOf($bytes, [byte]0, 0, [Math]::Min($n, 8000)) -ge 0) { throw '這看起來是二進位檔，無法以文字讀取。' }
  try { return @{ text = $Utf8Strict.GetString($bytes); enc = $Utf8 } }
  catch { return @{ text = [Text.Encoding]::Default.GetString($bytes); enc = [Text.Encoding]::Default } }
}
function Read-Text([string]$path) { return (Read-File $path).text }
function Write-File([string]$path, [string]$text, $enc) {
  # 舊編碼存不下新內容時（例如 Big5 檔加了特殊字元）改存 UTF-8
  if (-not [string]::Equals($enc.GetString($enc.GetBytes($text)), $text, [StringComparison]::Ordinal)) { $enc = $Utf8 }
  [IO.File]::WriteAllText($path, $text, $enc)
}

function New-Id {
  [Threading.Monitor]::Enter($State.SyncRoot)
  try { $State.Seq = $State.Seq + 1; return [string]$State.Seq } finally { [Threading.Monitor]::Exit($State.SyncRoot) }
}

# 指令太長會超過 Windows 命令列的長度上限，改寫成暫存的 .ps1 執行
function Shell-Args([string]$script) {
  $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
  if ($enc.Length -lt 30000) { return "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc" }
  $f = Join-Path ([IO.Path]::GetTempPath()) ('gemini-harness-cmd-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
  [IO.File]::WriteAllText($f, $script, $Utf8Bom)
  return "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$f`""
}

function Run-Command($b) {
  $root = Resolve-In $b.root '.'
  $cwd = Resolve-In $b.root $b.cwd
  $prefix = '[Console]::OutputEncoding=[Text.Encoding]::UTF8; $OutputEncoding=[Text.Encoding]::UTF8; $ProgressPreference=''SilentlyContinue''' + "`n"
  if ($b.background) {
    $id = New-Id
    $log = Join-Path ([IO.Path]::GetTempPath()) ("gemini-harness-bg-" + $id + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
    $script = $prefix + "& { " + $b.command + " } *>&1 | Out-File -FilePath '" + $log.Replace("'", "''") + "' -Encoding utf8"
    $p = Start-Process -FilePath $Shell -ArgumentList (Shell-Args $script) -WorkingDirectory $cwd -WindowStyle Hidden -PassThru
    $Bg[$id] = @{ proc = $p; log = $log }
    return @{ id = $id }
  }
  $timeout = 120
  if ($b.timeout_sec) { $timeout = [Math]::Min(600, [Math]::Max(5, [int]$b.timeout_sec)) }
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Shell
  $psi.Arguments = Shell-Args ($prefix + $b.command)
  $psi.WorkingDirectory = $cwd
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true
  $psi.StandardOutputEncoding = $Utf8
  $psi.StandardErrorEncoding = $Utf8
  $p = [System.Diagnostics.Process]::Start($psi)
  $p.StandardInput.Close()
  $o = $p.StandardOutput.ReadToEndAsync()
  $e = $p.StandardError.ReadToEndAsync()
  $timedOut = Wait-Proc $p $timeout
  $stdout = ''; $stderr = ''
  if ($o.Wait(5000)) { $stdout = $o.Result }
  if ($e.Wait(5000)) { $stderr = $e.Result }
  $code = -1; if ($p.HasExited) { $code = $p.ExitCode }
  # 把 PowerShell 錯誤訊息裡的 CLIXML 雜訊清掉
  if ($stderr.StartsWith('#< CLIXML')) { $stderr = ([regex]::Matches($stderr, '<S S="Error">(.*?)</S>') | ForEach-Object { [Net.WebUtility]::HtmlDecode($_.Groups[1].Value.Replace('_x000D__x000A_', "`n").Replace('_x001B_', '')) }) -join '' }
  return @{ stdout = $stdout; stderr = $stderr; exit_code = $code; timed_out = $timedOut }
}

# ===== Godot 模式 =====
# 給模型用的 Godot 工具：偵測執行檔、檢查專案錯誤、執行遊戲。只支援 Godot 4。

# 用來一次載入專案裡所有 .gd 與 .tscn 的檢查腳本（放在暫存資料夾，不會寫進專案）
# 要寫在 _initialize 而不是 _init：_init 執行時專案的自動載入（autoload）還沒註冊，會把正常的腳本誤判成錯誤
$GodotChecker = @'
extends SceneTree

func _initialize() -> void:
	var files: Array[String] = []
	_walk("res://", files)
	var bad := 0
	for f in files:
		var r = ResourceLoader.load(f, "", ResourceLoader.CACHE_MODE_IGNORE)
		if r == null:
			bad += 1
			print("GH_FAIL ", f)
		elif r is Script and not r.can_instantiate():
			bad += 1
			print("GH_FAIL ", f)
	print("GH_DONE ", files.size(), " ", bad)
	quit(1 if bad > 0 else 0)

func _walk(dir: String, out: Array[String]) -> void:
	var d := DirAccess.open(dir)
	if d == null:
		return
	d.list_dir_begin()
	var n := d.get_next()
	while n != "":
		var p := dir.path_join(n)
		if d.current_is_dir():
			if not n.begins_with(".") and n != "addons":
				_walk(p, out)
		elif n.ends_with(".gd") or n.ends_with(".tscn"):
			out.append(p)
		n = d.get_next()
	d.list_dir_end()
'@

function Q([string]$s) { return '"' + $s.Replace('"', '\"') + '"' }

# 直接執行 Godot（不經過 PowerShell），回傳輸出；逾時就結束整個程序樹
function Run-Exe([string]$exe, [string[]]$argv, [string]$cwd, [int]$timeout) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $exe
  $psi.Arguments = ($argv | ForEach-Object { Q $_ }) -join ' '
  $psi.WorkingDirectory = $cwd
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true
  $psi.StandardOutputEncoding = $Utf8
  $psi.StandardErrorEncoding = $Utf8
  $p = [System.Diagnostics.Process]::Start($psi)
  $p.StandardInput.Close()
  $o = $p.StandardOutput.ReadToEndAsync()
  $e = $p.StandardError.ReadToEndAsync()
  $timedOut = Wait-Proc $p $timeout
  $out = ''
  if ($o.Wait(5000)) { $out += $o.Result }
  if ($e.Wait(5000)) { if ($e.Result) { $out += "`n" + $e.Result } }
  $code = -1; if ($p.HasExited) { $code = $p.ExitCode }
  $out = [regex]::Replace($out, "\x1b\[[0-9;]*[A-Za-z]", '')
  return @{ output = $out; exit_code = $code; timed_out = $timedOut }
}

function Godot-Version([string]$exe) {
  # 同一個執行檔只問一次版本
  $key = $exe.ToLowerInvariant() + '|' + [IO.File]::GetLastWriteTimeUtc($exe).Ticks
  if ($State.GodotVer[$key]) { return $State.GodotVer[$key] }
  try {
    $r = Run-Exe $exe @('--headless', '--version') ([IO.Path]::GetDirectoryName($exe)) 15
    $m = [regex]::Match($r.output, '(\d+)\.(\d+)(\.\d+)?\.[A-Za-z0-9_.\-]+')
    if ($m.Success) { $State.GodotVer[$key] = $m.Value; return $m.Value }
  } catch { if ("$_" -match '已停止') { throw } }
  return ''
}

function Godot-Exe([string]$exe) {
  if (-not $exe) { throw '還沒設定 Godot 執行檔。請到「設定」→「Godot 執行檔」按「自動偵測」，或手動填入路徑。' }
  if (-not [IO.File]::Exists($exe)) { throw "找不到 Godot 執行檔：$exe" }
  if ([IO.Path]::GetFileName($exe) -notmatch '(?i)godot.*\.exe$') { throw "這不是 Godot 的執行檔：$exe" }
  return [IO.Path]::GetFullPath($exe)
}

# 在常見位置尋找 Godot 4 執行檔，優先回傳有 _console 的版本
function Find-Godot {
  $cands = New-Object System.Collections.Generic.List[string]
  foreach ($v in @($env:GODOT, $env:GODOT_PATH, $env:GODOT4, $env:GODOT_BIN)) { if ($v -and (Test-Path -LiteralPath $v -PathType Leaf)) { $cands.Add($v) } }
  foreach ($c in @(Get-Command -Name 'godot*' -CommandType Application -ErrorAction SilentlyContinue)) { if ($c.Source -like '*.exe') { $cands.Add($c.Source) } }
  $la = $env:LOCALAPPDATA; $pf = $env:ProgramFiles; $pf86 = ${env:ProgramFiles(x86)}; $u = $env:USERPROFILE
  $dirs = @(
    @("$la\Microsoft\WinGet\Packages", 2), @("$la\Microsoft\WinGet\Links", 0), @("$la\Programs", 2), @("$la\Godot", 2),
    @("$u\scoop\apps", 3), @("$pf", 2), @("$pf86\Steam\steamapps\common", 2), @("$pf\Steam\steamapps\common", 2),
    @('C:\Godot', 2), @('C:\Tools', 2), @('D:\Godot', 2), @('D:\SteamLibrary\steamapps\common', 2),
    @("$u\Desktop", 2), @("$u\Downloads", 2), @("$u\Documents", 2), @("$u\OneDrive\Desktop", 2), @("$u\OneDrive\Documents", 2), @("$u", 1)
  )
  foreach ($d in $dirs) {
    $path = $d[0]
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { continue }
    try {
      $found = @(Get-ChildItem -LiteralPath $path -Filter 'godot*.exe' -Recurse -Depth $d[1] -File -ErrorAction SilentlyContinue | Select-Object -First 30)
      foreach ($f in $found) { $cands.Add($f.FullName) }
    } catch { }
  }
  $seen = @{}; $list = @()
  foreach ($c in $cands) {
    try { $full = [IO.Path]::GetFullPath($c) } catch { continue }
    $key = $full.ToLowerInvariant()
    if ($seen[$key]) { continue }
    $seen[$key] = $true
    $name = [IO.Path]::GetFileName($full)
    if ($name -match '(?i)(uninstall|setup|installer|export|template)') { continue }
    $list += $full
  }
  # 有對應的 _console 版本時，只保留 _console 版本
  $keep = @()
  foreach ($f in $list) {
    if ($f -notmatch '(?i)_console\.exe$') {
      $con = $f -replace '(?i)\.exe$', '_console.exe'
      if ($list -contains $con -or (Test-Path -LiteralPath $con)) { if (-not ($keep -contains $con)) { $keep += $con }; continue }
    }
    if (-not ($keep -contains $f)) { $keep += $f }
  }
  $out = @()
  foreach ($f in ($keep | Select-Object -First 8)) {
    $ver = Godot-Version $f
    $major = 0; if ($ver -match '^(\d+)') { $major = [int]$Matches[1] }
    $out += @{ path = $f; version = $ver; console = ($f -match '(?i)_console\.exe$'); ok = ($major -ge 4 -or ($major -eq 0 -and $f -notmatch '(?i)v[123]\.')) }
  }
  # 排序：可用的 Godot 4 優先、有 console 優先、版本新的優先
  $out = @($out | Sort-Object -Property @{Expression = { -not $_.ok } }, @{Expression = { -not $_.console } }, @{Expression = { $_.version }; Descending = $true })
  return $out
}

# 從 Godot 輸出裡挑出錯誤與警告（含後面幾行 at: / 堆疊）
function Godot-Issues([string]$text) {
  $errors = New-Object System.Collections.Generic.List[string]
  $warns = New-Object System.Collections.Generic.List[string]
  $lines = $text -split "`r?`n"
  for ($i = 0; $i -lt $lines.Count; $i++) {
    $l = $lines[$i].TrimEnd()
    $t = $l.Trim()
    $isErr = $t -match '^(USER )?(SCRIPT )?ERROR:' -or $t -match '^Parse Error' -or $t -match '^GH_FAIL '
    $isWarn = $t -match '^(USER )?(SCRIPT )?WARNING:'
    if (-not ($isErr -or $isWarn)) { continue }
    $block = $t
    $j = $i + 1
    while ($j -lt $lines.Count -and $j -le $i + 8) {
      $n = $lines[$j]
      if ($n -match '^\s+(at:|\[\d+\]|GDScript backtrace)' -or $n -match '^GDScript backtrace') { $block += "`n" + $n.TrimEnd(); $j++ } else { break }
    }
    $i = $j - 1
    # 結束時的資源回收訊息不算錯誤
    if ($block -match 'still in use at exit|leaked at exit|ObjectDB instances leaked|RID allocations of type') { continue }
    if ($isErr) { if (-not $errors.Contains($block)) { $errors.Add($block) } }
    elseif (-not $warns.Contains($block)) { $warns.Add($block) }
  }
  return @{ errors = @($errors | Select-Object -First 40); warnings = @($warns | Select-Object -First 20); error_count = $errors.Count; warning_count = $warns.Count }
}

function Res-Path([string]$root, [string]$p) {
  if (-not $p) { return '' }
  if ($p -like 'res://*') { return $p }
  $full = Resolve-In $root $p
  return 'res://' + (Rel $root $full)
}

# 會影響匯入的東西有沒有變：檔案清單、圖片音效等資源的修改時間、腳本裡的 class_name 等宣告。
# 只改 .gd 內文或 .tscn 時不必重新匯入，每次檢查可以省下好幾秒
function Import-Sig([string]$root) {
  $sb = New-Object System.Text.StringBuilder
  $w = Walk $root $true 20000 $true @('.godot', '.git')
  if ($w.truncated) { return '' }
  foreach ($f in $w.items) {
    [void]$sb.Append($f.FullName)
    if ($f.Extension -eq '.gd') {
      try { foreach ($m in [regex]::Matches([IO.File]::ReadAllText($f.FullName), '(?m)^\s*(class_name|extends|@tool|@icon|@abstract).*$')) { [void]$sb.Append('|').Append($m.Value.Trim()) } } catch { return '' }
    } elseif (@('.tscn', '.md', '.txt', '.log') -notcontains $f.Extension) { [void]$sb.Append('|').Append($f.LastWriteTimeUtc.Ticks).Append('|').Append($f.Length) }
    [void]$sb.Append("`n")
  }
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return [BitConverter]::ToString($sha.ComputeHash($Utf8.GetBytes($sb.ToString()))) } finally { $sha.Dispose() }
}

function Godot-Check($b) {
  $exe = Godot-Exe $b.exe
  $root = Resolve-In $b.root '.'
  if (-not [IO.File]::Exists((Join-Path $root 'project.godot'))) { throw '工作資料夾裡沒有 project.godot，這不是 Godot 專案的根目錄。' }
  $groot = $root.Replace('\', '/')
  $ver = Godot-Version $exe
  $minor = 0; $major = 0
  if ($ver -match '^(\d+)\.(\d+)') { $major = [int]$Matches[1]; $minor = [int]$Matches[2] }
  if ($major -ne 0 -and $major -lt 4) { throw "這是 Godot $ver，Godot 模式只支援 Godot 4。" }
  $log = ''; $chk = ''; $stages = [ordered]@{}

  # 1. 匯入資源並更新 class_name 清單，否則新加的類別與圖片會找不到
  $sigKey = $exe + '|' + $root
  $sig = Import-Sig $root
  if ($sig -and $State.ImportSig[$sigKey] -eq $sig -and [IO.Directory]::Exists((Join-Path $root '.godot'))) {
    $stages.import = @{ skipped = '資源沒有變動，略過匯入' }
  } else {
    if ($major -eq 4 -and $minor -lt 3) { $a = @('--headless', '--path', $groot, '--editor', '--quit') } else { $a = @('--headless', '--path', $groot, '--import') }
    $r = Run-Exe $exe $a $root 240
    $log += "===== 匯入資源 =====`n" + $r.output + "`n"
    $stages.import = @{ exit_code = $r.exit_code; timed_out = $r.timed_out }
    if ($r.exit_code -eq 0 -and -not $r.timed_out) { $State.ImportSig[$sigKey] = Import-Sig $root } else { $State.ImportSig.Remove($sigKey) }
  }

  # 2. 載入所有腳本與場景，找出語法錯誤與壞掉的場景
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ('gh_godot_check_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.gd')
  [IO.File]::WriteAllText($tmp, $GodotChecker, $Utf8)
  try { $r = Run-Exe $exe @('--headless', '--path', $groot, '--script', $tmp.Replace('\', '/')) $root 180 }
  finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  $log += "===== 檢查腳本與場景 =====`n" + $r.output + "`n"; $chk += $r.output + "`n"
  $m = [regex]::Match($r.output, 'GH_DONE (\d+) (\d+)')
  if ($m.Success) {
    $stages.scripts = @{ checked = [int]$m.Groups[1].Value; failed = [int]$m.Groups[2].Value; timed_out = $r.timed_out }
  } else {
    # 檢查腳本本身沒跑完：改成一個一個檔案做語法檢查（最多 25 個，最近修改的優先）
    $gds = @(Get-ChildItem -LiteralPath $root -Filter '*.gd' -Recurse -File -ErrorAction SilentlyContinue |
      Where-Object { $_.FullName -notmatch '\\(\.godot|addons)\\' } | Sort-Object LastWriteTime -Descending | Select-Object -First 25)
    $failed = 0
    foreach ($g in $gds) {
      $rp = 'res://' + (Rel $root $g.FullName)
      $r2 = Run-Exe $exe @('--headless', '--path', $groot, '--check-only', '--script', $rp) $root 40
      $log += "----- $rp -----`n" + $r2.output + "`n"; $chk += $r2.output + "`n"
      if ($r2.exit_code -ne 0 -or $r2.output -match 'SCRIPT ERROR|Parse Error') { $failed++ }
    }
    $stages.scripts = @{ checked = $gds.Count; failed = $failed; mode = 'per-file' }
  }

  # 3. 以無視窗模式實際執行幾個畫格，抓出 _ready() 等執行期錯誤
  $frames = 120; if ($null -ne $b.frames) { $frames = [Math]::Max(0, [Math]::Min(3000, [int]$b.frames)) }
  $scene = Res-Path $root $b.scene
  $cfg = [IO.File]::ReadAllText((Join-Path $root 'project.godot'), $Utf8)
  $hasMain = $cfg -match '(?m)^\s*run/main_scene\s*=\s*"[^"]+"'
  if ($frames -gt 0 -and ($scene -or $hasMain)) {
    $a = @('--headless', '--path', $groot, '--quit-after', [string]$frames)
    if ($scene) { $a += $scene }
    $r = Run-Exe $exe $a $root 120
    $log += "===== 執行 $frames 個畫格" + $(if ($scene) { "（$scene）" } else { '（主場景）' }) + " =====`n" + $r.output + "`n"; $chk += $r.output + "`n"
    $stages.run = @{ scene = $(if ($scene) { $scene } else { 'main' }); frames = $frames; exit_code = $r.exit_code; timed_out = $r.timed_out }
  } elseif ($frames -gt 0) {
    $stages.run = @{ skipped = '專案沒有設定主場景（project.godot 的 run/main_scene），也沒有指定 scene，所以沒有執行遊戲。' }
  }

  # 只從檢查與試跑的輸出找錯誤；匯入資源時的訊息只留在 log 裡
  $iss = Godot-Issues $chk
  $ok = ($iss.error_count -eq 0)
  if ($stages.scripts -and $stages.scripts.failed -gt 0) { $ok = $false }
  if ($log.Length -gt 40000) { $log = '…' + $log.Substring($log.Length - 40000) }
  if ($stages.run -and $stages.run.timed_out) { $ok = $false; $iss.errors += '執行逾時：遊戲在無視窗模式下沒有自行結束，可能有無窮迴圈或卡住的程式。' }
  return @{ ok = $ok; version = $ver; exe = $exe; stages = $stages; errors = $iss.errors; warnings = $iss.warnings; error_count = $iss.error_count; warning_count = $iss.warning_count; log = $log }
}

function Godot-Run($b) {
  $exe = Godot-Exe $b.exe
  $root = Resolve-In $b.root '.'
  if (-not [IO.File]::Exists((Join-Path $root 'project.godot'))) { throw '工作資料夾裡沒有 project.godot，這不是 Godot 專案的根目錄。' }
  # 一次只開一個遊戲視窗：先關掉上一次開的
  $last = $State.GodotRunId
  if ($last -and $Bg[$last] -and -not $Bg[$last].proc.HasExited) {
    Kill-Tree $Bg[$last].proc
    Start-Sleep -Milliseconds 300
  }
  $groot = $root.Replace('\', '/')
  $a = @('--path', $groot)
  if ($b.editor) { $a = @('--editor', '--path', $groot) }
  $scene = Res-Path $root $b.scene
  if ($scene -and -not $b.editor) { $a += $scene }
  $id = New-Id
  $log = Join-Path ([IO.Path]::GetTempPath()) ("gemini-harness-godot-" + $id + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log')
  [IO.File]::WriteAllText($log, '', $Utf8)
  # 用 cmd 轉向輸出到記錄檔；遊戲視窗照常顯示
  $line = (Q $exe) + ' ' + (($a | ForEach-Object { Q $_ }) -join ' ') + ' > ' + (Q $log) + ' 2>&1'
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = 'cmd.exe'
  $psi.Arguments = '/d /s /c "' + $line + '"'
  $psi.WorkingDirectory = $root
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $p = [System.Diagnostics.Process]::Start($psi)
  $Bg[$id] = @{ proc = $p; log = $log }
  $State.GodotRunId = $id
  Start-Sleep -Seconds 4
  $text = ''
  try {
    $fs = New-Object System.IO.FileStream($log, 'Open', 'Read', 'ReadWrite')
    $rd = New-Object System.IO.StreamReader($fs, $Utf8); $text = $rd.ReadToEnd(); $rd.Close()
  } catch { }
  $iss = Godot-Issues $text
  return @{ id = $id; running = (-not $p.HasExited); exit_code = $(if ($p.HasExited) { $p.ExitCode } else { $null }); output = $text; errors = $iss.errors; error_count = $iss.error_count }
}

function Page-Alive { return (([datetime]::UtcNow - $State.PageAt).TotalSeconds -lt 12) }
# 對話台視窗沒開就幫忙開；剛開過的 25 秒內不重複開
function Ensure-UI { if (-not (Page-Alive) -and ([datetime]::UtcNow - $State.OpenAt).TotalSeconds -gt 25) { Open-UI $true } }
function Task-View($t, [bool]$full) {
  $st = $t.status
  # 執行任務的視窗超過 90 秒沒有消息：視窗多半被關掉了
  if ($st -eq 'running' -and ([datetime]::UtcNow - $t.at).TotalSeconds -gt 90) { $st = 'lost' }
  $v = @{ id = $t.id; status = $st; title = $t.req.title; page = (Page-Alive) }
  if ($full) { $v.snap = $t.snap; $v.info = $State.Info }
  return $v
}

# 每個請求的進入點：錯誤一律以 JSON 回報
function Serve($ctx) {
  $ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
  $Live = $null
  if (@('/api/run', '/api/godot-check', '/api/search') -contains $ctx.Request.Url.AbsolutePath) { $Live = @{ ctx = $ctx; at = [datetime]::UtcNow; started = $false } }
  try { Handle $ctx }
  catch {
    $msg = $_.Exception.Message
    try { Send $ctx 400 @{ error = $msg } } catch { try { $ctx.Response.Abort() } catch { } }
  }
}

function Handle($ctx) {
  $req = $ctx.Request
  $path = $req.Url.AbsolutePath
  if ($req.HttpMethod -eq 'GET') {
    if ($path -eq '/api/hello') { Send $ctx 200 @{ ok = $true }; return }
    if ($path -eq '/' -or $path -eq '/index.html') {
      $html = [IO.File]::ReadAllText((Join-Path $Here 'index.html'), $Utf8)
      $homeJson = ConvertTo-Json -InputObject ([string]$env:USERPROFILE) -Compress
      $inject = "<script>window.GH_LOCAL={token:'$Token',home:$homeJson,port:$Port};</script>"
      $i = $html.IndexOf('</head>')
      if ($i -ge 0) { $html = $html.Substring(0, $i) + $inject + $html.Substring($i) }
      Send $ctx 200 $html 'text/html; charset=utf-8'
      return
    }
    $file = Join-Path $Here ($path.TrimStart('/').Replace('/', '\'))
    $name = [IO.Path]::GetFileName($file)
    if (@('manifest.webmanifest', 'icon-180.png', 'icon-192.png', 'icon-512.png') -contains $name -and (Test-Path -LiteralPath $file)) {
      $types = @{ '.png' = 'image/png'; '.webmanifest' = 'application/manifest+json' }
      $bytes = [IO.File]::ReadAllBytes($file)
      $res = $ctx.Response; $res.ContentType = $types[[IO.Path]::GetExtension($file)]; $res.ContentLength64 = $bytes.Length
      $res.OutputStream.Write($bytes, 0, $bytes.Length); $res.OutputStream.Close(); return
    }
    Send $ctx 404 @{ error = '找不到' }
    return
  }
  if ($req.HttpMethod -ne 'POST') { Send $ctx 405 @{ error = '不支援的方法' }; return }
  # 只接受這個視窗自己發出的請求：權杖必須正確，來源必須是本機網址
  if ($req.Headers['X-GH-Token'] -ne $Token) { Send $ctx 403 @{ error = '權杖錯誤，請重新整理頁面。' }; return }
  $origin = $req.Headers['Origin']
  if ($origin -and $origin -ne "http://localhost:$Port" -and $origin -ne "http://127.0.0.1:$Port") { Send $ctx 403 @{ error = '拒絕來自其他網站的請求。' }; return }
  $sr = New-Object System.IO.StreamReader($req.InputStream, $Utf8)
  $raw = $sr.ReadToEnd(); $sr.Close()
  if ($raw) { $b = ConvertFrom-Json $raw } else { $b = New-Object psobject }
  $State.Seen = [datetime]::UtcNow

  switch ($path) {
    '/api/ping' { Send $ctx 200 @{ ok = $true; home = $env:USERPROFILE } }
    '/api/pickdir' {
      Add-Type -AssemblyName System.Windows.Forms
      $d = New-Object System.Windows.Forms.FolderBrowserDialog
      $d.Description = '選擇程式代理的工作資料夾'
      $d.ShowNewFolderButton = $true
      if ($b.start -and (Test-Path -LiteralPath $b.start)) { $d.SelectedPath = $b.start }
      $owner = New-Object System.Windows.Forms.Form
      $owner.TopMost = $true; $owner.ShowInTaskbar = $false; $owner.WindowState = 'Minimized'
      $owner.Show(); $owner.Hide()
      $result = $d.ShowDialog($owner)
      $owner.Dispose()
      if ($result -eq [System.Windows.Forms.DialogResult]::OK) { Send $ctx 200 @{ path = $d.SelectedPath } } else { Send $ctx 200 @{ path = '' } }
    }
    '/api/open' {
      $full = Resolve-In $b.root $b.path
      Invoke-Item -LiteralPath $full
      Send $ctx 200 @{ ok = $true }
    }
    '/api/list' {
      $full = Resolve-In $b.root $b.path
      if (-not [IO.Directory]::Exists($full)) { throw "找不到資料夾：$($b.path)" }
      $entries = New-Object System.Collections.Generic.List[object]
      if ($b.recursive) {
        $w = Walk $full $false 800 ([bool]$b.godot)
        foreach ($it in $w.items) { $t = 'file'; if ($it -is [IO.DirectoryInfo]) { $t = 'dir' }; $entries.Add(@{ name = (Rel $b.root $it.FullName); type = $t }) }
        Send $ctx 200 @{ entries = $entries; truncated = $w.truncated }
      } else {
        $items = @(Get-ChildItem -LiteralPath $full -Force -ErrorAction SilentlyContinue | Sort-Object -Property @{Expression = { -not $_.PSIsContainer } }, Name | Select-Object -First 500)
        foreach ($it in $items) { $t = 'file'; if ($it.PSIsContainer) { $t = 'dir' }; $entries.Add(@{ name = (Rel $b.root $it.FullName); type = $t }) }
        Send $ctx 200 @{ entries = $entries; truncated = ($items.Count -ge 500) }
      }
    }
    '/api/read' {
      $full = Resolve-In $b.root $b.path
      if (-not [IO.File]::Exists($full)) { throw "找不到檔案：$($b.path)" }
      $text = Read-Text $full
      $lines = $text -split "`r?`n"
      $total = $lines.Count
      $start = 1; if ($b.offset) { $start = [Math]::Max(1, [int]$b.offset) }
      $limit = 2000; if ($b.limit) { $limit = [Math]::Max(1, [int]$b.limit) }
      $end = [Math]::Min($total, $start + $limit - 1)
      $content = ''
      if ($start -le $total) { $content = ($lines[($start - 1)..($end - 1)]) -join "`n" }
      if ($content.Length -gt 200000) { $content = $content.Substring(0, 200000); $end = $start + ($content -split "`n").Count - 1 }
      Send $ctx 200 @{ content = $content; start = $start; end = $end; total = $total }
    }
    '/api/write' {
      $full = Resolve-In $b.root $b.path
      $created = -not [IO.File]::Exists($full)
      $dir = [IO.Path]::GetDirectoryName($full)
      if (-not [IO.Directory]::Exists($dir)) { [IO.Directory]::CreateDirectory($dir) | Out-Null }
      $content = [string]$b.content
      $enc = $Utf8
      if (-not $created) { try { if ((Read-File $full).enc -eq $Utf8Bom) { $enc = $Utf8Bom } } catch { } }   # 原本有 BOM 的檔案（例如含中文的 .ps1）要保留
      [IO.File]::WriteAllText($full, $content, $enc)
      Send $ctx 200 @{ ok = $true; created = $created; bytes = $Utf8.GetByteCount($content) }
    }
    '/api/edit' {
      $full = Resolve-In $b.root $b.path
      if (-not [IO.File]::Exists($full)) { throw "找不到檔案：$($b.path)" }
      $src = Read-File $full
      $text = $src.text
      $old = [string]$b.old_text; $new = [string]$b.new_text
      if (-not $old) { throw 'old_text 不能是空的。' }
      # 檔案用 CRLF 換行時，把模型給的 LF 轉成 CRLF 再比對與寫入，避免同一個檔案混用兩種換行
      if ($text.Contains("`r`n")) { $old = $old.Replace("`r`n", "`n").Replace("`n", "`r`n"); $new = $new.Replace("`r`n", "`n").Replace("`n", "`r`n") }
      $count = 0; $i = 0
      while (($i = $text.IndexOf($old, $i, [StringComparison]::Ordinal)) -ge 0) { $count++; $i += $old.Length }
      if ($count -eq 0) { throw '在檔案中找不到 old_text，請先用 read_file 確認目前內容（空白與縮排要完全一致）。' }
      if ($count -gt 1 -and -not $b.replace_all) { throw "old_text 在檔案中出現 $count 次，請加入更多前後文讓它唯一，或設定 replace_all。" }
      if ($b.replace_all) { $text = $text.Replace($old, $new) }
      else { $j = $text.IndexOf($old, [StringComparison]::Ordinal); $text = $text.Substring(0, $j) + $new + $text.Substring($j + $old.Length) }
      Write-File $full $text $src.enc
      $n = 1; if ($b.replace_all) { $n = $count }
      Send $ctx 200 @{ ok = $true; replacements = $n }
    }
    '/api/search' {
      $full = Resolve-In $b.root $b.path
      $slow = [TimeSpan]::FromSeconds(2)   # 避免寫壞的樣式卡住
      $pt = [string]$b.pattern
      try { $rx = New-Object System.Text.RegularExpressions.Regex($pt, 'IgnoreCase', $slow) }
      catch { $pt = [regex]::Escape($pt); $rx = New-Object System.Text.RegularExpressions.Regex($pt, 'IgnoreCase', $slow) }
      # 先用整份內容快速判斷有沒有符合，沒有的檔案不必逐行檢查
      $quick = $null
      if ($pt -notmatch '\\[AzZG]') { $quick = New-Object System.Text.RegularExpressions.Regex($pt, 'IgnoreCase, Multiline', $slow) }
      $files = @()
      if ([IO.File]::Exists($full)) { $files = @(New-Object System.IO.FileInfo($full)) } else { $files = (Walk $full $true 5000 ([bool]$b.godot)).items }
      $hits = New-Object System.Collections.Generic.List[string]
      $truncated = $false
      foreach ($f in $files) {
        Beat
        if ($b.include -and -not ($f.Name -like $b.include)) { continue }
        if ($f.Length -gt 1500000) { continue }
        try { $text = (Read-Text $f.FullName).Replace("`r`n", "`n") } catch { continue }
        try {
          if ($quick -and -not $quick.IsMatch($text)) { continue }
          $ln = 0
          foreach ($line in $text.Split("`n")) {
            $ln++
            if ($rx.IsMatch($line)) {
              $t = $line.Trim(); if ($t.Length -gt 220) { $t = $t.Substring(0, 220) + '…' }
              $hits.Add((Rel $b.root $f.FullName) + ':' + $ln + ': ' + $t)
              if ($hits.Count -ge 200) { $truncated = $true; break }
            }
          }
        } catch [System.Text.RegularExpressions.RegexMatchTimeoutException] { throw '這個搜尋樣式太複雜，請換簡單一點的寫法。' }
        if ($truncated) { break }
      }
      Send $ctx 200 @{ matches = $hits.ToArray(); truncated = $truncated }
    }
    '/api/find' {
      $full = Resolve-In $b.root $b.path
      $pat = [string]$b.pattern
      $out = New-Object System.Collections.Generic.List[string]
      $w = Walk $full $true 20000 ([bool]$b.godot)
      foreach ($f in $w.items) { $r = Rel $b.root $f.FullName; if ($f.Name -like $pat -or $r -like $pat) { $out.Add($r); if ($out.Count -ge 300) { break } } }
      Send $ctx 200 @{ files = $out.ToArray(); truncated = ($out.Count -ge 300) }
    }
    '/api/run' { Send $ctx 200 (Run-Command $b) }
    '/api/godot-find' { Send $ctx 200 @{ found = @(Find-Godot) } }
    '/api/godot-check' { Send $ctx 200 (Godot-Check $b) }
    '/api/godot-run' { Send $ctx 200 (Godot-Run $b) }
    '/api/bg' {
      $t = $Bg[[string]$b.id]
      if (-not $t) { throw "找不到背景工作 $($b.id)。" }
      if ($b.action -eq 'stop' -and -not $t.proc.HasExited) {
        Kill-Tree $t.proc
        Start-Sleep -Milliseconds 300
      }
      $text = ''
      if (Test-Path -LiteralPath $t.log) {
        $fs = New-Object System.IO.FileStream($t.log, 'Open', 'Read', 'ReadWrite')
        $rd = New-Object System.IO.StreamReader($fs, $Utf8); $text = $rd.ReadToEnd(); $rd.Close()
        if ($text.Length -gt 20000) { $text = '…' + $text.Substring($text.Length - 20000) }
      }
      Send $ctx 200 @{ running = (-not $t.proc.HasExited); output = $text }
    }
    # ----- Claude 指派任務：擴充功能排入任務，對話台視窗領取並回報 -----
    '/api/state' {
      if ($b.open) { Ensure-UI }
      $list = @($State.Tasks.Values | Sort-Object -Property @{ Expression = { $_.seq }; Descending = $true } | Select-Object -First 8 | ForEach-Object { Task-View $_ $false })
      Send $ctx 200 @{ page = (Page-Alive); info = $State.Info; tasks = $list }
    }
    '/api/task-new' {
      if (-not $b.prompt) { throw '沒有任務內容。' }
      if (-not $b.chat_id -and -not ($b.root -and [IO.Directory]::Exists([string]$b.root))) { throw "工作資料夾不存在：$($b.root)" }
      foreach ($old in @($State.Tasks.Values | Sort-Object -Property @{ Expression = { $_.seq }; Descending = $true } | Select-Object -Skip 19)) { if ($old.status -ne 'running' -and $old.status -ne 'queued') { $State.Tasks.Remove($old.id) } }
      $seq = [int](New-Id)
      $id = 'T' + $seq + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
      $State.Tasks[$id] = [hashtable]::Synchronized(@{ id = $id; seq = $seq; status = 'queued'; req = $b; snap = $null; page = ''; at = [datetime]::UtcNow; stop = $false })
      Ensure-UI
      Send $ctx 200 @{ id = $id }
    }
    '/api/task-get' {
      $t = $State.Tasks[[string]$b.id]
      if (-not $t) { throw "找不到任務 $($b.id)（伺服器可能重新啟動過）。" }
      if ($t.status -eq 'queued') { Ensure-UI }
      Send $ctx 200 (Task-View $t $true)
    }
    '/api/task-stop' {
      $t = $State.Tasks[[string]$b.id]
      if (-not $t) { throw "找不到任務 $($b.id)。" }
      if ($t.status -eq 'queued') { $t.status = 'stopped' } else { $t.stop = $true }
      Send $ctx 200 @{ ok = $true }
    }
    '/api/task-poll' {
      $State.PageAt = [datetime]::UtcNow
      if ($b.info) { $State.Info = $b.info }
      $ans = @{ ok = $true; need_info = ($null -eq $State.Info) }
      [Threading.Monitor]::Enter($State.Tasks.SyncRoot)
      try {
        foreach ($t in @($State.Tasks.Values)) {
          if ($t.status -ne 'running' -or $t.page -ne $b.page) { continue }
          if ($t.id -eq $b.running) { $t.at = [datetime]::UtcNow; if ($t.stop) { $ans.stop = $t.id } }
          elseif (([datetime]::UtcNow - $t.at).TotalSeconds -gt 15) { $t.status = 'lost' }
        }
        if (-not $b.busy -and $State.Info -and $State.Info.enabled -and $State.Info.has_key) {
          $next = $State.Tasks.Values | Where-Object { $_.status -eq 'queued' } | Sort-Object -Property @{ Expression = { $_.seq } } | Select-Object -First 1
          if ($next) {
            $next.status = 'running'; $next.page = [string]$b.page; $next.at = [datetime]::UtcNow
            $q = $next.req
            $ans.task = @{ id = $next.id; prompt = $q.prompt; root = $q.root; title = $q.title; model = $q.model; think = $q.think; max_steps = $q.max_steps; godot = $q.godot; chat_id = $q.chat_id }
          }
        }
      } finally { [Threading.Monitor]::Exit($State.Tasks.SyncRoot) }
      Send $ctx 200 $ans
    }
    '/api/task-update' {
      $t = $State.Tasks[[string]$b.snap.id]
      if (-not $t) { throw '找不到任務。' }
      if ($b.snap.status -eq 'waiting' -and -not ($t.snap -and $t.snap.status -eq 'waiting')) { $State.Restore = $true }
      $t.snap = $b.snap; $t.at = [datetime]::UtcNow
      if (@('done', 'error', 'stopped', 'limit') -contains $b.snap.status) { $t.status = $b.snap.status }
      Send $ctx 200 @{ ok = $true }
    }
    default { Send $ctx 404 @{ error = '找不到這個功能。' } }
  }
}

Clear-Host
Write-Host ''
Write-Host '  Gemini 對話台（Windows 本機版）已啟動' -ForegroundColor Cyan
Write-Host "  網址：$Url"
Write-Host '  關閉這個視窗就會停止。程式代理執行的指令會記錄在下方。'
Write-Host ''
Log '伺服器已啟動'
Open-UI ([bool]$Auto)

# 清掉 7 天前留下的暫存記錄
try { Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'gemini-harness-*' -File | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } | Remove-Item -Force -ErrorAction SilentlyContinue } catch { }

# 建立執行緒池，把上面定義的函式與共用變數帶進去
$iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
foreach ($f in @(Get-ChildItem function: | Where-Object { $BuiltIn -notcontains $_.Name })) {
  $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($f.Name, $f.Definition)))
}
foreach ($n in @('Here', 'Port', 'Url', 'Token', 'Utf8', 'Utf8Bom', 'Utf8Strict', 'OnWindows', 'Shell', 'Skip', 'Bg', 'State', 'GodotChecker', 'LogFile')) {
  $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($n, (Get-Variable -Name $n -ValueOnly), '')))
}
$Pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, 8, $iss, $Host)
if ($OnWindows) { $Pool.ApartmentState = [System.Threading.ApartmentState]::STA }   # 選擇資料夾的視窗需要 STA
$Pool.Open()

$Notes = @{ '/api/run' = '執行指令'; '/api/godot-check' = 'Godot 檢查專案'; '/api/godot-run' = 'Godot 執行遊戲'; '/api/task-new' = 'Claude 指派任務' }
$Working = New-Object System.Collections.Generic.List[object]
$Next = $Listener.GetContextAsync()
while ($Listener.IsListening) {
  $got = $false
  try { $got = $Next.Wait(500) } catch { $Next = $Listener.GetContextAsync(); continue }
  if ($got) {
    $ctx = $Next.Result
    $Next = $Listener.GetContextAsync()
    $note = $Notes[$ctx.Request.Url.AbsolutePath]
    if ($note) { Write-Host ('  > ' + (Get-Date -Format 'HH:mm:ss') + '  ' + $note) -ForegroundColor DarkGray }
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.RunspacePool = $Pool
    [void]$ps.AddCommand('Serve').AddArgument($ctx)
    $Working.Add(@{ ps = $ps; wait = $ps.BeginInvoke() })
  }
  for ($i = $Working.Count - 1; $i -ge 0; $i--) {
    $w = $Working[$i]
    if ($w.wait.IsCompleted) { try { [void]$w.ps.EndInvoke($w.wait) } catch { }; $w.ps.Dispose(); $Working.RemoveAt($i) }
  }
  if ($State.Restore -or $State.MinUntil -gt [datetime]::UtcNow) { Tidy-UI }
  if ($Auto -and $Working.Count -eq 0 -and ([datetime]::UtcNow - $State.Seen).TotalMinutes -gt 10) { Log '閒置超過 10 分鐘，自動結束'; break }
}
$Listener.Stop()
