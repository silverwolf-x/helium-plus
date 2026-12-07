# encoding: utf-8
## update.ps1 — Helium portable self-updater (production engine)
## 由 update.cmd 载入；也可由测试直接调用（用 HUP_* 环境变量注入 mock）。
##
## 原则：
##   1. 只替换 App/、根目录版本标记，以及 App 更新成功后的 update.ps1 / update.cmd（自更新）；
##      Data/、Cache/、其它根文件一律不动。
##   2. 工作目录放在安装根目录下（$Root\.helium_update_work_<guid>，隐藏），与 App 同卷：
##      下载、解压都在这里，新 App 用同卷 Directory.Move 原子装入；不复制、不用 %TEMP%。
##   3. 任何一步失败都回滚旧 App 并保留旧版本标记；绝不把当前安装弄成半残状态。
##   4. 工作目录由顶层 finally 在所有退出路径（成功 / Fail / 异常 / Ctrl+C / 回滚）删除；
##      进程被强杀等 finally 来不及执行的残留，由下次运行启动时的清扫回收。
##   5. 同一安装目录同时只允许一个更新进程（按 Root 路径哈希的命名 Mutex）。
##   6. 只关闭"本便携目录 App 下"的 chrome 进程，绝不动系统 Chrome。
##   7. 自更新：仅当新包的 $UPDATER_REVISION 大于已安装的才替换（改 update.* 必须加一）。
##      update.ps1 已被 PowerShell 完整解析，可直接原子替换；update.cmd 正被 cmd.exe
##      按偏移逐行读取，运行中不能覆盖，引擎只放 update.cmd.new，由加载器末尾的括号块替换。
##   8. --check-only 不加锁、不清扫、不下载、不写盘。
##   9. 退出码：0 成功 / 1 用户取消 / 2 已是最新 / 3 网络·release·资产错误 /
##               4 校验(结构)错误 / 5 浏览器无法关闭 / 6 其他运行时错误(已回滚)

[CmdletBinding()]
param([switch]$CheckOnly)
$chk = $CheckOnly -or ($env:HUP_CHECK_ONLY -eq '1')

$Utf8Encoding = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $Utf8Encoding
$OutputEncoding = $Utf8Encoding

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$DEFAULT_REPO = 'silverwolf-x/helium-plus'
# 更新器修订号：改动 update.cmd 或 update.ps1 时必须加一。已安装副本只在新包修订号
# 更大时才自更新（防止被旧 release 里的旧脚本降级）。
$UPDATER_REVISION = 1
$PREF_ARCH = switch ($env:PROCESSOR_ARCHITECTURE) { 'AMD64' { 'x64' }; 'ARM64' { 'arm64' }; default { '' } }

# 由顶层 finally 负责释放 / 删除
$script:WorkDir = $null
$script:UpdateLock = $null

function Log { param([string]$m) Write-Host $m }
# exit 在 PS 5.1 里会先执行外层所有 finally（已实测），所以 Fail 之后工作目录照样会被清理。
function Fail { param([int]$code, [string]$m) Write-Host ('[!] ' + $m); exit $code }
function Confirm-Yes {
  param([string]$prompt)
  if ($env:HUP_SKIP_PROMPTS -eq '1') { return ($env:HUP_AUTO_ANSWER -ne 'no') }
  $a = Read-Host $prompt
  # Empty input (just Enter) defaults to yes.
  if ($null -eq $a -or $a.Trim() -eq '') { return $true }
  return ($a.Trim().ToLowerInvariant() -in @('y','yes'))
}
function Compare-Version {
  param([string]$a, [string]$b)
  $a = ($a -split '\+')[0]; $b = ($b -split '\+')[0]
  $pa = $a.Split('.'); $pb = $b.Split('.')
  $n = [Math]::Max($pa.Length, $pb.Length)
  for ($i=0; $i -lt $n; $i++) {
    $va = 0L; $vb = 0L
    if ($i -lt $pa.Length) { $va = [long]$pa[$i] }
    if ($i -lt $pb.Length) { $vb = [long]$pb[$i] }
    if ($va -gt $vb) { return 1 }
    if ($va -lt $vb) { return -1 }
  }
  return 0
}
function Convert-Tag { param([string]$t) if ($t.StartsWith('v')) { return $t.Substring(1) }; return $t }
function New-Guid32 { return [guid]::NewGuid().ToString('N') }
function Test-SamePath {
  param([string]$a, [string]$b)
  if (-not $a -or -not $b) { return $false }
  $fa = [IO.Path]::GetFullPath($a).TrimEnd('\', '/')
  $fb = [IO.Path]::GetFullPath($b).TrimEnd('\', '/')
  return [string]::Equals($fa, $fb, [StringComparison]::OrdinalIgnoreCase)
}

# ---------- 文件系统工具 ----------
function Format-Size {
  param([long]$b)
  if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
  if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
  return ('{0:N0} KB' -f ($b / 1KB))
}
function Get-TreeSize {
  param([string]$p)
  try {
    $s = (Get-ChildItem -LiteralPath $p -Recurse -Force -File -ErrorAction SilentlyContinue |
      Measure-Object -Property Length -Sum).Sum
    if ($s) { return [long]$s }
  } catch {}
  return 0L
}
# 删除目录树。用 Directory.Delete：遇到重解析点只删链接、不递归进目标
# （PS 5.1 的 Remove-Item -Recurse 会穿透 junction）。失败时清只读位后重试，最终返回是否删净。
function Remove-Tree {
  param([string]$p)
  for ($i = 1; $i -le 3; $i++) {
    if (-not (Test-Path -LiteralPath $p)) { return $true }
    try {
      [IO.Directory]::Delete($p, $true)
    } catch {
      try {
        Get-ChildItem -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue |
          Where-Object { $_.Attributes -band [IO.FileAttributes]::ReadOnly } |
          ForEach-Object { $_.Attributes = $_.Attributes -band (-bnot [IO.FileAttributes]::ReadOnly) }
      } catch {}
      Start-Sleep -Milliseconds (300 * $i)
    }
  }
  return -not (Test-Path -LiteralPath $p)
}
# 同目录原子替换文件（ReplaceFile）；目标不存在或文件系统不支持时退回 Move。
function Install-FileAtomic {
  param([string]$tmp, [string]$dst)
  if (Test-Path -LiteralPath $dst -PathType Leaf) {
    try { [IO.File]::Replace($tmp, $dst, [NullString]::Value); return } catch {}
    Move-Item -LiteralPath $tmp -Destination $dst -Force
  } else {
    [IO.File]::Move($tmp, $dst)
  }
}

# ---------- 单实例锁 ----------
function Enter-UpdateLock {
  $key = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/').ToLowerInvariant()
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $hash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key)) | ForEach-Object { $_.ToString('x2') }) }
  finally { $sha.Dispose() }
  $name = 'HeliumPlusUpdater_' + $hash.Substring(0, 32)
  try { $m = New-Object System.Threading.Mutex($false, ('Global\' + $name)) }
  catch { $m = New-Object System.Threading.Mutex($false, ('Local\' + $name)) }
  $got = $false
  try { $got = $m.WaitOne(0) }
  catch {
    # 上一个持锁进程被强杀：锁已归我们，残留交给启动清扫。
    $ex = $_.Exception
    while ($ex -and -not ($ex -is [System.Threading.AbandonedMutexException])) { $ex = $ex.InnerException }
    if ($ex) { $got = $true } else { throw }
  }
  if (-not $got) {
    $m.Dispose()
    Fail 6 '另一个更新进程正在处理这个便携目录，请等它结束后再运行。'
  }
  $script:UpdateLock = $m
}
function Exit-UpdateLock {
  if (-not $script:UpdateLock) { return }
  try { $script:UpdateLock.ReleaseMutex() } catch {}
  try { $script:UpdateLock.Dispose() } catch {}
  $script:UpdateLock = $null
}
function Clear-WorkDir {
  if (-not $script:WorkDir) { return }
  if (-not (Remove-Tree $script:WorkDir)) {
    Write-Host ('[!] 工作目录未能完全删除，下次运行更新时会自动清理: ' + $script:WorkDir)
  }
  $script:WorkDir = $null
}

# ---------- 启动清扫（仅非 check-only、且已持锁） ----------
function Invoke-StartupSweep {
  $appPath = Join-Path $Root 'App'
  $rootDirs = @(Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue)
  $baks = @($rootDirs | Where-Object { $_.Name -match '^App\.bak_[0-9a-f]{32}$' })
  $appOk = Test-Path -LiteralPath (Join-Path $appPath 'chrome.exe') -PathType Leaf

  # A. 上次交换中断（App 不存在或缺 chrome.exe 而备份还在）：先恢复，绝不直接删备份。
  if (-not $appOk -and $baks.Count -gt 0) {
    $cand = @($baks | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'chrome.exe') -PathType Leaf } |
      Sort-Object LastWriteTime -Descending)[0]
    if ($cand) {
      Log ('[恢复] 上次更新在替换 App 时中断，正在用备份恢复: ' + $cand.Name)
      try {
        if (Test-Path -LiteralPath $appPath) {
          # 残缺的 App 先挪开，下面按 App.failed_* 规则删除
          [IO.Directory]::Move($appPath, (Join-Path $Root ('App.failed_' + (New-Guid32))))
        }
        [IO.Directory]::Move($cand.FullName, $appPath)
      } catch {
        Fail 6 ('自动恢复失败，请手动把 "' + $cand.FullName + '" 改名为 App 后重试: ' + $_.Exception.Message)
      }
      $appOk = $true
      Log '[恢复] 已恢复到中断前的 App。'
      $rootDirs = @(Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue)
      $baks = @($rootDirs | Where-Object { $_.Name -match '^App\.bak_[0-9a-f]{32}$' })
    } else {
      Log '[!] App 缺少 chrome.exe，且没有可用的 App.bak_* 备份；保留现有备份目录，继续。'
    }
  }

  # B. 安装目录内的残留
  $targets = @($rootDirs | Where-Object { $_.Name -match '^(\.helium_update_(work|stage)_|App\.failed_)[0-9a-f]{32}$' })
  if ($appOk) { $targets += $baks }

  # C. 旧版更新器留在 %TEMP% 的工作目录。不受锁保护（旧版不拿锁），1 小时内有动静的视为可能仍在使用，跳过。
  $tempDir = [IO.Path]::GetTempPath()
  $recent = (Get-Date).AddHours(-1)
  $skippedTemp = 0
  foreach ($d in @(Get-ChildItem -LiteralPath $tempDir -Directory -Force -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match '^helium_update_[0-9a-f]{32}$' })) {
    $busy = ($d.CreationTime -gt $recent) -or ($d.LastWriteTime -gt $recent)
    if (-not $busy) {
      foreach ($c in @(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue)) {
        if ($c.CreationTime -gt $recent -or $c.LastWriteTime -gt $recent) { $busy = $true; break }
      }
    }
    if ($busy) { $skippedTemp++ } else { $targets += $d }
  }

  $freed = 0L; $removed = 0; $failed = 0
  foreach ($t in $targets) {
    $size = Get-TreeSize $t.FullName
    if (Remove-Tree $t.FullName) { $freed += $size; $removed++ }
    else {
      $failed++
      # 部分删除也算回收了一部分
      $freed += [Math]::Max(0L, $size - (Get-TreeSize $t.FullName))
      Log ('[清理] 无法完全删除（可能被占用），下次再试: ' + $t.FullName)
    }
  }
  if ($removed -gt 0 -or $failed -gt 0) {
    Log ('[清理] 清除上次更新残留 ' + $removed + ' 个目录，回收 ' + (Format-Size $freed) + '。')
  }
  if ($skippedTemp -gt 0) {
    Log ('[清理] 跳过 ' + $skippedTemp + ' 个 1 小时内仍有改动的旧版临时目录（' + $tempDir + '）。')
  }
}

# ---------- 更新器自更新（仅在 App 替换成功之后） ----------
function Test-CmdBytes {
  param([byte[]]$b)
  if ($b.Length -eq 0) { return 'update.cmd 为空' }
  if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return 'update.cmd 带 UTF-8 BOM（cmd.exe 会读错第一行）' }
  $crlf = 0
  for ($i = 0; $i -lt $b.Length; $i++) {
    if ($b[$i] -eq 0x0A) {
      if ($i -eq 0 -or $b[$i - 1] -ne 0x0D) { return 'update.cmd 含 LF 换行（cmd.exe 需要 CRLF）' }
      $crlf++
    } elseif ($b[$i] -eq 0x0D -and ($i + 1 -ge $b.Length -or $b[$i + 1] -ne 0x0A)) {
      return 'update.cmd 含孤立 CR'
    }
  }
  if ($crlf -eq 0) { return 'update.cmd 没有 CRLF 换行' }
  return $null
}
function Test-Ps1File {
  param([string]$p)
  if ((Get-Item -LiteralPath $p).Length -eq 0) { return 'update.ps1 为空' }
  $tokens = $null; $errs = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
  if ($errs -and $errs.Count -gt 0) { return ('update.ps1 语法错误: ' + $errs[0].Message) }
  return $null
}
function Test-SameContent {
  param([string]$p, [byte[]]$b)
  if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $false }
  $cur = [IO.File]::ReadAllBytes($p)
  if ($cur.Length -ne $b.Length) { return $false }
  for ($i = 0; $i -lt $b.Length; $i++) { if ($cur[$i] -ne $b[$i]) { return $false } }
  return $true
}
# 读脚本里的 $UPDATER_REVISION；文件不存在或没有这一行（自更新之前的旧脚本）记为 0。
function Get-UpdaterRevision {
  param([string]$p)
  if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return 0 }
  $m = [regex]::Match([IO.File]::ReadAllText($p), '(?m)^\$UPDATER_REVISION\s*=\s*(\d+)')
  if ($m.Success) { return [int]$m.Groups[1].Value }
  return 0
}
function Update-UpdaterScripts {
  param([string]$pkgRoot)
  try {
    $srcPs1 = Join-Path $pkgRoot 'update.ps1'
    $srcCmd = Join-Path $pkgRoot 'update.cmd'
    $dstPs1 = Join-Path $Root 'update.ps1'
    $dstCmd = Join-Path $Root 'update.cmd'
    if (-not (Test-Path -LiteralPath $srcPs1 -PathType Leaf) -or -not (Test-Path -LiteralPath $srcCmd -PathType Leaf)) {
      Log '[脚本] 新包不含 update.ps1 / update.cmd，保留当前更新器。'
      return
    }
    # 修订号单调递增才替换：现存 release 包里还是没有修订号的旧脚本（视为 0），
    # 按"内容不同就替换"会把刚部署的新脚本降级回去，自更新能力随之丢失。
    $pkgRev = Get-UpdaterRevision $srcPs1
    $curRev = Get-UpdaterRevision $dstPs1
    if ($pkgRev -le $curRev) {
      if ($pkgRev -lt $curRev) { Log ('[脚本] 新包里的更新器较旧（修订 ' + $pkgRev + ' < 当前 ' + $curRev + '），保留当前版本。') }
      return
    }
    # 两个脚本是一对：都通过校验才动，任一不过则都不动。
    $ps1Bytes = [IO.File]::ReadAllBytes($srcPs1)
    $cmdBytes = [IO.File]::ReadAllBytes($srcCmd)
    $problems = @(@((Test-Ps1File $srcPs1), (Test-CmdBytes $cmdBytes)) | Where-Object { $_ })
    if ($problems.Count -gt 0) {
      Log ('[!] 新包里的更新器脚本未通过校验，保留当前版本: ' + ($problems -join '；'))
      return
    }
    # 只更新安装目录里已有的更新器文件，不替用户补回删掉的文件。
    $doPs1 = (Test-Path -LiteralPath $dstPs1 -PathType Leaf) -and -not (Test-SameContent $dstPs1 $ps1Bytes)
    $doCmd = (Test-Path -LiteralPath $dstCmd -PathType Leaf) -and -not (Test-SameContent $dstCmd $cmdBytes)
    if (-not $doPs1 -and -not $doCmd) { return }

    # 临时文件写在同卷工作目录里，失败时随工作目录一起清掉。
    if ($doPs1) {
      $tmp = Join-Path $script:WorkDir 'update.ps1.tmp'
      [IO.File]::WriteAllBytes($tmp, $ps1Bytes)
      Install-FileAtomic $tmp $dstPs1
      Log '[脚本] update.ps1 已更新。'
    }
    if ($doCmd) {
      $tmp = Join-Path $script:WorkDir 'update.cmd.tmp'
      [IO.File]::WriteAllBytes($tmp, $cmdBytes)
      $pending = $dstCmd + '.new'
      if (Test-SamePath $env:HUP_CMD_SELF $dstCmd) {
        # 新版加载器正在运行这份 update.cmd：交给它在末尾的括号块里替换。
        Install-FileAtomic $tmp $pending
        Log '[脚本] update.cmd 新版本已就绪，本窗口结束前由加载器替换。'
      } elseif (-not $env:HUP_CMD_SELF -and (Test-SamePath $env:HUP_SCRIPT_DIR $Root)) {
        # 旧版加载器（不认识 update.cmd.new）正在运行：不能覆盖，只能请用户手动改名一次。
        Install-FileAtomic $tmp $pending
        Log ('[脚本] 当前 update.cmd 是旧版加载器，无法自动替换。请关闭本窗口后，把 update.cmd.new 改名为 update.cmd（覆盖旧文件）。')
      } else {
        # 没有加载器在读这个文件（例如直接用 PowerShell 运行）：直接原子替换。
        Install-FileAtomic $tmp $dstCmd
        Log '[脚本] update.cmd 已更新。'
      }
    }
  } catch {
    Write-Host ('[!] 更新器自更新失败（浏览器本身已更新成功）: ' + $_.Exception.Message)
  }
}

function Invoke-Update {
  $repoArg = $env:HUP_REPO
  if (-not $repoArg) { $repoArg = $DEFAULT_REPO }
  if ($repoArg -match '^https://github\.com/') { $repoArg = $repoArg.Substring(19).TrimEnd('/') }
  if ($repoArg -notmatch '^[^/]+/[^/]+$') { Fail 6 ('无法解析 GitHub 仓库地址: ' + $repoArg) }
  $Repo = $repoArg

  $rootArg = $env:HUP_PACKAGE_ROOT
  if (-not $rootArg) {
    $rootArg = $env:HUP_SCRIPT_DIR
    if (-not $rootArg) { Fail 6 '脚本目录未提供：请用 update.cmd 运行' }
  }
  if (-not (Test-Path -LiteralPath $rootArg -PathType Container)) { Fail 6 ('目录不存在: ' + $rootArg) }
  # 绝对路径：后面的 .NET 文件 API 不认 PowerShell 的当前位置
  $script:Root = (Get-Item -LiteralPath $rootArg -Force).FullName

  # ---------- 0. 加锁 + 清扫上次残留（check-only 不做） ----------
  if (-not $chk) {
    Enter-UpdateLock
    Invoke-StartupSweep
  }

  # ---------- 1. 本地版本（根目录标记文件） ----------
  $markers = @(Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\d+(\.\d+)*\+\d+(\.\d+)*$' } |
    Select-Object -ExpandProperty Name)
  if (-not $markers) { Fail 4 ('未找到本地版本标记（根目录应有一个形如 0.15.7.1+1.18.2 的文件）。请确认 update.cmd 放在便携目录根目录。') }
  if ($markers.Count -gt 1) { Fail 4 ('检测到多个本地版本标记，无法确认当前版本: ' + ($markers -join ', ')) }
  $LocalTag = $markers[0]
  Log ('本地版本 : ' + $LocalTag)

  # ---------- 2. 最新 Release ----------
  $DownloadHeaders = @{ 'User-Agent' = 'helium-updater/1.0' }
  Log ('更新源   : ' + $Repo)
  if ($env:HUP_RELEASE_JSON_PATH) {
    $relJson = $env:HUP_RELEASE_JSON_PATH
    if (-not (Test-Path -LiteralPath $relJson)) { Fail 3 ('mock release 文件不存在: ' + $relJson) }
    $Release = Get-Content -LiteralPath $relJson -Raw -Encoding UTF8 | ConvertFrom-Json
  } else {
    try {
      $latestPage = Invoke-WebRequest -Uri ('https://github.com/' + $Repo + '/releases/latest') -UseBasicParsing -Headers $DownloadHeaders
      $finalUri = $null
      if ($latestPage.BaseResponse.ResponseUri) {
        $finalUri = $latestPage.BaseResponse.ResponseUri.AbsoluteUri
      } elseif ($latestPage.BaseResponse.RequestMessage.RequestUri) {
        $finalUri = $latestPage.BaseResponse.RequestMessage.RequestUri.AbsoluteUri
      }
      if (-not $finalUri) {
        $tagLink = @($latestPage.Links | Where-Object { $_.href -match '/releases/tag/' } | Select-Object -First 1)[0]
        if ($tagLink) { $finalUri = 'https://github.com' + $tagLink.href }
      }
      $tagMatch = [regex]::Match([string]$finalUri, '/releases/tag/(.+)$')
      if (-not $tagMatch.Success) { throw '无法从 Release 页面解析最新版本地址' }
      $rawTag = [Uri]::UnescapeDataString($tagMatch.Groups[1].Value)
      $pageTag = Convert-Tag $rawTag
      $pageAssets = @()
      foreach ($pageArch in @('x64','arm64')) {
        $pageName = 'helium_' + $pageTag + '_' + $pageArch + '-windows.zip'
        $pageAssets += [pscustomobject]@{
          name = $pageName
          browser_download_url = 'https://github.com/' + $Repo + '/releases/download/' + [Uri]::EscapeDataString($rawTag) + '/' + [Uri]::EscapeDataString($pageName)
        }
      }
      $Release = [pscustomobject]@{ tag_name = $rawTag; assets = $pageAssets }
    } catch {
      Fail 3 ('获取最新 release 页面失败: ' + $_.Exception.Message)
    }
  }
  if (-not $Release -or -not $Release.tag_name) { Fail 3 'release 信息缺少 tag_name' }
  $LatestTag = Convert-Tag $Release.tag_name
  Log ('最新版本 : ' + $LatestTag)

  # ---------- 3. 选择资产 ----------
  $Arch = $env:HUP_ARCH
  if (-not $Arch) {
    if (-not $PREF_ARCH) { Fail 3 ('不支持的 CPU 架构: ' + $env:PROCESSOR_ARCHITECTURE) }
    $Arch = $PREF_ARCH
  }
  $AssetNames = @(
    'helium_' + $LatestTag + '_' + $Arch + '-windows.zip'
    'helium_' + $LatestTag + '_' + $Arch + '_windows.zip'
  )
  $Asset = @($Release.assets | Where-Object { $_.name -in $AssetNames })[0]
  if ($Asset) { $AssetName = $Asset.name }
  if (-not $Asset) { Fail 3 ('最新 release 中没有找到匹配资产: ' + ($AssetNames -join ' 或 ') + '（可用: ' + ((@($Release.assets.name) -join ', ')) + ')' ) }
  Log ('匹配资产 : ' + $AssetName)

  # ---------- 4. 版本比较 ----------
  $cmp = Compare-Version $LocalTag $LatestTag
  if ($cmp -ge 0) { Log ('本机已是最新（' + $LocalTag + '），无需更新。'); exit 2 }
  if ($chk) { Log ('[检测] 本地 ' + $LocalTag + ' → 最新 ' + $LatestTag + '（仅检测，未下载未修改）'); exit 0 }
  Log ('[更新] ' + $LocalTag + ' → ' + $LatestTag)

  # ---------- 5. 确认下载 ----------
  if (-not (Confirm-Yes ('发现新版本 ' + $LatestTag + '，是否下载并更新？(Y/n)'))) { Fail 1 '用户取消下载。' }

  # ---------- 6. 下载 + 解压 + 结构校验（工作目录与 App 同卷，不触碰当前安装） ----------
  $script:WorkDir = Join-Path $Root ('.helium_update_work_' + (New-Guid32))
  try {
    $wd = [IO.Directory]::CreateDirectory($script:WorkDir)
    $wd.Attributes = $wd.Attributes -bor [IO.FileAttributes]::Hidden
  } catch { Fail 6 ('创建工作目录失败: ' + $_.Exception.Message) }
  $zipPath = Join-Path $script:WorkDir $AssetName
  if ($env:HUP_ZIP_PATH) {
    Log ('使用本地压缩包: ' + $env:HUP_ZIP_PATH)
    if (-not (Test-Path -LiteralPath $env:HUP_ZIP_PATH)) { Fail 3 ('mock 压缩包不存在: ' + $env:HUP_ZIP_PATH) }
    [IO.File]::Copy((Get-Item -LiteralPath $env:HUP_ZIP_PATH).FullName, $zipPath, $true)
  } else {
    Log ('下载中: ' + $Asset.browser_download_url)
    try { Invoke-WebRequest -Uri $Asset.browser_download_url -OutFile $zipPath -UseBasicParsing -Headers $DownloadHeaders }
    catch { Fail 3 ('下载失败: ' + $_.Exception.Message) }
  }

  $extractDir = Join-Path $script:WorkDir 'extract'
  [void][IO.Directory]::CreateDirectory($extractDir)
  try {
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
      # 先估算解压所需空间：zip 与 App 同盘，空间不够就别开始写。
      $need = 0L
      foreach ($entry in $zip.Entries) { $need += $entry.Length }
      $free = -1L
      try { $free = (New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot($Root))).AvailableFreeSpace } catch {}
      if ($free -ge 0 -and $free -lt ($need + 100MB)) {
        Fail 6 ('磁盘空间不足：解压需要约 ' + (Format-Size $need) + '，' + [IO.Path]::GetPathRoot($Root) + ' 仅剩 ' + (Format-Size $free) + '。')
      }
      $destPrefix = [IO.Path]::GetFullPath($extractDir).TrimEnd('\') + '\'
      foreach ($entry in $zip.Entries) {
        $cand = [IO.Path]::GetFullPath((Join-Path $destPrefix $entry.FullName))
        if (-not $cand.StartsWith($destPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
          Fail 4 ('压缩包含非法路径，已拒绝: ' + $entry.FullName)
        }
        # 目录条目：Linux zip 用 "x/"，Windows 上 .NET / Compress-Archive 打的包用 "x\"
        if ([string]::IsNullOrEmpty($entry.Name)) { [void][IO.Directory]::CreateDirectory($cand); continue }
        $parent = Split-Path -Parent $cand
        if ($parent) { [void][IO.Directory]::CreateDirectory($parent) }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $cand, $true)
      }
    } finally { $zip.Dispose() }
  } catch { Fail 4 ('解压失败（压缩包可能损坏）: ' + $_.Exception.Message) }
  # 解压完立刻删 zip，压低峰值占用
  try { Remove-Item -LiteralPath $zipPath -Force } catch {}

  # 定位包根：最浅的含 App\chrome.exe 的目录
  $packageRoot = $null
  foreach ($d in @(Get-ChildItem -LiteralPath $extractDir -Directory -Recurse -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length })) {
    if (Test-Path -LiteralPath (Join-Path $d.FullName 'App\chrome.exe')) { $packageRoot = $d.FullName; break }
  }
  if (-not $packageRoot -and (Test-Path -LiteralPath (Join-Path $extractDir 'App\chrome.exe'))) { $packageRoot = $extractDir }
  if (-not $packageRoot) { Fail 4 '压缩包内未找到 App\chrome.exe，结构不符合便携包。' }
  $newAppSrc = Join-Path $packageRoot 'App'
  foreach ($nf in @('chrome.exe','chrome++.ini','version.dll')) {
    if (-not (Test-Path -LiteralPath (Join-Path $newAppSrc $nf))) { Fail 4 ('新包缺少文件: ' + $nf) }
  }
  Log ('新包结构校验通过。')

  # ---------- 7. 确认关闭浏览器（仅本便携目录下的 chrome） ----------
  $procs = @(Get-PortableChrome)
  if ($procs.Count -gt 0) {
    Log ('检测到 ' + $procs.Count + ' 个本便携浏览器进程。需要关闭后才能替换。')
    if (-not (Confirm-Yes ('是否关闭这些进程以继续更新？(Y/n)'))) { Fail 5 '用户拒绝关闭浏览器，已退出。' }
    foreach ($p in $procs) { try { [void]$p.CloseMainWindow() } catch {}; Start-Sleep -Milliseconds 200 }
    $deadline = (Get-Date).AddSeconds(10)
    while ((@(Get-PortableChrome).Count -gt 0) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 400 }
    $still = @(Get-PortableChrome)
    if ($still.Count -gt 0) {
      if (-not (Confirm-Yes ('仍有 ' + $still.Count + ' 个进程未退出，是否强制结束？(Y/n)'))) { Fail 5 '浏览器仍在运行，已退出。' }
      foreach ($p in $still) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { Fail 5 ('无法强制结束进程 ' + $p.Id + ': ' + $_.Exception.Message) } }
      Start-Sleep -Seconds 2
      if (@(Get-PortableChrome).Count -gt 0) { Fail 5 '浏览器进程仍然存在，放弃更新。' }
    }
  } else { Log '未检测到本便携浏览器进程。' }

  # ---------- 8. 事务替换（同卷原子 rename + 回滚） ----------
  $appPath   = Join-Path $Root 'App'
  $backup    = Join-Path $Root ('App.bak_' + (New-Guid32))
  $oldMarker = Join-Path $Root $LocalTag
  $newMarker = Join-Path $Root $LatestTag
  $movedOld = $false; $installedNew = $false; $markerSwapped = $false
  try {
    # 8.1 旧 App 原子改名为备份
    if (Test-Path -LiteralPath $appPath) { [IO.Directory]::Move($appPath, $backup); $movedOld = $true }
    # 8.2 注入失败点（测试回滚）
    if ($env:HUP_INJECT_SWAP_FAIL -eq '1') { throw 'INJECTED_SWAP_FAILURE' }
    # 8.3 新 App 从同卷工作目录原子装入（Directory.Move 跨卷会直接报错，不会退化成复制）
    [IO.Directory]::Move($newAppSrc, $appPath); $installedNew = $true
    # 8.4 再次校验
    foreach ($nf in @('chrome.exe','chrome++.ini','version.dll')) {
      if (-not (Test-Path -LiteralPath (Join-Path $appPath $nf))) { throw ('装入后校验失败: ' + $nf) }
    }
    # 8.5 版本标记原子改名（任何时刻都只有一个标记）
    [IO.File]::Move($oldMarker, $newMarker); $markerSwapped = $true
  } catch {
    Write-Host ('[!] 更新失败: ' + $_.Exception.Message)
    # 回滚：只撤销确实做过的步骤。失败的新 App 挪进工作目录，随 finally 一起删除。
    try {
      if ($markerSwapped -and (Test-Path -LiteralPath $newMarker)) { [IO.File]::Move($newMarker, $oldMarker) }
      if ($installedNew -and (Test-Path -LiteralPath $appPath)) { [IO.Directory]::Move($appPath, (Join-Path $script:WorkDir 'App.failed')) }
      if ($movedOld -and (Test-Path -LiteralPath $backup)) { [IO.Directory]::Move($backup, $appPath) }
      Log '已回滚到更新前的版本。'
    } catch {
      Write-Host ('[!] 回滚失败，请手动检查（旧 App 备份: ' + $backup + '）: ' + $_.Exception.Message)
    }
    exit 6
  }

  # 8.6 收尾：删备份。删不掉不影响结果，下次启动清扫会处理。
  if ($movedOld -and -not (Remove-Tree $backup)) {
    Log ('[!] 旧版备份未能完全删除，下次运行更新时会自动清理: ' + $backup)
  }
  Log ('更新成功：' + $LocalTag + ' → ' + $LatestTag)

  # ---------- 9. 更新器自更新 ----------
  Update-UpdaterScripts $packageRoot
  exit 0
}

function Get-PortableChrome {
  $appBase = (Join-Path $Root 'App') + [IO.Path]::DirectorySeparatorChar
  return @(Get-Process -Name 'chrome' -ErrorAction SilentlyContinue | Where-Object {
    try { $_.Path -and $_.Path -like ($appBase + '*') } catch { $false }
  })
}

$script:Root = $null
try {
  Invoke-Update
  exit 0
} catch {
  Write-Host ('[!] 意外错误: ' + $_.Exception.Message)
  exit 6
} finally {
  # 所有退出路径（含 Fail/exit、异常、Ctrl+C）都会走到这里
  Clear-WorkDir
  Exit-UpdateLock
}
