#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
try { [Console]::InputEncoding = [Text.UTF8Encoding]::new($false) } catch {}
$Host.UI.RawUI.WindowTitle = "Docker 镜像构建 / 导出"

$DefaultWorkspace = "D:\workspace"
$DefaultExportDir = [Environment]::GetFolderPath("Desktop")
$ConfigDir = Join-Path $env:LOCALAPPDATA "docker-image-tool"
$ConfigFile = Join-Path $ConfigDir "config.json"
$SkipDirNames = @(
    "node_modules", "dist", ".git", ".svn", ".idea", ".vscode",
    "coverage", "tmp", "temp", "backups"
)
$DefaultTargetNames = @(
    "backend", "frontend", "runtime", "admin", "production", "production-stage"
)
$SkipDefaultTargetNames = @(
    "base", "deps", "build", "build-stage", "deps-iam", "deps-admin",
    "build-iam", "build-admin"
)

function Write-Info($text) { Write-Host $text -ForegroundColor Cyan }
function Write-Ok($text) { Write-Host $text -ForegroundColor Green }
function Write-Warn($text) { Write-Host $text -ForegroundColor Yellow }
function Write-Err($text) { Write-Host $text -ForegroundColor Red }

function Pause-Exit([int]$code = 0) {
    Write-Host ""
    Read-Host "按回车键退出" | Out-Null
    exit $code
}

function Ensure-ConfigDir {
    if (-not (Test-Path $ConfigDir)) {
        New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
    }
}

function Load-Config {
    if (-not (Test-Path $ConfigFile)) {
        return @{ lastWorkspace = $DefaultWorkspace; lastExportDir = $DefaultExportDir }
    }
    try {
        $raw = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8
        $data = $raw | ConvertFrom-Json
        if ($null -eq $data) {
            return @{ lastWorkspace = $DefaultWorkspace; lastExportDir = $DefaultExportDir }
        }
        if (-not ($data.PSObject.Properties.Name -contains "lastWorkspace") -or -not $data.lastWorkspace) {
            $data | Add-Member -NotePropertyName lastWorkspace -NotePropertyValue $DefaultWorkspace -Force
        }
        if (-not ($data.PSObject.Properties.Name -contains "lastExportDir") -or -not $data.lastExportDir) {
            $data | Add-Member -NotePropertyName lastExportDir -NotePropertyValue $DefaultExportDir -Force
        }
        return $data
    } catch {
        return @{ lastWorkspace = $DefaultWorkspace; lastExportDir = $DefaultExportDir }
    }
}

function Save-Config($data) {
    Ensure-ConfigDir
    $json = $data | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText($ConfigFile, $json, [Text.UTF8Encoding]::new($false))
}

function Draw-Header {
    Clear-Host
    Write-Host "========================================" -ForegroundColor DarkCyan
    Write-Host "        Docker 镜像构建 / 导出" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor DarkCyan
    Write-Host ""
}

function Read-Line([string]$prompt, [string]$default = "") {
    if ($default) {
        $input = Read-Host "$prompt [$default]"
        if ([string]::IsNullOrWhiteSpace($input)) { return $default }
        return $input.Trim()
    }
    while ($true) {
        $input = Read-Host $prompt
        if (-not [string]::IsNullOrWhiteSpace($input)) { return $input.Trim() }
        Write-Warn "不能为空，请重新输入。"
    }
}

function Read-ArrowMenu {
    param(
        [string]$Title,
        [string[]]$Items,
        [string]$Hint = "上下箭头选择，回车确认，Esc 返回",
        [int]$Index = 0
    )
    if ($Items.Count -eq 0) { return -1 }
    if ($Index -lt 0) { $Index = 0 }
    if ($Index -ge $Items.Count) { $Index = $Items.Count - 1 }
    while ($true) {
        Draw-Header
        Write-Host $Title
        Write-Host $Hint -ForegroundColor DarkGray
        Write-Host ""
        for ($i = 0; $i -lt $Items.Count; $i++) {
            if ($i -eq $Index) {
                Write-Host ("  > " + $Items[$i]) -ForegroundColor Black -BackgroundColor Cyan
            } else {
                Write-Host ("    " + $Items[$i])
            }
        }
        $key = [Console]::ReadKey($true)
        switch ($key.Key) {
            "UpArrow" { $Index = if ($Index -le 0) { $Items.Count - 1 } else { $Index - 1 } }
            "DownArrow" { $Index = if ($Index -ge $Items.Count - 1) { 0 } else { $Index + 1 } }
            "Enter" { return $Index }
            "Escape" { return -1 }
        }
    }
}

function Read-MultiSelect {
    param(
        [string]$Title,
        [string[]]$Items,
        [int[]]$InitialSelected = @()
    )
    if ($Items.Count -eq 0) { return @() }
    $selected = New-Object System.Collections.Generic.HashSet[int]
    foreach ($i in @($InitialSelected)) {
        if ($i -ge 0 -and $i -lt $Items.Count) { [void]$selected.Add($i) }
    }
    $index = 0
    while ($true) {
        Draw-Header
        Write-Host $Title
        Write-Host "上下箭头移动    空格多选    A 全选    回车确认    Esc 返回" -ForegroundColor DarkGray
        Write-Host ""
        for ($i = 0; $i -lt $Items.Count; $i++) {
            $mark = if ($selected.Contains($i)) { "[x]" } else { "[ ]" }
            $prefix = if ($i -eq $index) { ">" } else { " " }
            $line = "$prefix $mark $($Items[$i])"
            if ($i -eq $index) {
                Write-Host $line -ForegroundColor Black -BackgroundColor Cyan
            } else {
                Write-Host $line
            }
        }
        if ($selected.Count -gt 0) {
            Write-Host ""
            Write-Host ("已选 $($selected.Count) / $($Items.Count)") -ForegroundColor Green
        }
        $key = [Console]::ReadKey($true)
        switch ($key.Key) {
            "UpArrow" { $index = if ($index -le 0) { $Items.Count - 1 } else { $index - 1 } }
            "DownArrow" { $index = if ($index -ge $Items.Count - 1) { 0 } else { $index + 1 } }
            "Spacebar" {
                if ($selected.Contains($index)) { [void]$selected.Remove($index) } else { [void]$selected.Add($index) }
            }
            "A" {
                if ($selected.Count -eq $Items.Count) { $selected.Clear() }
                else { 0..($Items.Count - 1) | ForEach-Object { [void]$selected.Add($_) } }
            }
            "Enter" {
                $result = New-Object System.Collections.ArrayList
                foreach ($i in $selected) {
                    [void]$result.Add([int]$i)
                }
                if ($result.Count -gt 1) { $result.Sort() }
                return , $result.ToArray()
            }
            "Escape" { return $null }
        }
    }
}

function Confirm-YesNo([string]$title, [bool]$defaultYes = $true) {
    $items = if ($defaultYes) { @("是", "否") } else { @("否", "是") }
    $choice = Read-ArrowMenu -Title $title -Items $items
    if ($choice -lt 0) { return $false }
    $picked = $items[$choice]
    return $picked -eq "是"
}

function Select-FolderDialog([string]$description, [string]$selectedPath) {
    try {
        Add-Type -AssemblyName System.Windows.Forms | Out-Null
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = $description
        if ($selectedPath -and (Test-Path $selectedPath)) {
            $dialog.SelectedPath = $selectedPath
        }
        $dialog.ShowNewFolderButton = $true
        $result = $dialog.ShowDialog()
        if ($result -eq [Windows.Forms.DialogResult]::OK -and $dialog.SelectedPath) {
            return $dialog.SelectedPath
        }
    } catch {
        Write-Warn "无法打开文件夹窗口，请手动输入路径。"
    }
    return $null
}

function Resolve-UserDir {
    param(
        [string]$PromptTitle,
        [string]$DefaultDir,
        [string]$DialogTitle
    )
    Draw-Header
    Write-Host $PromptTitle
    Write-Host ""
    Write-Host "默认目录: $DefaultDir" -ForegroundColor DarkGray
    Write-Host "直接回车 = 使用默认目录" -ForegroundColor DarkGray
    Write-Host "输入 F  = 打开文件夹选择窗口" -ForegroundColor DarkGray
    Write-Host "也可直接粘贴完整路径" -ForegroundColor DarkGray
    Write-Host ""
    $input = Read-Host "路径"
    if ([string]::IsNullOrWhiteSpace($input)) {
        return $DefaultDir
    }
    if ($input.Trim() -in @("F", "f")) {
        $picked = Select-FolderDialog $DialogTitle $DefaultDir
        if ($picked) { return $picked }
        Write-Info "未选择路径，使用默认目录。"
        return $DefaultDir
    }
    return $input.Trim().Trim('"')
}

function Test-DockerReady {
    $cmd = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $cmd) {
        return @{ Ok = $false; Message = "未找到 docker 命令，请先安装 Docker Desktop。" }
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $info = & docker info 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($code -ne 0) {
        $text = ($info | Out-String).Trim()
        if (-not $text) { $text = "Docker 引擎未运行。" }
        return @{ Ok = $false; Message = $text }
    }
    return @{ Ok = $true; Message = "Docker 已就绪" }
}

function Test-RealDockerfile([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    try {
        $lines = Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction Stop
        foreach ($line in $lines) {
            if ($line -match '^\s*FROM\s+\S+') { return $true }
        }
    } catch {
        return $false
    }
    return $false
}

function Get-ContextDir([string]$dockerfilePath) {
    return Split-Path -Parent $dockerfilePath
}

function Convert-ToWindowsRel([string]$src) {
    $value = $src.Trim().Trim('"').Trim("'")
    $value = $value -replace '^\./', ''
    $value = $value -replace '/', '\'
    return $value
}

function Test-CopySourceExists([string]$contextDir, [string]$src) {
    $rel = Convert-ToWindowsRel $src
    if (-not $rel -or $rel -eq ".") { return $true }
    $full = Join-Path $contextDir $rel
    if ($rel -match '[\*\?]') {
        $parent = Split-Path -Parent $full
        $leaf = Split-Path -Leaf $full
        if (-not (Test-Path -LiteralPath $parent)) { return $false }
        $hits = @(Get-ChildItem -LiteralPath $parent -Filter $leaf -ErrorAction SilentlyContinue)
        return $hits.Count -gt 0
    }
    return Test-Path -LiteralPath $full
}

function Get-DockerfileCopySources([string]$dockerfilePath) {
    $contextDir = Get-ContextDir $dockerfilePath
    $missing = New-Object System.Collections.Generic.List[string]
    $checked = New-Object System.Collections.Generic.HashSet[string]
    $lines = Get-Content -LiteralPath $dockerfilePath -Encoding UTF8
    foreach ($raw in $lines) {
        $line = $raw.Trim()
        if ($line -match '^\s*#' -or -not $line) { continue }
        if ($line -notmatch '^(COPY|ADD)\s+') { continue }
        if ($line -match '--from=') { continue }

        $rest = $line -replace '^(COPY|ADD)\s+', ''
        $rest = $rest -replace '--chown=\S+\s*', ''
        $rest = $rest -replace '--chmod=\S+\s*', ''
        $rest = $rest.Trim()

        $sources = @()
        if ($rest -match '^\[') {
            $matchesFound = [regex]::Matches($rest, '"([^"]+)"')
            $values = @($matchesFound | ForEach-Object { $_.Groups[1].Value })
            if ($values.Count -ge 2) {
                $sources = $values[0..($values.Count - 2)]
            }
        } else {
            $tokens = @($rest -split '\s+' | Where-Object { $_ })
            if ($tokens.Count -ge 2) {
                $sources = $tokens[0..($tokens.Count - 2)]
            }
        }

        foreach ($src in $sources) {
            if ($src -match '^(https?:|ftp:)') { continue }
            if (-not $checked.Add($src)) { continue }
            if (-not (Test-CopySourceExists $contextDir $src)) {
                $missing.Add((Join-Path $contextDir (Convert-ToWindowsRel $src)))
            }
        }
    }
    return , $missing.ToArray()
}

function Get-DockerfileFromImages([string]$dockerfilePath) {
    $images = New-Object System.Collections.Generic.List[string]
    $lines = Get-Content -LiteralPath $dockerfilePath -Encoding UTF8
    foreach ($raw in $lines) {
        $line = $raw.Trim()
        if ($line -match '^\s*#' -or -not $line) { continue }
        if ($line -match '^FROM\s+(?:--platform=\S+\s+)?(\S+)') {
            $image = $Matches[1]
            if ($image -and $image -ne "scratch" -and $image -notmatch '^\$\{') {
                if ($images -notcontains $image) { $images.Add($image) }
            }
        }
    }
    return , $images.ToArray()
}

function Get-CommentTags([string]$dockerfilePath) {
    $map = @{}
    if (-not $dockerfilePath -or -not (Test-Path -LiteralPath $dockerfilePath)) {
        return $map
    }
    $lines = Get-Content -LiteralPath $dockerfilePath -Encoding UTF8
    foreach ($line in $lines) {
        if ($line -match 'docker\s+build\b.*--target\s+(\S+)\s+.*-t\s+(\S+)') {
            $map[$Matches[1]] = $Matches[2].TrimEnd('.')
        } elseif ($line -match 'docker\s+build\b.*-t\s+(\S+)' -and $line -notmatch '--target') {
            $map["__default__"] = $Matches[1].TrimEnd('.')
        }
    }
    return $map
}

function Get-DockerfileTargets {
    param(
        [string]$DockerfilePath,
        [string]$ProjectName
    )
    $commentTags = Get-CommentTags $DockerfilePath
    if (-not $DockerfilePath -or -not (Test-Path -LiteralPath $DockerfilePath)) {
        throw "Dockerfile 不存在：$DockerfilePath"
    }
    $targets = New-Object System.Collections.ArrayList
    $lines = Get-Content -LiteralPath $DockerfilePath -Encoding UTF8
    $index = 0
    foreach ($raw in $lines) {
        $line = $raw.Trim()
        if ($line -match '^\s*#' -or -not $line) { continue }
        if ($line -match '^FROM\s+.+\s+[Aa][Ss]\s+(\S+)') {
            $name = $Matches[1]
            $tag = $null
            if ($commentTags.ContainsKey($name)) {
                $tag = $commentTags[$name]
            } else {
                $tag = ("{0}-{1}" -f $ProjectName, $name).ToLower()
            }
            $isFinalish = ($DefaultTargetNames -contains $name) -or ($SkipDefaultTargetNames -notcontains $name)
            [void]$targets.Add([pscustomobject]@{
                    Name        = $name
                    Tag         = $tag
                    DefaultPick = ($DefaultTargetNames -contains $name)
                    Index       = $index
                })
            $index++
            $null = $isFinalish
        }
    }

    if ($targets.Count -eq 0) {
        $tag = $ProjectName.ToLower()
        if ($commentTags.ContainsKey("__default__")) {
            $tag = $commentTags["__default__"]
        }
        [void]$targets.Add([pscustomobject]@{
                Name        = ""
                Tag         = $tag
                DefaultPick = $true
                Index       = 0
            })
    } else {
        $hasDefault = $false
        foreach ($item in $targets) {
            if ($item.DefaultPick) { $hasDefault = $true; break }
        }
        if (-not $hasDefault) {
            $targets[$targets.Count - 1].DefaultPick = $true
        }
    }
    return @($targets.ToArray())
}

function Test-SkipDir([string]$name) {
    return $SkipDirNames -contains $name.ToLower()
}

function Get-Count($value) {
    if ($null -eq $value) { return 0 }
    if ($value -is [string]) { return 1 }
    if ($value -is [System.Array]) { return [int]$value.Length }
    if ($value -is [System.Collections.ICollection]) { return [int]$value.Count }
    return 1
}

function Get-FlatStringList($value) {
    $out = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    if ($null -ne $value) { $stack.Push($value) }
    while ($stack.Count -gt 0) {
        $item = $stack.Pop()
        if ($null -eq $item) { continue }
        if ($item -is [string]) {
            $text = $item.Trim()
            if ($text) { [void]$out.Add($text) }
            continue
        }
        if ($item -is [System.Array]) {
            for ($i = $item.Length - 1; $i -ge 0; $i--) { $stack.Push($item[$i]) }
            continue
        }
        if ($item -is [System.Collections.IList]) {
            for ($i = $item.Count - 1; $i -ge 0; $i--) { $stack.Push($item[$i]) }
            continue
        }
        $text = [string]$item
        if ($text) { [void]$out.Add($text) }
    }
    # 逗号强制按数组返回，避免单元素被解包成字符串（否则 $list[0] 会变成首字符）
    return , @($out.ToArray())
}

function Find-ProjectDockerfiles([string]$projectPath) {
    $found = New-Object System.Collections.Generic.List[string]
    $rootFile = Join-Path $projectPath "Dockerfile"
    if (Test-RealDockerfile $rootFile) {
        $found.Add($rootFile)
    }

    $stack = New-Object System.Collections.Generic.Stack[object]
    $stack.Push(@{ Path = $projectPath; Depth = 0 })
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        if ($cur.Depth -ge 4) { continue }
        $dirs = @()
        try {
            $dirs = @(Get-ChildItem -LiteralPath $cur.Path -Directory -Force -ErrorAction Stop)
        } catch {
            continue
        }
        foreach ($dir in $dirs) {
            if (Test-SkipDir $dir.Name) { continue }
            $file = Join-Path $dir.FullName "Dockerfile"
            if (Test-RealDockerfile $file) {
                if ($found -notcontains $file) { $found.Add($file) }
            }
            $stack.Push(@{ Path = $dir.FullName; Depth = ($cur.Depth + 1) })
        }
    }
    $result = New-Object System.Collections.ArrayList
    foreach ($f in $found) { [void]$result.Add([string]$f) }
    return , @($result.ToArray())
}

function Get-WorkspaceProjects([string]$workspace) {
    $projects = New-Object System.Collections.ArrayList
    $dirs = @(Get-ChildItem -LiteralPath $workspace -Directory -ErrorAction Stop)
    foreach ($dir in $dirs) {
        if ($dir.Name.StartsWith(".")) { continue }
        $files = @(Get-FlatStringList (Find-ProjectDockerfiles $dir.FullName))
        if ((Get-Count $files) -eq 0) { continue }
        [void]$projects.Add([pscustomobject]@{
                Name  = $dir.Name
                Path  = $dir.FullName
                Files = $files
            })
    }
    return , @($projects.ToArray())
}

function Select-Workspace($config) {
    $defaultDir = $config.lastWorkspace
    if (-not $defaultDir) { $defaultDir = $DefaultWorkspace }
    $items = @(
        "使用默认工作目录  $DefaultWorkspace",
        "使用上次目录  $defaultDir",
        "手动输入 / 选择工作目录"
    )
    $choice = Read-ArrowMenu -Title "请选择工作目录（内置默认 D:\workspace）" -Items $items
    if ($choice -lt 0) { return $null }
    if ($choice -eq 0) { return $DefaultWorkspace }
    if ($choice -eq 1) {
        if (Test-Path -LiteralPath $defaultDir) { return $defaultDir }
        Write-Warn "上次目录不存在，改用默认目录。"
        Start-Sleep -Milliseconds 700
        return $DefaultWorkspace
    }
    return Resolve-UserDir "请指定工作目录" $defaultDir "选择工作目录"
}

function Get-RelPath([string]$root, [string]$full) {
    $rootFull = [IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
    $fullPath = [IO.Path]::GetFullPath($full)
    if ($fullPath.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        return $fullPath.Substring($rootFull.Length)
    }
    return $fullPath
}

function Get-ImageIdByTag([string]$tag) {
    $id = (& docker images -q $tag 2>$null | Select-Object -First 1)
    if (-not $id) { return $null }
    $id = $id.Trim()
    if ($id -match '^sha256:(.+)$') {
        $id = $Matches[1]
    }
    if ($id.Length -gt 12) { return $id.Substring(0, 12) }
    return $id
}

function Get-AllDockerImages {
    $rows = @(& docker images --format "{{.ID}}|{{.Repository}}|{{.Tag}}|{{.CreatedSince}}|{{.Size}}" 2>$null)
    $list = New-Object System.Collections.ArrayList
    foreach ($row in $rows) {
        if (-not $row) { continue }
        $parts = $row -split '\|', 5
        if ($parts.Count -lt 5) { continue }
        [void]$list.Add([pscustomobject]@{
                Id         = $parts[0]
                Repository = $parts[1]
                Tag        = $parts[2]
                Created    = $parts[3]
                Size       = $parts[4]
            })
    }
    return @($list.ToArray())
}

function Invoke-DockerBuild {
    param(
        [string]$ContextDir,
        [string]$DockerfilePath,
        [string]$Target,
        [string]$Tag
    )
    $dockerArgs = @("build", "-f", $DockerfilePath)
    if ($Target) {
        $dockerArgs += @("--target", $Target)
    }
    $dockerArgs += @("-t", $Tag, $ContextDir)

    Write-Host ""
    Write-Info ("构建命令: docker {0}" -f ($dockerArgs -join " "))
    Write-Host ""
    # docker 的 stdout 不能进入函数返回值，否则调用方会把日志当成退出码
    & docker @dockerArgs | Out-Host
    $code = $LASTEXITCODE
    if ($null -eq $code) { return 1 }
    return [int]$code
}

function Get-SafeFileName([string]$name) {
    $invalid = [regex]::Escape([string][IO.Path]::GetInvalidFileNameChars())
    $safe = [regex]::Replace($name, "[$invalid]", "-")
    $safe = $safe -replace '\s+', '-'
    if (-not $safe) { $safe = "image" }
    return $safe
}

function Export-Images {
    param(
        [object[]]$Images,
        [string]$ExportDir
    )
    if (-not (Test-Path -LiteralPath $ExportDir)) {
        New-Item -ItemType Directory -Path $ExportDir -Force | Out-Null
    }
    $ok = 0
    foreach ($image in $Images) {
        $label = if ($image.Repository -and $image.Repository -ne "<none>") {
            "{0}-{1}" -f $image.Repository, $image.Tag
        } else {
            $image.Id
        }
        $fileName = Get-SafeFileName ($label + ".tar")
        $outPath = Join-Path $ExportDir $fileName
        Write-Host ""
        Write-Info ("导出: docker save -o `"$outPath`" {0}" -f $image.Id)
        & docker save -o $outPath $image.Id | Out-Host
        if ([int]$LASTEXITCODE -eq 0) {
            Write-Ok "已导出 $outPath"
            $ok++
        } else {
            Write-Err "导出失败：$($image.Id)"
        }
    }
    return $ok
}

function Show-MissingDeps([string[]]$missing, [string[]]$fromImages) {
    Draw-Header
    Write-Host "Dockerfile 依赖检查"
    Write-Host ""
    $blocked = $false
    if ($missing.Count -gt 0) {
        $blocked = $true
        Write-Err "以下构建所需文件不存在："
        foreach ($item in $missing) {
            Write-Host ("  - " + $item) -ForegroundColor Red
        }
        Write-Host ""
    } else {
        Write-Ok "本地 COPY/ADD 文件齐全。"
        Write-Host ""
    }

    $missingFrom = New-Object System.Collections.ArrayList
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        foreach ($image in @($fromImages)) {
            if (-not $image) { continue }
            & docker image inspect $image 1>$null 2>$null
            if ($LASTEXITCODE -ne 0) {
                [void]$missingFrom.Add([string]$image)
            }
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($missingFrom.Count -gt 0) {
        Write-Warn "本地没有这些基础镜像，构建时会尝试拉取："
        foreach ($image in $missingFrom) {
            Write-Host ("  - " + $image) -ForegroundColor Yellow
        }
        Write-Host ""
    }

    if ($blocked) {
        Write-Warn "缺少本地文件时，docker build 大概率会失败。"
        return (Confirm-YesNo "仍要继续构建吗？" $false)
    }
    return $true
}

# ── 主流程 ─────────────────────────────────────────────────────
$ready = Test-DockerReady
if (-not $ready.Ok) {
    Draw-Header
    Write-Err $ready.Message
    Pause-Exit 1
}

$config = Load-Config

while ($true) {
    try {
    $workspace = Select-Workspace $config
    if (-not $workspace) { Pause-Exit 0 }
    if (-not (Test-Path -LiteralPath $workspace)) {
        Draw-Header
        Write-Err "工作目录不存在：$workspace"
        Read-Host "按回车返回" | Out-Null
        continue
    }
    $workspace = [IO.Path]::GetFullPath($workspace)
    $config.lastWorkspace = $workspace
    Save-Config $config

    try {
        $projects = Get-WorkspaceProjects $workspace
    } catch {
        Draw-Header
        Write-Err ("读取项目失败：" + $_.Exception.Message)
        Read-Host "按回车返回" | Out-Null
        continue
    }
    if ((Get-Count $projects) -eq 0) {
        Draw-Header
        Write-Err "在 $workspace 下没有找到含 Dockerfile 的项目。"
        Read-Host "按回车返回" | Out-Null
        continue
    }

    $projectItems = @($projects | ForEach-Object {
            $count = Get-Count (Get-FlatStringList $_.Files)
            "{0}    ({1} 个 Dockerfile)" -f $_.Name, $count
        })
    $projectIndex = Read-ArrowMenu -Title "工作目录: $workspace`n请选择项目" -Items $projectItems
    if ($projectIndex -lt 0) { continue }
    $projects = @($projects)
    $project = $projects[$projectIndex]
    $fileList = @(Get-FlatStringList $project.Files)
    if ((Get-Count $fileList) -eq 0) {
        Write-Err "该项目没有可用的 Dockerfile。"
        Read-Host "按回车返回" | Out-Null
        continue
    }

    $fileItems = New-Object System.Collections.ArrayList
    foreach ($f in $fileList) {
        $rel = Get-RelPath $project.Path $f
        $mark = ""
        if ($rel -eq "Dockerfile") { $mark = "  ← 项目根目录" }
        [void]$fileItems.Add($rel + $mark)
    }
    $fileIndex = Read-ArrowMenu -Title "[$($project.Name)] 请选择要用的 Dockerfile" -Items @($fileItems.ToArray())
    if ($fileIndex -lt 0) { continue }
    $dockerFilePath = [string]$fileList[$fileIndex]
    if (-not (Test-Path -LiteralPath $dockerFilePath)) {
        Write-Err "Dockerfile 不存在：$dockerFilePath"
        Read-Host "按回车返回" | Out-Null
        continue
    }

    $contextDir = Get-ContextDir $dockerFilePath
    $targets = @(Get-DockerfileTargets -DockerfilePath $dockerFilePath -ProjectName $project.Name)
    $targetItems = @($targets | ForEach-Object {
            if ($_.Name) {
                "target={0}    -t {1}" -f $_.Name, $_.Tag
            } else {
                "整文件构建    -t {0}" -f $_.Tag
            }
        })
    $initial = @()
    for ($i = 0; $i -lt $targets.Count; $i++) {
        if ($targets[$i].DefaultPick) { $initial += $i }
    }

    $picked = Read-MultiSelect -Title "[$($project.Name)] 请选择要构建的镜像（一般选 backend / frontend）" -Items $targetItems -InitialSelected $initial
    if ($null -eq $picked) { continue }
    $pickedIndexes = @($picked)
    if ($pickedIndexes.Count -eq 0) {
        Write-Warn "没有选择任何镜像。"
        Start-Sleep -Milliseconds 800
        continue
    }
    $selectedTargets = New-Object System.Collections.ArrayList
    foreach ($idx in $pickedIndexes) {
        [void]$selectedTargets.Add($targets[[int]$idx])
    }

    $missing = @(Get-DockerfileCopySources $dockerFilePath)
    $fromImages = @(Get-DockerfileFromImages $dockerFilePath)
    if (-not (Show-MissingDeps $missing $fromImages)) { continue }

    Draw-Header
    Write-Host ("项目: {0}" -f $project.Name)
    Write-Host ("目录: {0}" -f $contextDir)
    Write-Host ("文件: {0}" -f (Get-RelPath $project.Path $dockerFilePath))
    Write-Host ""
    foreach ($item in $selectedTargets) {
        if ($item.Name) {
            Write-Host ("  docker build -f Dockerfile --target {0} -t {1} ." -f $item.Name, $item.Tag)
        } else {
            Write-Host ("  docker build -f Dockerfile -t {0} ." -f $item.Tag)
        }
    }
    Write-Host ""
    if (-not (Confirm-YesNo "开始构建以上镜像？" $true)) { continue }

    $built = New-Object System.Collections.ArrayList
    $failed = $false
    foreach ($item in $selectedTargets) {
        Draw-Header
        Write-Host ("正在构建: {0}" -f $item.Tag) -ForegroundColor Cyan
        $code = Invoke-DockerBuild -ContextDir $contextDir -DockerfilePath $dockerFilePath -Target $item.Name -Tag $item.Tag
        if ([int]$code -ne 0) {
            Write-Host ""
            Write-Err ("构建失败: {0}  (退出码 {1})" -f $item.Tag, [int]$code)
            $failed = $true
            break
        }
        $id = Get-ImageIdByTag $item.Tag
        if (-not $id) {
            Write-Warn ("构建成功，但没读到镜像 ID: {0}" -f $item.Tag)
            continue
        }
        Write-Host ""
        Write-Ok ("构建成功  {0}  {1}" -f $id, $item.Tag)
        [void]$built.Add([pscustomobject]@{
                Id         = $id
                Repository = ($item.Tag -split ':')[0]
                Tag        = $(if ($item.Tag -match ':') { ($item.Tag -split ':', 2)[1] } else { "latest" })
                Created    = "刚刚"
                Size       = ""
            })
        Start-Sleep -Milliseconds 400
    }

    if ($failed) {
        Read-Host "按回车返回" | Out-Null
        continue
    }

    if ($built.Count -eq 0) {
        Write-Warn "没有可导出的新镜像。"
        Read-Host "按回车返回" | Out-Null
        continue
    }

    $builtSummary = ($built | ForEach-Object { "  {0}    {1}:{2}" -f $_.Id, $_.Repository, $_.Tag }) -join "`n"
    $exportNow = Confirm-YesNo ("本次最新构建的镜像：`n{0}`n`n是否导出镜像到 Windows 目录？（默认桌面）" -f $builtSummary) $true
    if (-not $exportNow) { continue }

    $exportSource = Read-ArrowMenu -Title "导出哪些镜像？" -Items @(
        "只导出刚才构建的最新镜像",
        "从 docker images 列表里多选（按 ID）"
    )
    if ($exportSource -lt 0) { continue }

    $toExport = @()
    if ($exportSource -eq 0) {
        $toExport = @($built.ToArray())
    } else {
        $all = @(Get-AllDockerImages)
        if ($all.Count -eq 0) {
            Write-Err "当前没有本地镜像。"
            Read-Host "按回车返回" | Out-Null
            continue
        }
        $allItems = @($all | ForEach-Object {
                "{0}    {1}:{2}    {3}    {4}" -f $_.Id, $_.Repository, $_.Tag, $_.Created, $_.Size
            })
        $pre = @()
        for ($i = 0; $i -lt $all.Count; $i++) {
            foreach ($b in $built) {
                if ($all[$i].Id -eq $b.Id) { $pre += $i }
            }
        }
        $pickedImages = Read-MultiSelect -Title "选择要导出的镜像（空格多选）" -Items $allItems -InitialSelected $pre
        if ($null -eq $pickedImages -or @($pickedImages).Count -eq 0) { continue }
        $toExport = @($pickedImages | ForEach-Object { $all[$_] })
    }

    $exportDir = Resolve-UserDir "请选择导出目录" $config.lastExportDir "选择镜像导出目录"
    if (-not $exportDir) { $exportDir = $DefaultExportDir }
    $config.lastExportDir = $exportDir
    Save-Config $config

    Draw-Header
    Write-Host "导出目录: $exportDir"
    $count = Export-Images -Images $toExport -ExportDir $exportDir
    Write-Host ""
    Write-Ok ("完成，成功导出 {0} 个镜像。" -f $count)

    $again = Confirm-YesNo "还要处理其他项目吗？" $false
    if (-not $again) { Pause-Exit 0 }
    } catch {
        Draw-Header
        Write-Err $_.Exception.Message
        Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
        Read-Host "按回车继续" | Out-Null
    }
}
