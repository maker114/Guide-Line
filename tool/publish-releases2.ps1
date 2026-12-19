# 建 / 更新 Release（经典令牌 / 细粒度令牌都能跑；幂等：已存在就 PATCH 标题与正文）
#
# 发布规则见 `AGENTS.md` §8.1：**一篇 Release 对应一个次位号**，
# 它之后的修订版并进它后面那一篇（`2.3.1`~`2.3.9` 与 `2.4.1` 都并进 `v2.4.0`）。
# 正文唯一来源是 `tool/release-notes.md`。
#
# 需要令牌：`$env:GH_TOKEN`。只调 REST API，不依赖 gh CLI。
#
# 用法：
#   $env:GH_TOKEN = '…'; pwsh -File tool/publish-releases2.ps1            # 真发
#   $env:GH_TOKEN = '…'; pwsh -File tool/publish-releases2.ps1 -WhatIfOnly # 干跑，只看取到多少字

param(
  [switch]$WhatIfOnly
)

$ErrorActionPreference = 'Stop'

$token = $env:GH_TOKEN
if (-not $token) { throw '需要 GH_TOKEN' }

# 认证头：经典令牌用 `token`，细粒度用 `Bearer`
$scheme = if ($token.StartsWith('ghp_')) { 'token' } else { 'Bearer' }
$headers = @{
  Authorization          = "$scheme $token"
  Accept                 = 'application/vnd.github+json'
  'X-GitHub-Api-Version' = '2022-11-28'
  'User-Agent'           = 'dsh-agent'
}
$api = 'https://api.github.com/repos/maker114/Guide-Line'
$notes = 'tool/release-notes.md'

# 从发行说明里按**精确版本号**切一段（标题行本身不放进正文）。
#
# ⚠️ 匹配必须锚定行首、且版本号后面跟分隔符：否则 `v2.7.0` 会命中 `## v2.7.11 …`
# （两个版本号互为前缀），取出来的是别人的正文。
function Get-Section([string]$file, [string]$version) {
  $lines = (Get-Content -LiteralPath $file -Raw -Encoding UTF8) -split "`r?`n"
  $pattern = '^##\s+v' + [regex]::Escape($version) + '(?:\s|—|$)'
  $start = -1
  for ($i = 0; $i -lt $lines.Length; $i++) {
    if ($lines[$i] -match $pattern) { $start = $i; break }
  }
  if ($start -lt 0) { throw "找不到小节：v$version" }
  $end = $lines.Length
  for ($i = $start + 1; $i -lt $lines.Length; $i++) {
    if ($lines[$i].StartsWith('## ')) { $end = $i; break }
  }
  ($lines[($start + 1)..($end - 1)] -join "`n").Trim()
}

# 发请求：失败时把状态码与正文打出来，别吞掉
function Send([string]$method, [string]$url, $body, [string]$contentType) {
  try {
    if ($null -eq $body) {
      return Invoke-RestMethod -Uri $url -Headers $headers -Method $method
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    return Invoke-RestMethod -Uri $url -Headers $headers -Method $method -ContentType $contentType -Body $bytes
  } catch {
    $resp = $_.Exception.Response
    if ($resp) {
      $code = [int]$resp.StatusCode
      $text = ''
      try { $text = (New-Object System.IO.StreamReader($resp.GetResponseStream())).ReadToEnd() } catch { }
      throw "HTTP $code :: $text"
    }
    throw
  }
}

# 要发的版本：**只有次位号**，且**只发已经挂过包的那些**。修订版不在这个清单里。
#
# `Asset` 列出这一篇要带的安装包，规则是**只挂它自己那一版的包**
# （`v2.4.0` 只挂 `guideline-2.4.0.apk`，不挂 `2.3.9` 的）。本机 `dist/` 里没有的包
# 会被跳过并提示，不报错 —— 那说明那一版当时没按次位号存包。
#
# ⚠️ **`2.7.0`～`2.8.0` 这一段的历史**（2026-10-15 起由 `v2.9.0` 那一篇收口）：
# 用户口径 2026-10-08 说「`2.7.0` 及以上的一切都等到 `2.8.0` 出现之后再发」，
# 而 `2.8.0` 出来时**没有建过 Release**（包在 `dist/` 里，线上空着）。
# 2026-10-15 把 `v2.9.0` 作为**合并篇**加回清单：它的正文从 `2.7.1` 起算，
# 把 `2.8.0` 与 `2.9.0` 的改动一并带上；`v2.8.0` 自己也补一篇（只挂它自己的包）。
# `v2.7.0` 那一篇**不重建** —— 它当年是按用户要求删掉的，重开等于替用户反悔。
$releases = @(
  @{ Tag = 'v2.14.0'; Name = 'v2.14.0 — 界面按端独立、电脑端用词更贴切'; Asset = @('dist/guideline-2.14.0.apk', 'dist/guideline-windows-2.14.0.zip') },
  @{ Tag = 'v2.13.0'; Name = 'v2.13.0 — 服务器同步自动刷新、窗口记住位置'; Asset = @('dist/guideline-2.13.0.apk', 'dist/guideline-windows-2.13.0.zip') },
  @{ Tag = 'v2.12.0'; Name = 'v2.12.0 — 服务器同步与电脑端窗口'; Asset = @('dist/guideline-2.12.0.apk', 'dist/guideline-windows-2.12.0.zip') },
  # 2026-10-29：`v2.10.0` 按"一篇 Release 对应一个次位号"发；`2.9.1` 是修订版，
  # 不单独发，正文已并进这一篇。附件只挂它自己那一版的包（APK + 电脑端 zip）。
  @{ Tag = 'v2.10.0'; Name = 'v2.10.0 — 合并只落清单、今日事带上事件名'; Asset = @('dist/guideline-2.10.0.apk', 'dist/guideline-windows-2.10.0.zip') },
  # 2026-10-15 补：`v2.9.0` 是**合并篇** —— 它的收入范围从 `2.7.1` 起算（`v2.7.0`
  # 那一篇 Release 曾被用户要求删除，所以那一段文字在 `v2.9.0` 这一篇里重记了一遍）。
  # 附件按"只挂它自己那一版的包"：`guideline-2.9.0.apk` 与电脑端的 zip。
  @{ Tag = 'v2.9.0';  Name = 'v2.9.0 — 今日事、转为分类与清单新记号'; Asset = @('dist/guideline-2.9.0.apk', 'dist/guideline-windows-2.9.0.zip') },
  # `2.8.0` 当年**构建成功、包也在 `dist/` 里，却没有建过 Release**（见 CHANGELOG 那一节）。
  # 它自己那一篇补上、只挂它自己的包，正文不与 `v2.9.0` 重复。
  @{ Tag = 'v2.8.0';  Name = 'v2.8.0 — 待办清单';                   Asset = @('dist/guideline-2.8.0.apk') },
  @{ Tag = 'v2.6.0';  Name = 'v2.6.0 — 在指定位置插入主线任务';           Asset = @('dist/guideline-2.6.0.apk') },
  @{ Tag = 'v2.5.0';  Name = 'v2.5.0 — 截止时间精确到分钟';               Asset = @('dist/guideline-2.5.0.apk') },
  @{ Tag = 'v2.4.0';  Name = 'v2.4.0 — 同步页自动读取云端';               Asset = @('dist/guideline-2.4.0.apk') },
  @{ Tag = 'v2.3.0';  Name = 'v2.3.0 — 同步状态改为两行对照';             Asset = @('dist/guideline-2.3.0.apk') },
  @{ Tag = 'v2.2.0';  Name = 'v2.2.0 — 数据安全修复';                     Asset = @('dist/guideline-2.2.0.apk', 'dist/guideline-windows-2.2.0.zip') },
  @{ Tag = 'v2.1.0';  Name = 'v2.1.0 — 内部修正';                         Asset = @('dist/guideline-2.1.0.apk') },
  @{ Tag = 'v2.0.0';  Name = 'v2.0.0 — 内部修正';                         Asset = @('dist/guideline-2.0.0.apk') },
  @{ Tag = 'v1.12.0'; Name = 'v1.12.0 — Windows 桌面版发布';              Asset = @('dist/guideline-1.12.0.apk') },
  @{ Tag = 'v1.11.0'; Name = 'v1.11.0 — 同步状态指示器与启动比对';        Asset = @('dist/guideline-1.11.0.apk') },
  @{ Tag = 'v1.10.0'; Name = 'v1.10.0 — GitHub 备份同步';                 Asset = @('dist/guideline-1.10.0.apk') },
  @{ Tag = 'v1.9.0';  Name = 'v1.9.0 — 提交码与键盘收起规则';             Asset = @('dist/guideline-1.9.0.apk') },
  @{ Tag = 'v1.8.0';  Name = 'v1.8.0 — 分类递归展开与多点修复';           Asset = @('dist/guideline-1.8.0.apk') },
  @{ Tag = 'v1.7.0';  Name = 'v1.7.0 — AI 拆分条目与重置入口';            Asset = @('dist/guideline-1.7.0.apk') },
  @{ Tag = 'v1.6.0';  Name = 'v1.6.0 — 主题手选、分类导出与文案精简';     Asset = @('dist/guideline-1.6.0.apk') },
  @{ Tag = 'v1.5.0';  Name = 'v1.5.0 — 事件重命名与速记按钮修复';         Asset = @('dist/guideline-1.5.0.apk') },
  @{ Tag = 'v1.4.0';  Name = 'v1.4.0 — 项目与事件的口径重定';             Asset = @('dist/guideline-1.4.0.apk') },
  @{ Tag = 'v1.3.0';  Name = 'v1.3.0 — 实现清单与 AI 整理';               Asset = @('dist/guideline-1.3.0.apk') },
  @{ Tag = 'v1.2.0';  Name = 'v1.2.0 — 灵感多选、项目标识色与紧迫度色阶'; Asset = @('dist/guideline-1.2.0.apk') },
  @{ Tag = 'v1.1.0';  Name = 'v1.1.0 — 页内输入与任务后续关系';           Asset = @('dist/guideline-1.1.0.apk') },
  @{ Tag = 'v1.0.0';  Name = 'v1.0.0 — 首个手机单机版';                   Asset = @('dist/guideline-1.0.0.apk') }
)

foreach ($rel in $releases) {
  $version = $rel.Tag.TrimStart('v')
  $section = Get-Section $notes $version
  # 下限只用来拦"取错节"（例如取到标题、或取到空段），不拦"本来就短"的版本：
  # `v2.1.0` 那类内部修正版正文只有一句话。
  if ($section.Length -lt 10) { throw "$($rel.Tag) 取到的正文过短（$($section.Length) 字），八成取错了节" }

  if ($WhatIfOnly) {
    Write-Output "$($rel.Tag)  正文 $($section.Length) 字  附件 $(@($rel.Asset | Where-Object { $_ }).Count) 个（干跑，未发送）"
    continue
  }

  $release = $null
  try {
    $release = Send 'Get' "$api/releases/tags/$($rel.Tag)" $null ''
    # 已存在：把标题与正文同步成上面那份（幂等 —— 重跑脚本 = 让线上与本文件一致）。
    # **注意用 id 而不是 `/releases/tags/<tag>` 来 PATCH**：那个路由在 PowerShell 5.1 的
    # `Invoke-RestMethod -Method Patch` 下会 404（GET 同路由却正常），用 id 才通。
    $json = @{ name = $rel.Name; body = $section } | ConvertTo-Json -Depth 3 -Compress
    $release = Send 'Patch' "$api/releases/$($release.id)" $json 'application/json; charset=utf-8'
    Write-Output "Release $($rel.Tag) 已存在（id=$($release.id)），标题与正文已同步"
  } catch {
    if ("$_" -match 'HTTP 404') {
      $payload = @{ tag_name = $rel.Tag; name = $rel.Name; body = $section; draft = $false; prerelease = $false } | ConvertTo-Json -Depth 3 -Compress
      $release = Send 'Post' "$api/releases" $payload 'application/json; charset=utf-8'
      Write-Output "Release $($rel.Tag) 创建成功（id=$($release.id)）：$($release.html_url)"
    } else {
      throw
    }
  }

  foreach ($assetPath in @($rel.Asset | Where-Object { $_ })) {
    $assetName = [System.IO.Path]::GetFileName($assetPath)
    $already = $release.assets | Where-Object { $_.name -eq $assetName }
    if ($already) {
      Write-Output "  附件 $assetName 已存在（$($already.size) 字节），跳过"
      continue
    }
    if (-not (Test-Path -LiteralPath $assetPath)) {
      Write-Output "  附件 $assetPath 不在本机，跳过"
      continue
    }
    # 内容类型按扩展名给：zip 传成 apk 的 MIME，下载器会照着当安装包处理。
    $contentType = if ($assetName.EndsWith('.apk')) {
      'application/vnd.android.package-archive'
    } else {
      'application/zip'
    }
    $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path $assetPath))
    $uploadUrl = "https://uploads.github.com/repos/maker114/Guide-Line/releases/$($release.id)/assets?name=$assetName"
    $asset = Invoke-RestMethod -Uri $uploadUrl -Headers $headers -Method Post -ContentType $contentType -Body $bytes
    Write-Output "  附件上传成功：$($asset.name)（$($asset.size) 字节）→ $($asset.browser_download_url)"
  }
}
Write-Output '全部完成'
