# encoding: utf-8
## updater.Tests.ps1 — update.cmd / update.ps1 的端到端沙箱测试（Windows PowerShell 5.1）
##
## 用法（仓库根目录）：
##   %SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\updater.Tests.ps1 [-Keep]
##
## 安全约束：
##   - 所有安装目录、mock release、mock zip 都在沙箱里（默认 temp\updater tests\<时间戳>，已被 .gitignore 忽略）。
##   - 本进程和所有子进程的 TEMP/TMP 都指向沙箱，旧版 %TEMP% 清扫只会扫到沙箱，绝不碰真实 %TEMP%。
##   - 并发锁用例用 PING.EXE 的副本冒充"本便携目录的 chrome"，只按自己启动的 PID 结束它，不碰任何真实 chrome。

[CmdletBinding()]
param([string]$SandboxRoot, [switch]$Keep)

$ErrorActionPreference = 'Stop'
$Utf8 = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $Utf8
$OutputEncoding = $Utf8
Add-Type -AssemblyName System.IO.Compression.FileSystem

$RepoRoot = Split-Path -Parent $PSScriptRoot
$PS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not $SandboxRoot) { $SandboxRoot = Join-Path $RepoRoot ('temp\updater tests\' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
$SandboxRoot = [IO.Directory]::CreateDirectory($SandboxRoot).FullName

# ---------- 隔离 TEMP ----------
$FakeTemp = [IO.Directory]::CreateDirectory((Join-Path $SandboxRoot 'tmp')).FullName
$env:TEMP = $FakeTemp
$env:TMP = $FakeTemp
$childTemp = (& $PS -NoProfile -Command '[IO.Path]::GetTempPath()' | Out-String).Trim()
if (-not [string]::Equals($childTemp.TrimEnd('\'), $FakeTemp.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
  throw ('子进程 TEMP 未被隔离（' + $childTemp + '），中止测试以免清扫真实 %TEMP%。')
}
Get-ChildItem Env: | Where-Object { $_.Name -like 'HUP_*' } | ForEach-Object { Remove-Item -LiteralPath ('Env:' + $_.Name) }

$OldTag = '1.0.0+1.0.0'
$NewTag = '2.0.0+1.0.0'
$RepoPs1 = [IO.File]::ReadAllBytes((Join-Path $RepoRoot 'update.ps1'))
# 与 CI 一致：update.cmd 统一成 CRLF
$RepoCmdText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'update.cmd')).Replace("`r`n", "`n").Replace("`r", "`n").Replace("`n", "`r`n")
$RepoCmd = $Utf8.GetBytes($RepoCmdText)

function Join-Bytes { param([byte[]]$a, [string]$tail) return [byte[]]($a + $Utf8.GetBytes($tail)) }
# 新包里的脚本：修订号比仓库版本大一，才会被已安装副本接受
$RevPattern = '(?m)^\$UPDATER_REVISION\s*=\s*(\d+)'
$RepoPs1Text = [IO.File]::ReadAllText((Join-Path $RepoRoot 'update.ps1'))
$RepoRev = [regex]::Match($RepoPs1Text, $RevPattern)
if (-not $RepoRev.Success) { throw 'update.ps1 缺少 $UPDATER_REVISION' }
$BumpedText = [regex]::Replace($RepoPs1Text, $RevPattern, ('$$UPDATER_REVISION = ' + ([int]$RepoRev.Groups[1].Value + 1)))
$PkgPs1 = [byte[]]([byte[]](0xEF, 0xBB, 0xBF) + $Utf8.GetBytes($BumpedText + "# pkg-marker " + $NewTag + "`r`n"))
$PkgCmd = Join-Bytes $RepoCmd ("rem pkg-marker " + $NewTag + "`r`n")
# 自更新之前（a37f02b）的旧脚本；git 里是 LF，cmd 按 CI 的做法转成 CRLF
function Get-GitBlob {
  param([string]$spec)
  $f = Join-Path $SandboxRoot ('blob-' + [guid]::NewGuid().ToString('N'))
  & cmd.exe /d /c ('git -C "' + $RepoRoot + '" show ' + $spec + ' > "' + $f + '"')
  if ($LASTEXITCODE -ne 0) { throw ('git show 失败: ' + $spec) }
  $b = [IO.File]::ReadAllBytes($f); Remove-Item -LiteralPath $f
  return ,$b
}
$OldPs1 = Get-GitBlob 'a37f02b:update.ps1'
$OldCmd = $Utf8.GetBytes($Utf8.GetString((Get-GitBlob 'a37f02b:update.cmd')).Replace("`r`n", "`n").Replace("`n", "`r`n"))

# ---------- 夹具 ----------
$script:Seq = 0
function New-CaseDir { param([string]$name) $script:Seq++; return [IO.Directory]::CreateDirectory((Join-Path $SandboxRoot ('{0:D2}-{1}' -f $script:Seq, $name))).FullName }
function Write-AppFiles {
  param([string]$appDir, [string]$tag, [string[]]$Omit = @())
  [void][IO.Directory]::CreateDirectory($appDir)
  foreach ($f in @('chrome.exe', 'chrome++.ini', 'version.dll')) {
    if ($Omit -notcontains $f) { [IO.File]::WriteAllText((Join-Path $appDir $f), ('fake ' + $f + ' ' + $tag)) }
  }
  [IO.File]::WriteAllText((Join-Path $appDir 'build.txt'), $tag)
  [void][IO.Directory]::CreateDirectory((Join-Path $appDir 'locales'))
  [IO.File]::WriteAllText((Join-Path $appDir 'locales\en-US.pak'), ('pak ' + $tag))
}
function New-Install {
  param([string]$caseDir, [byte[]]$Cmd = $RepoCmd, [byte[]]$Ps1 = $RepoPs1)
  $root = [IO.Directory]::CreateDirectory((Join-Path $caseDir 'install root')).FullName
  Write-AppFiles (Join-Path $root 'App') $OldTag
  [IO.File]::WriteAllText((Join-Path $root $OldTag), '')
  foreach ($d in @('Data', 'Cache')) {
    [void][IO.Directory]::CreateDirectory((Join-Path $root $d))
    [IO.File]::WriteAllText((Join-Path $root ($d + '\sentinel.txt')), $d)
  }
  [IO.File]::WriteAllBytes((Join-Path $root 'update.cmd'), $Cmd)
  [IO.File]::WriteAllBytes((Join-Path $root 'update.ps1'), $Ps1)
  return $root
}
function New-PackageZip {
  param([string]$caseDir, [string]$tag = $NewTag, [string[]]$Omit = @(), [byte[]]$Cmd = $PkgCmd, [byte[]]$Ps1 = $PkgPs1)
  $src = Join-Path $caseDir ('pkgsrc\helium_' + $tag + '_x64-windows')
  Write-AppFiles (Join-Path $src 'App') $tag -Omit $Omit
  [IO.File]::WriteAllText((Join-Path $src $tag), '')
  [void][IO.Directory]::CreateDirectory((Join-Path $src 'Data'))
  [void][IO.Directory]::CreateDirectory((Join-Path $src 'Cache'))
  [IO.File]::WriteAllBytes((Join-Path $src 'update.cmd'), $Cmd)
  [IO.File]::WriteAllBytes((Join-Path $src 'update.ps1'), $Ps1)
  $zip = Join-Path $caseDir ('helium_' + $tag + '_x64-windows.zip')
  [IO.Compression.ZipFile]::CreateFromDirectory($src, $zip, [IO.Compression.CompressionLevel]::Fastest, $true)
  return $zip
}
function New-ReleaseJson {
  param([string]$caseDir, [string]$tag = $NewTag)
  $p = Join-Path $caseDir 'release.json'
  $name = 'helium_' + $tag + '_x64-windows.zip'
  $json = '{"tag_name":"v' + $tag + '","assets":[{"name":"' + $name + '","browser_download_url":"https://invalid.example/' + $name + '"}]}'
  [IO.File]::WriteAllText($p, $json, $Utf8)
  return $p
}
function New-Guid32 { return [guid]::NewGuid().ToString('N') }

# ---------- 运行器 ----------
function Set-HupEnv {
  param([hashtable]$vars)
  Get-ChildItem Env: | Where-Object { $_.Name -like 'HUP_*' } | ForEach-Object { Remove-Item -LiteralPath ('Env:' + $_.Name) }
  foreach ($k in $vars.Keys) { if ($null -ne $vars[$k]) { Set-Item -LiteralPath ('Env:' + $k) -Value ([string]$vars[$k]) } }
}
function Invoke-Engine {
  param([string]$Root, [hashtable]$Vars = @{}, [switch]$ViaCmd, [string]$CmdArgs = '', [string]$StdIn)
  $all = @{ HUP_SKIP_PROMPTS = '1'; HUP_NO_PAUSE = '1'; HUP_ARCH = 'x64' }
  if (-not $ViaCmd) { $all['HUP_PACKAGE_ROOT'] = $Root }
  foreach ($k in $Vars.Keys) { $all[$k] = $Vars[$k] }
  Set-HupEnv $all
  $ErrorActionPreference = 'Continue'
  try {
    if ($ViaCmd) {
      $cmdLine = '"' + (Join-Path $Root 'update.cmd') + '"'
      if ($CmdArgs) { $cmdLine += ' ' + $CmdArgs }
      if ($PSBoundParameters.ContainsKey('StdIn')) { $out = $StdIn | & cmd.exe /d /c $cmdLine 2>&1 | Out-String }
      else { $out = & cmd.exe /d /c $cmdLine 2>&1 | Out-String }
    } else {
      $out = & $PS -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'update.ps1') 2>&1 | Out-String
    }
    $code = $LASTEXITCODE
  } finally { Set-HupEnv @{} }
  $script:LastOut = $out
  return [pscustomobject]@{ Code = $code; Out = $out }
}

# ---------- 断言 ----------
$script:Results = New-Object System.Collections.Generic.List[object]
function Check { param([bool]$Cond, [string]$Msg) if (-not $Cond) { $script:Fails.Add($Msg) } }
function Test-Case {
  param([string]$Name, [scriptblock]$Body)
  $script:Fails = New-Object System.Collections.Generic.List[string]
  $script:LastOut = ''
  try { & $Body } catch { $script:Fails.Add('异常: ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.PositionMessage) }
  $ok = $script:Fails.Count -eq 0
  if ($ok) { Write-Host ('[PASS] ' + $Name) -ForegroundColor Green }
  else {
    Write-Host ('[FAIL] ' + $Name) -ForegroundColor Red
    foreach ($f in $script:Fails) { Write-Host ('       - ' + $f) }
    Write-Host '       --- 最近一次输出 ---'
    Write-Host $script:LastOut
  }
  $script:Results.Add([pscustomobject]@{ Name = $Name; Ok = $ok })
}
function Get-Leftovers {
  param([string]$root)
  return @(Get-ChildItem -LiteralPath $root -Force | Where-Object {
    $_.Name -match '^(\.helium_update_|App\.(bak|failed)_)' -or $_.Name -like '*.zip' -or $_.Name -like '*.tmp'
  } | Select-Object -ExpandProperty Name)
}
function Assert-Clean {
  param([string]$root, [switch]$AllowCmdNew)
  $left = @(Get-Leftovers $root)
  Check ($left.Count -eq 0) ('安装目录有残留: ' + ($left -join ', '))
  if (-not $AllowCmdNew) { Check (-not (Test-Path -LiteralPath (Join-Path $root 'update.cmd.new'))) '残留 update.cmd.new' }
  $tmpLeft = @(Get-ChildItem -LiteralPath $FakeTemp -Force | Where-Object { $_.Name -like 'helium_update_*' })
  Check ($tmpLeft.Count -eq 0) ('TEMP 里出现 helium_update_*: ' + (($tmpLeft | Select-Object -ExpandProperty Name) -join ', '))
}
function Assert-Version {
  param([string]$root, [string]$tag)
  $markers = @(Get-ChildItem -LiteralPath $root -File -Force | Where-Object { $_.Name -match '^\d+(\.\d+)*\+\d+(\.\d+)*$' } | Select-Object -ExpandProperty Name)
  Check (($markers.Count -eq 1) -and ($markers[0] -eq $tag)) ('版本标记应为 ' + $tag + '，实际: ' + ($markers -join ', '))
  $build = Join-Path $root 'App\build.txt'
  Check ((Test-Path -LiteralPath $build) -and ([IO.File]::ReadAllText($build) -eq $tag)) ('App 版本应为 ' + $tag)
  foreach ($f in @('chrome.exe', 'chrome++.ini', 'version.dll')) { Check (Test-Path -LiteralPath (Join-Path $root ('App\' + $f))) ('App 缺 ' + $f) }
  foreach ($d in @('Data', 'Cache')) {
    $s = Join-Path $root ($d + '\sentinel.txt')
    Check ((Test-Path -LiteralPath $s) -and ([IO.File]::ReadAllText($s) -eq $d)) ($d + ' 被改动')
  }
}
function Test-Bytes { param([string]$p, [byte[]]$b)
  if (-not (Test-Path -LiteralPath $p)) { return $false }
  $c = [IO.File]::ReadAllBytes($p)
  return ($c.Length -eq $b.Length) -and ([Convert]::ToBase64String($c) -eq [Convert]::ToBase64String($b))
}
function Assert-Scripts {
  param([string]$root, [byte[]]$Cmd, [byte[]]$Ps1, [string]$what)
  Check (Test-Bytes (Join-Path $root 'update.ps1') $Ps1) ('update.ps1 应为' + $what)
  Check (Test-Bytes (Join-Path $root 'update.cmd') $Cmd) ('update.cmd 应为' + $what)
}
function Get-Snapshot {
  param([string]$root)
  return (@(Get-ChildItem -LiteralPath $root -Recurse -Force | ForEach-Object {
    $_.FullName.Substring($root.Length) + '|' + $(if ($_.PSIsContainer) { 'D' } else { $_.Length })
  }) | Sort-Object) -join "`n"
}
function Set-OldTimes {
  param([string]$dir)
  $t = (Get-Date).AddDays(-2)
  foreach ($i in @(Get-ChildItem -LiteralPath $dir -Recurse -Force)) { $i.CreationTime = $t; $i.LastWriteTime = $t }
  $d = Get-Item -LiteralPath $dir -Force; $d.CreationTime = $t; $d.LastWriteTime = $t
}
function New-Residue {
  param([string]$path, [switch]$WithApp, [string]$tag = $OldTag)
  [void][IO.Directory]::CreateDirectory($path)
  if ($WithApp) { Write-AppFiles $path $tag } else { [IO.File]::WriteAllBytes((Join-Path $path 'blob.bin'), (New-Object byte[] 65536)) }
}

Write-Host ('沙箱: ' + $SandboxRoot)
Write-Host ('TEMP: ' + $FakeTemp)

# ================= 覆盖矩阵 =================
Test-Case '成功更新（直接运行引擎）' {
  $c = New-CaseDir 'success'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c) }
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Assert-Version $root $NewTag
  Assert-Clean $root
  Assert-Scripts $root $PkgCmd $PkgPs1 '新包版本（无加载器在运行时直接替换）'
  Check ($r.Out -match '更新成功') '输出缺少"更新成功"'
}

Test-Case '坏 zip → 4' {
  $c = New-CaseDir 'bad-zip'
  $root = New-Install $c
  $zip = Join-Path $c ('helium_' + $NewTag + '_x64-windows.zip')
  [IO.File]::WriteAllBytes($zip, [byte[]](1..200 | ForEach-Object { 7 }))
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = $zip }
  Check ($r.Code -eq 4) ('退出码应为 4，实际 ' + $r.Code)
  Assert-Version $root $OldTag; Assert-Clean $root
  Assert-Scripts $root $RepoCmd $RepoPs1 '原版本'
}

Test-Case '新包缺 version.dll → 4' {
  $c = New-CaseDir 'missing-file'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c -Omit 'version.dll') }
  Check ($r.Code -eq 4) ('退出码应为 4，实际 ' + $r.Code)
  Check ($r.Out -match 'version\.dll') '输出应提到 version.dll'
  Assert-Version $root $OldTag; Assert-Clean $root
}

Test-Case 'mock zip 不存在（工作目录已建后 Fail）→ 3' {
  $c = New-CaseDir 'zip-missing'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (Join-Path $c 'nope.zip') }
  Check ($r.Code -eq 3) ('退出码应为 3，实际 ' + $r.Code)
  Assert-Version $root $OldTag; Assert-Clean $root
}

Test-Case 'HUP_INJECT_SWAP_FAIL 回滚 → 6' {
  $c = New-CaseDir 'swap-fail'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c); HUP_INJECT_SWAP_FAIL = '1' }
  Check ($r.Code -eq 6) ('退出码应为 6，实际 ' + $r.Code)
  Check ($r.Out -match '已回滚') '输出缺少"已回滚"'
  Assert-Version $root $OldTag; Assert-Clean $root
  Assert-Scripts $root $RepoCmd $RepoPs1 '原版本（失败时不自更新）'
}

Test-Case '用户取消下载 → 1' {
  $c = New-CaseDir 'cancel'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c); HUP_AUTO_ANSWER = 'no' }
  Check ($r.Code -eq 1) ('退出码应为 1，实际 ' + $r.Code)
  Assert-Version $root $OldTag; Assert-Clean $root
}

Test-Case '已是最新 → 2' {
  $c = New-CaseDir 'up-to-date'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $OldTag) }
  Check ($r.Code -eq 2) ('退出码应为 2，实际 ' + $r.Code)
  Assert-Version $root $OldTag; Assert-Clean $root
}

Test-Case 'check-only（经 update.cmd --check-only）→ 0，零副作用（残留也不清）' {
  $c = New-CaseDir 'check-only'
  $root = New-Install $c
  New-Residue (Join-Path $root ('.helium_update_work_' + (New-Guid32)))
  New-Residue (Join-Path $root ('App.bak_' + (New-Guid32))) -WithApp
  $legacy = Join-Path $FakeTemp ('helium_update_' + (New-Guid32)); New-Residue $legacy; Set-OldTimes $legacy
  $before = Get-Snapshot $root
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c) } -ViaCmd -CmdArgs '--check-only'
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Check ($r.Out -match '仅检测') '输出缺少"仅检测"'
  Check ((Get-Snapshot $root) -eq $before) '安装目录被改动'
  Check (Test-Path -LiteralPath $legacy) 'check-only 不应清扫 TEMP'
  Remove-Item -LiteralPath $legacy -Recurse -Force
}

# ================= 启动清扫 / 中断恢复 =================
Test-Case '中断交换恢复：App 不存在 + App.bak_* → 恢复，其余残留删除' {
  $c = New-CaseDir 'recover-missing'
  $root = New-Install $c
  [IO.Directory]::Move((Join-Path $root 'App'), (Join-Path $root ('App.bak_' + (New-Guid32))))
  New-Residue (Join-Path $root ('App.failed_' + (New-Guid32))) -WithApp -tag $NewTag
  New-Residue (Join-Path $root ('.helium_update_stage_' + (New-Guid32))) -WithApp -tag $NewTag
  $w = Join-Path $root ('.helium_update_work_' + (New-Guid32)); New-Residue $w
  (Get-Item -LiteralPath $w -Force).Attributes = 'Directory, Hidden'
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $OldTag) }
  Check ($r.Code -eq 2) ('退出码应为 2，实际 ' + $r.Code)
  Check ($r.Out -match '\[恢复\] 已恢复') '输出缺少恢复提示'
  Check ($r.Out -match '回收') '输出缺少回收空间提示'
  Assert-Version $root $OldTag; Assert-Clean $root
}

Test-Case '中断交换恢复：App 残缺（无 chrome.exe）+ App.bak_* → 恢复' {
  $c = New-CaseDir 'recover-broken'
  $root = New-Install $c
  [IO.Directory]::Move((Join-Path $root 'App'), (Join-Path $root ('App.bak_' + (New-Guid32))))
  [void][IO.Directory]::CreateDirectory((Join-Path $root 'App'))
  [IO.File]::WriteAllText((Join-Path $root 'App\half.txt'), 'partial')
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $OldTag) }
  Check ($r.Code -eq 2) ('退出码应为 2，实际 ' + $r.Code)
  Check (-not (Test-Path -LiteralPath (Join-Path $root 'App\half.txt'))) '残缺 App 未被换掉'
  Assert-Version $root $OldTag; Assert-Clean $root
}

Test-Case 'App 完好时删除陈旧 App.bak_*，然后正常更新' {
  $c = New-CaseDir 'stale-bak'
  $root = New-Install $c
  New-Residue (Join-Path $root ('App.bak_' + (New-Guid32))) -WithApp -tag '0.9.0+1.0.0'
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c) }
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Assert-Version $root $NewTag; Assert-Clean $root
}

Test-Case 'App 残缺且无可用备份：保留备份目录，不误删' {
  $c = New-CaseDir 'no-valid-bak'
  $root = New-Install $c
  Remove-Item -LiteralPath (Join-Path $root 'App\chrome.exe')
  $bak = Join-Path $root ('App.bak_' + (New-Guid32)); New-Residue $bak
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $OldTag) }
  Check ($r.Code -eq 2) ('退出码应为 2，实际 ' + $r.Code)
  Check (Test-Path -LiteralPath $bak) '无可用备份时不应删除 App.bak_*'
  Check ($r.Out -match '没有可用的 App\.bak_\* 备份') '输出缺少提示'
}

Test-Case '旧版 %TEMP% 残留清扫（TEMP 指向沙箱）' {
  $c = New-CaseDir 'legacy-temp'
  $root = New-Install $c
  $old1 = Join-Path $FakeTemp ('helium_update_' + (New-Guid32)); New-Residue $old1
  [void][IO.Directory]::CreateDirectory((Join-Path $old1 'extract\deep\er')); [IO.File]::WriteAllText((Join-Path $old1 'extract\deep\er\f.txt'), 'x')
  Set-OldTimes $old1
  $old2 = Join-Path $FakeTemp ('helium_update_' + (New-Guid32)); New-Residue $old2; Set-OldTimes $old2
  $fresh = Join-Path $FakeTemp ('helium_update_' + (New-Guid32)); New-Residue $fresh
  $other1 = Join-Path $FakeTemp 'helium_update_notaguid'; New-Residue $other1; Set-OldTimes $other1
  $other2 = Join-Path $FakeTemp ('helium_update_' + (New-Guid32) + '_x'); New-Residue $other2; Set-OldTimes $other2
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $OldTag) }
  Check ($r.Code -eq 2) ('退出码应为 2，实际 ' + $r.Code)
  Check (-not (Test-Path -LiteralPath $old1)) '旧残留 1 未删除'
  Check (-not (Test-Path -LiteralPath $old2)) '旧残留 2 未删除'
  Check (Test-Path -LiteralPath $fresh) '1 小时内的目录不应删除'
  Check (Test-Path -LiteralPath $other1) '不匹配 32 位 hex 的目录不应删除'
  Check (Test-Path -LiteralPath $other2) '带后缀的目录不应删除'
  Check ($r.Out -match '清除上次更新残留 2 个目录') '输出应报告删除 2 个目录'
  Check ($r.Out -match '跳过 1 个') '输出应报告跳过 1 个'
  foreach ($p in @($fresh, $other1, $other2)) { Remove-Item -LiteralPath $p -Recurse -Force }
}

# ================= 并发锁 =================
function Start-HeldEngine {
  param([string]$root, [string]$caseDir)
  Set-HupEnv @{ HUP_PACKAGE_ROOT = $root; HUP_RELEASE_JSON_PATH = (New-ReleaseJson $caseDir); HUP_ZIP_PATH = (New-PackageZip $caseDir); HUP_ARCH = 'x64' }
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $PS
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'update.ps1') + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = $Utf8
    $p = [System.Diagnostics.Process]::Start($psi)
  } finally { Set-HupEnv @{} }
  $p.StandardInput.WriteLine('y')   # 确认下载；随后停在"是否关闭这些进程"提示
  $deadline = (Get-Date).AddSeconds(60)
  $work = $null
  while (-not $work -and (Get-Date) -lt $deadline -and -not $p.HasExited) {
    Start-Sleep -Milliseconds 300
    $work = @(Get-ChildItem -LiteralPath $root -Directory -Force | Where-Object { $_.Name -like '.helium_update_work_*' })[0]
    if ($work -and (Test-Path -LiteralPath (Join-Path $work.FullName 'extract'))) {
      # 等解压结束（zip 被删除）再继续
      $zipLeft = @(Get-ChildItem -LiteralPath $work.FullName -Filter '*.zip' -Force)
      if ($zipLeft.Count -gt 0) { $work = $null }
    } else { $work = $null }
  }
  return [pscustomobject]@{ Proc = $p; Work = $work }
}
function Start-FakeChrome {
  param([string]$root)
  $exe = Join-Path $root 'App\chrome.exe'
  Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $exe -Force
  return Start-Process -FilePath $exe -ArgumentList '-n', '600', '127.0.0.1' -WindowStyle Hidden -PassThru
}

Test-Case '并发锁：A 持锁时 B 立即退出 6，且不清 A 的工作目录' {
  $c = New-CaseDir 'lock'
  $root = New-Install $c
  $chrome = Start-FakeChrome $root
  try {
    $a = Start-HeldEngine $root $c
    Check ($null -ne $a.Work) 'A 未在 60 秒内建好工作目录'
    if ($a.Work) {
      Check ([bool]($a.Work.Attributes -band [IO.FileAttributes]::Hidden)) '工作目录应为隐藏'
      $b = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip (New-CaseDir 'lock-b')) }
      Check ($b.Code -eq 6) ('B 退出码应为 6，实际 ' + $b.Code)
      Check ($b.Out -match '另一个更新进程') 'B 输出缺少锁冲突提示'
      Check (Test-Path -LiteralPath $a.Work.FullName) 'B 删掉了 A 的工作目录'
    }
    $a.Proc.StandardInput.WriteLine('n')   # 拒绝关闭浏览器 → 5
    if (-not $a.Proc.WaitForExit(30000)) { $a.Proc.Kill(); Check $false 'A 未退出' }
    $aOut = $a.Proc.StandardOutput.ReadToEnd(); $script:LastOut = $aOut
    Check ($a.Proc.ExitCode -eq 5) ('A 退出码应为 5，实际 ' + $a.Proc.ExitCode)
  } finally { Stop-Process -Id $chrome.Id -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500 }
  Assert-Clean $root
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $OldTag) }
  Check ($r.Code -eq 2) ('锁释放后再运行应为 2，实际 ' + $r.Code)
}

Test-Case '持锁进程被强杀：锁可重新获取，其工作目录由下次启动清扫回收' {
  $c = New-CaseDir 'killed'
  $root = New-Install $c
  $chrome = Start-FakeChrome $root
  try {
    $a = Start-HeldEngine $root $c
    Check ($null -ne $a.Work) 'A 未在 60 秒内建好工作目录'
    $a.Proc.Kill(); [void]$a.Proc.WaitForExit(10000)
  } finally { Stop-Process -Id $chrome.Id -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500 }
  Check (@(Get-Leftovers $root).Count -gt 0) '强杀后应有残留（前提不成立）'
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $OldTag) }
  Check ($r.Code -eq 2) ('退出码应为 2，实际 ' + $r.Code)
  Check ($r.Out -match '回收') '输出缺少回收提示'
  Assert-Clean $root
}

Test-Case '本便携目录有 chrome 在跑：只结束它（按路径），然后正常更新' {
  $c = New-CaseDir 'close-chrome'
  $root = New-Install $c
  $chrome = Start-FakeChrome $root
  try {
    $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c) }
    Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
    Check ($r.Out -match '检测到 1 个本便携浏览器进程') '应只检测到 1 个本便携进程（其它 chrome 不算）'
    $chrome.Refresh()
    Check ($chrome.HasExited) '本便携 chrome 应已被结束'
    Assert-Version $root $NewTag; Assert-Clean $root
  } finally { Stop-Process -Id $chrome.Id -Force -ErrorAction SilentlyContinue }
}

# ================= 自更新（cmd.exe 端到端） =================
Test-Case 'cmd.exe 端到端：新加载器运行中把自己替换为新包里的 update.cmd' {
  $c = New-CaseDir 'cmd-selfupdate'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c) } -ViaCmd
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Check ($r.Out -match 'update\.cmd 已更新为新版本') '加载器未报告替换'
  Check ($r.Out -notmatch '找不到批处理|cannot find the batch|不是内部或外部命令|is not recognized') ('cmd 报错/乱码: ' + $r.Out)
  Assert-Version $root $NewTag; Assert-Clean $root
  Assert-Scripts $root $PkgCmd $PkgPs1 '新包版本'
  # 替换后的新加载器本身可用
  $r2 = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c) } -ViaCmd
  Check ($r2.Code -eq 2) ('新加载器再次运行应为 2，实际 ' + $r2.Code)
}

Test-Case 'cmd.exe 端到端：不设 HUP_NO_PAUSE 时 pause 生效且退出码保留' {
  $c = New-CaseDir 'cmd-pause'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c); HUP_NO_PAUSE = $null } -ViaCmd -StdIn 'x'
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Check ($r.Out -match 'update\.cmd 已更新为新版本') '加载器未报告替换'
  Check ($r.Out -notmatch '找不到批处理|cannot find the batch') ('cmd 报错: ' + $r.Out)
  Assert-Scripts $root $PkgCmd $PkgPs1 '新包版本'
  $r2 = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c $NewTag); HUP_AUTO_ANSWER = 'no'; HUP_NO_PAUSE = $null } -ViaCmd -StdIn 'x'
  Check ($r2.Code -eq 2) ('退出码应为 2，实际 ' + $r2.Code)
}

Test-Case '过渡期：旧版加载器 + 新引擎 → 放 update.cmd.new 并提示手动改名' {
  $c = New-CaseDir 'old-loader'
  $root = New-Install $c -Cmd $OldCmd
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c) } -ViaCmd
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Check ($r.Out -match '旧版加载器') '缺少手动改名提示'
  Check ($r.Out -notmatch '找不到批处理|cannot find the batch') ('cmd 报错: ' + $r.Out)
  Check (Test-Bytes (Join-Path $root 'update.cmd') $OldCmd) '旧加载器运行中不应被覆盖'
  Check (Test-Bytes (Join-Path $root 'update.cmd.new') $PkgCmd) 'update.cmd.new 内容不对'
  Check (Test-Bytes (Join-Path $root 'update.ps1') $PkgPs1) 'update.ps1 应已更新'
  Assert-Version $root $NewTag; Assert-Clean $root -AllowCmdNew
}

Test-Case '新包脚本未通过校验（cmd 为 LF）→ App 照常更新，脚本保持原样' {
  $c = New-CaseDir 'bad-scripts'
  $root = New-Install $c
  $lfCmd = $Utf8.GetBytes($RepoCmdText.Replace("`r`n", "`n"))
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c -Cmd $lfCmd) }
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Check ($r.Out -match '未通过校验') '缺少校验失败提示'
  Assert-Version $root $NewTag; Assert-Clean $root
  Assert-Scripts $root $RepoCmd $RepoPs1 '原版本'
}

Test-Case '新包 ps1 语法错误 → 脚本保持原样' {
  $c = New-CaseDir 'bad-ps1'
  $root = New-Install $c
  $badPs1 = Join-Bytes $PkgPs1 "function Broken {`r`n"
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c -Ps1 $badPs1) }
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Check ($r.Out -match '语法错误') '缺少语法错误提示'
  Assert-Scripts $root $RepoCmd $RepoPs1 '原版本'
}

Test-Case '新包修订号与已安装相同 → 不替换脚本' {
  $c = New-CaseDir 'same-rev'
  $root = New-Install $c
  $sameRevPs1 = Join-Bytes $RepoPs1 ("# same revision, different bytes`r`n")
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c -Ps1 $sameRevPs1) }
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Assert-Version $root $NewTag; Assert-Clean $root
  Assert-Scripts $root $RepoCmd $RepoPs1 '原版本'
}

Test-Case '新包里是自更新之前的旧脚本（无修订号）→ 不降级' {
  $c = New-CaseDir 'no-downgrade'
  $root = New-Install $c
  $r = Invoke-Engine $root @{ HUP_RELEASE_JSON_PATH = (New-ReleaseJson $c); HUP_ZIP_PATH = (New-PackageZip $c -Cmd $OldCmd -Ps1 $OldPs1) } -ViaCmd
  Check ($r.Code -eq 0) ('退出码应为 0，实际 ' + $r.Code)
  Check ($r.Out -match '较旧') '缺少"较旧"提示'
  Assert-Version $root $NewTag; Assert-Clean $root
  Assert-Scripts $root $RepoCmd $RepoPs1 '原版本'
}

# ---------- 汇总 ----------
$failed = @($script:Results | Where-Object { -not $_.Ok })
Write-Host ''
Write-Host ('共 ' + $script:Results.Count + ' 项，失败 ' + $failed.Count + ' 项。')
if ($failed.Count -eq 0 -and -not $Keep) {
  Remove-Item -LiteralPath $SandboxRoot -Recurse -Force -ErrorAction SilentlyContinue
} else {
  Write-Host ('沙箱保留在: ' + $SandboxRoot)
}
if ($failed.Count -gt 0) { exit 1 }
exit 0
