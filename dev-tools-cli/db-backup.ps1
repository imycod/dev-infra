#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$OutputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
try { [Console]::InputEncoding = [Text.UTF8Encoding]::new($false) } catch {}
$Host.UI.RawUI.WindowTitle = "数据库备份 / 清空"

$ConfigDir = Join-Path $env:LOCALAPPDATA "db-backup"
$ConfigFile = Join-Path $ConfigDir "profiles.json"
$DefaultSaveDir = Join-Path ([Environment]::GetFolderPath("Desktop")) "db-backups"
$SystemDbs = @("information_schema", "performance_schema", "mysql", "sys")
$SkipTruncateTables = @("migrations", "typeorm_metadata")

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

function Protect-Password([string]$plain) {
    $secure = ConvertTo-SecureString $plain -AsPlainText -Force
    ConvertFrom-SecureString $secure
}

function Unprotect-Password([string]$encrypted) {
    try {
        $secure = ConvertTo-SecureString $encrypted
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try {
            return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    } catch {
        return $null
    }
}

function Load-Profiles {
    if (-not (Test-Path $ConfigFile)) {
        return @{ version = 1; lastProfileId = $null; profiles = @() }
    }
    try {
        $raw = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8
        $data = $raw | ConvertFrom-Json
        if ($null -eq $data) {
            return @{ version = 1; lastProfileId = $null; profiles = @() }
        }
        if (-not ($data.PSObject.Properties.Name -contains "profiles") -or -not $data.profiles) {
            $data | Add-Member -NotePropertyName profiles -NotePropertyValue @() -Force
        }
        if (-not ($data.PSObject.Properties.Name -contains "lastProfileId")) {
            $data | Add-Member -NotePropertyName lastProfileId -NotePropertyValue $null -Force
        }
        return $data
    } catch {
        return @{ version = 1; lastProfileId = $null; profiles = @() }
    }
}

function Save-Profiles($data) {
    Ensure-ConfigDir
    $json = $data | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText($ConfigFile, $json, [Text.UTF8Encoding]::new($false))
}

function Get-ProfileList($data) {
    @($data.profiles)
}

function New-ProfileId { [guid]::NewGuid().ToString("N").Substring(0, 8) }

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

function Read-Password([string]$prompt = "密码") {
    $secure = Read-Host $prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Parse-Address([string]$text, [int]$defaultPort = 3306) {
    $text = $text.Trim()
    if ($text -match '^(?<h>.+):(?<p>\d+)$') {
        return @{ Host = $Matches.h; Port = [int]$Matches.p }
    }
    return @{ Host = $text; Port = $defaultPort }
}

function Find-MysqlExe {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    $whereMysql = & where.exe mysql 2>$null | Select-Object -First 1
    $whereDump = & where.exe mysqldump 2>$null | Select-Object -First 1
    $ErrorActionPreference = $prev
    $candidates = @(
        "C:\Program Files\MySQL\MySQL Server 8.4\bin",
        "C:\Program Files\MySQL\MySQL Server 8.0\bin",
        "C:\Program Files\MariaDB 11.4\bin",
        "C:\xampp\mysql\bin"
    )
    $mysql = $null
    $dump = $null
    if ($whereMysql) { $mysql = $whereMysql.Trim() }
    if ($whereDump) { $dump = $whereDump.Trim() }
    foreach ($dir in $candidates) {
        $m = Join-Path $dir "mysql.exe"
        $d = Join-Path $dir "mysqldump.exe"
        if (-not $mysql -and (Test-Path $m)) { $mysql = $m }
        if (-not $dump -and (Test-Path $d)) { $dump = $d }
    }
    if ($mysql -and $dump) { return @{ Mysql = $mysql; Dump = $dump } }
    return $null
}

function Get-MysqlContainer {
    $docker = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $docker) { return $null }
    $ps = & docker ps --format "{{.Names}}`t{{.Ports}}" 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $rows = @()
    foreach ($line in @($ps)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line -split "`t", 2
        $rows += [pscustomobject]@{ Name = $parts[0]; Ports = $(if ($parts.Count -gt 1) { $parts[1] } else { "" }) }
    }
    $mysqlRows = @($rows | Where-Object { $_.Name -match "mysql" })
    if ($mysqlRows.Count -eq 0) { return $null }
    $named = $mysqlRows | Where-Object { $_.Name -eq "mysql8" } | Select-Object -First 1
    if ($named) { return $named }
    return $mysqlRows[0]
}

function Get-Client {
    $exe = Find-MysqlExe
    if ($exe) {
        return @{ Mode = "exe"; Mysql = $exe.Mysql; Dump = $exe.Dump }
    }
    $container = Get-MysqlContainer
    if ($container) {
        return @{ Mode = "docker"; Container = $container.Name; Ports = $container.Ports }
    }
    $docker = Get-Command docker -ErrorAction SilentlyContinue
    if ($docker) {
        return @{ Mode = "docker-run"; Image = "mysql:8.4" }
    }
    return $null
}

function Test-IsLocalHost([string]$hostName) {
    $h = $hostName.ToLowerInvariant()
    return @("127.0.0.1", "localhost", "::1") -contains $h
}

function Get-DockerTarget($profile, $client) {
    $isLocal = Test-IsLocalHost $profile.host
    $port = [string]$profile.port
    $ports = ""
    if ($client -is [hashtable] -and $client.ContainsKey("Ports") -and $client.Ports) {
        $ports = [string]$client.Ports
    }
    $mapsLocal = $false
    if ($ports) {
        $mapsLocal = $ports -match (":$port->3306")
    }
    if ($isLocal -and $client.Mode -eq "docker" -and $mapsLocal) {
        return @{ UseHost = $false; Host = "127.0.0.1"; Port = 3306 }
    }
    if ($isLocal -and $client.Mode -ne "exe") {
        return @{ UseHost = $true; Host = "host.docker.internal"; Port = [int]$profile.port }
    }
    return @{ UseHost = $true; Host = $profile.host; Port = [int]$profile.port }
}

function Invoke-MysqlCommand {
    param(
        $Client,
        $Profile,
        [string[]]$MysqlArgs,
        [switch]$Dump,
        [string]$OutFile,
        [string]$InputText
    )
    $password = $Profile._password
    $target = Get-DockerTarget $Profile $Client
    $needStdin = -not [string]::IsNullOrEmpty($InputText)

    if ($Client.Mode -eq "exe") {
        $exe = if ($Dump) { $Client.Dump } else { $Client.Mysql }
        $args = @(
            "-h$($Profile.host)",
            "-P$($Profile.port)",
            "-u$($Profile.user)"
        ) + $MysqlArgs
        return Invoke-ProcessBytes -FileName $exe -Arguments $args -EnvPairs @{ MYSQL_PWD = $password } -OutFile $OutFile -InputText $InputText
    }

    if ($Client.Mode -eq "docker") {
        $tool = if ($Dump) { "mysqldump" } else { "mysql" }
        $conn = @("-u$($Profile.user)")
        if ($target.UseHost) {
            $conn += @("-h$($target.Host)", "-P$($target.Port)")
        }
        $dockerArgs = @("exec")
        if ($needStdin) { $dockerArgs += "-i" }
        $dockerArgs += @("-e", "MYSQL_PWD=$password", $Client.Container, $tool) + $conn + $MysqlArgs
        return Invoke-ProcessBytes -FileName "docker" -Arguments $dockerArgs -OutFile $OutFile -InputText $InputText
    }

    $tool = if ($Dump) { "mysqldump" } else { "mysql" }
    $conn = @(
        "-h$($target.Host)",
        "-P$($target.Port)",
        "-u$($Profile.user)"
    )
    $dockerArgs = @("run", "--rm")
    if ($needStdin) { $dockerArgs += "-i" }
    $dockerArgs += @(
        "-e", "MYSQL_PWD=$password",
        $Client.Image,
        $tool
    ) + $conn + $MysqlArgs
    return Invoke-ProcessBytes -FileName "docker" -Arguments $dockerArgs -OutFile $OutFile -InputText $InputText
}

function ConvertTo-ArgLine([string[]]$list) {
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($item in $list) {
        $s = [string]$item
        if ($s -match '[\s"]') {
            [void]$parts.Add('"' + ($s -replace '\\', '\\' -replace '"', '\"') + '"')
        } else {
            [void]$parts.Add($s)
        }
    }
    return ($parts -join " ")
}

function Invoke-ProcessBytes {
    param(
        [string]$FileName,
        [string[]]$Arguments,
        [hashtable]$EnvPairs,
        [string]$OutFile,
        [string]$InputText
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = ConvertTo-ArgLine $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = -not [string]::IsNullOrEmpty($InputText)
    $psi.CreateNoWindow = $true
    if ($EnvPairs) {
        foreach ($key in $EnvPairs.Keys) {
            $psi.EnvironmentVariables[$key] = [string]$EnvPairs[$key]
        }
    }
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    if ($psi.RedirectStandardInput) {
        $proc.StandardInput.Write($InputText)
        $proc.StandardInput.Close()
    }
    if ($OutFile) {
        $outStream = $proc.StandardOutput.BaseStream
        $fileStream = [IO.File]::Create($OutFile)
        try {
            $outStream.CopyTo($fileStream)
        } finally {
            $fileStream.Dispose()
        }
        $err = [string]$proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        return @{ Code = $proc.ExitCode; Stdout = ""; Stderr = $err }
    }
    $stdout = [string]$proc.StandardOutput.ReadToEnd()
    $stderr = [string]$proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return @{ Code = $proc.ExitCode; Stdout = $stdout; Stderr = $stderr }
}

function Get-MysqlErrorText($result) {
    $text = (($result.Stderr, $result.Stdout) -join "`n")
    $text = $text -replace "mysql: \[Warning\] Using a password on the command line interface can be insecure\.\s*", ""
    return $text.Trim()
}

function Test-DbConnection($client, $profile) {
    $result = Invoke-MysqlCommand -Client $client -Profile $profile -MysqlArgs @("-N", "-s", "-e", "SELECT 1;")
    if ($result.Code -eq 0) {
        return @{ Ok = $true; Message = "连接成功" }
    }
    $msg = Get-MysqlErrorText $result
    if (-not $msg) { $msg = "无法连接到 $($profile.host):$($profile.port)" }
    return @{ Ok = $false; Message = $msg }
}

function Get-DatabaseNames($client, $profile) {
    $result = Invoke-MysqlCommand -Client $client -Profile $profile -MysqlArgs @("-N", "-s", "-e", "SHOW DATABASES;")
    if ($result.Code -ne 0) {
        throw "读取数据库列表失败：$(Get-MysqlErrorText $result)"
    }
    $names = @()
    foreach ($line in ($result.Stdout -split "\r?\n")) {
        $name = $line.Trim()
        if (-not $name) { continue }
        if ($SystemDbs -contains $name) { continue }
        $names += $name
    }
    return $names
}

function Draw-Header {
    Clear-Host
    Write-Host "========================================" -ForegroundColor DarkCyan
    Write-Host "        数据库备份 / 清空工具" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor DarkCyan
    Write-Host ""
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
        [string[]]$Items
    )
    if ($Items.Count -eq 0) { return @() }
    $selected = New-Object System.Collections.Generic.HashSet[int]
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
                foreach ($i in $selected) { [void]$result.Add([int]$i) }
                if ($result.Count -gt 1) { $result.Sort() }
                return , $result.ToArray()
            }
            "Escape" { return $null }
        }
    }
}

function New-ConnectionProfile([string]$kind) {
    Draw-Header
    if ($kind -eq "local") {
        Write-Host "新建本地开发连接"
        $address = Read-Line "地址 (host 或 host:port)" "127.0.0.1:3306"
        $user = Read-Line "账号" "root"
        $name = "本地开发"
    } else {
        Write-Host "新建远程连接"
        $address = Read-Line "地址 (host 或 host:port)"
        $user = Read-Line "账号" "root"
        $name = Read-Line "连接名称" $address
    }
    $parsed = Parse-Address $address
    $password = Read-Password "密码"
    return @{
        id = New-ProfileId
        name = $name
        kind = $kind
        host = $parsed.Host
        port = $parsed.Port
        user = $user
        password = Protect-Password $password
        _password = $password
    }
}

function Hydrate-Profile($profile) {
    $plain = Unprotect-Password $profile.password
    $obj = [ordered]@{
        id = $profile.id
        name = $profile.name
        kind = $profile.kind
        host = $profile.host
        port = [int]$profile.port
        user = $profile.user
        password = $profile.password
        _password = $plain
    }
    return [pscustomobject]$obj
}

function Upsert-Profile($data, $profile) {
    $save = @{
        id = [string]$profile.id
        name = [string]$profile.name
        kind = [string]$profile.kind
        host = [string]$profile.host
        port = [int]$profile.port
        user = [string]$profile.user
        password = Protect-Password ([string]$profile._password)
    }
    $saveList = @()
    $replaced = $false
    foreach ($item in @(Get-ProfileList $data)) {
        if ($item.id -eq $save.id) {
            $saveList += $save
            $replaced = $true
        } else {
            $saveList += $item
        }
    }
    if (-not $replaced) { $saveList += $save }
    $data.profiles = $saveList
    $data.lastProfileId = $save.id
    Save-Profiles $data
}

function Repair-Credentials($client, $profile) {
    Draw-Header
    Write-Err "连接失败：$($profile.name)"
    Write-Host "$($profile.user)@$($profile.host):$($profile.port)"
    Write-Host ""
    $choice = Read-ArrowMenu -Title "请选择处理方式" -Items @(
        "重新输入账号密码",
        "修改地址后再试",
        "返回上一级"
    )
    if ($choice -lt 0 -or $choice -eq 2) { return $null }
    if ($choice -eq 1) {
        $address = Read-Line "地址 (host 或 host:port)" "$($profile.host):$($profile.port)"
        $parsed = Parse-Address $address
        $profile.host = $parsed.Host
        $profile.port = $parsed.Port
    }
    $profile.user = Read-Line "账号" $profile.user
    $profile._password = Read-Password "密码"
    $profile.password = Protect-Password $profile._password
    Write-Host ""
    Write-Info "正在重新检测连接..."
    $test = Test-DbConnection $client $profile
    if ($test.Ok) {
        Write-Ok $test.Message
        Start-Sleep -Milliseconds 400
        return $profile
    }
    Write-Err $test.Message
    Write-Host ""
    Read-Host "按回车继续" | Out-Null
    return Repair-Credentials $client $profile
}

function Select-Profile($data, $client) {
    $profiles = @(Get-ProfileList $data)
    $items = @()
    $actions = @()
    $defaultIndex = 0
    for ($i = 0; $i -lt $profiles.Count; $i++) {
        $p = $profiles[$i]
        $mark = ""
        if ($p.id -eq $data.lastProfileId) {
            $mark = "  (上次使用)"
            $defaultIndex = $i
        }
        $items += "$($p.name)  $($p.user)@$($p.host):$($p.port)$mark"
        $actions += @{ Type = "use"; Profile = $p }
    }
    $items += "+ 新建本地开发连接"
    $actions += @{ Type = "new"; Kind = "local" }
    $items += "+ 新建远程连接"
    $actions += @{ Type = "new"; Kind = "remote" }
    if ($profiles.Count -gt 0) {
        $items += "x 删除已保存连接"
        $actions += @{ Type = "delete" }
    }

    $choice = Read-ArrowMenu -Title "请选择数据库连接" -Items $items -Index $defaultIndex
    if ($choice -lt 0) { return $null }
    $action = $actions[$choice]
    if ($action.Type -eq "new") {
        return New-ConnectionProfile $action.Kind
    }
    if ($action.Type -eq "delete") {
        $delItems = @($profiles | ForEach-Object { "$($_.name)  $($_.user)@$($_.host):$($_.port)" })
        $del = Read-ArrowMenu -Title "删除哪一条连接？" -Items $delItems
        if ($del -ge 0) {
            $id = $profiles[$del].id
            $data.profiles = @($profiles | Where-Object { $_.id -ne $id })
            if ($data.lastProfileId -eq $id) { $data.lastProfileId = $null }
            Save-Profiles $data
        }
        return Select-Profile (Load-Profiles) $client
    }
    return Hydrate-Profile $action.Profile
}

function Select-SaveDir {
    Draw-Header
    Write-Host "请选择备份保存位置"
    Write-Host ""
    Write-Host "默认目录: $DefaultSaveDir" -ForegroundColor DarkGray
    Write-Host "直接回车 = 使用默认目录" -ForegroundColor DarkGray
    Write-Host "输入 F  = 打开文件夹选择窗口" -ForegroundColor DarkGray
    Write-Host "也可直接粘贴完整路径" -ForegroundColor DarkGray
    Write-Host ""
    $input = Read-Host "保存路径"
    if ([string]::IsNullOrWhiteSpace($input)) {
        Write-Info "未选择路径，使用默认目录。"
        return $DefaultSaveDir
    }
    if ($input.Trim() -in @("F", "f")) {
        try {
            Add-Type -AssemblyName System.Windows.Forms | Out-Null
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            $dialog.Description = "选择数据库备份保存目录"
            if (Test-Path $DefaultSaveDir) { $dialog.SelectedPath = $DefaultSaveDir }
            $dialog.ShowNewFolderButton = $true
            $result = $dialog.ShowDialog()
            if ($result -eq [Windows.Forms.DialogResult]::OK -and $dialog.SelectedPath) {
                return $dialog.SelectedPath
            }
        } catch {
            Write-Warn "无法打开文件夹窗口，请手动输入路径。"
            $input = Read-Host "保存路径"
            if ([string]::IsNullOrWhiteSpace($input)) {
                Write-Info "未选择路径，使用默认目录。"
                return $DefaultSaveDir
            }
            return $input.Trim()
        }
        Write-Info "未选择路径，使用默认目录。"
        return $DefaultSaveDir
    }
    return $input.Trim()
}

function Get-Timestamp {
    Get-Date -Format "yyyyMMdd-HHmmss"
}

function Escape-MysqlString([string]$value) {
    return ($value -replace '\\', '\\' -replace "'", "''")
}

function Quote-MysqlIdent([string]$name) {
    return '`' + ($name.Replace('`', '``')) + '`'
}

function Test-SystemDatabase([string]$name) {
    return $SystemDbs -contains $name.ToLowerInvariant()
}

function Test-SkipTruncateTable([string]$name) {
    return $SkipTruncateTables -contains $name.ToLowerInvariant()
}

function Get-TableNames($client, $profile, [string]$db) {
    $sql = "SELECT TABLE_NAME FROM information_schema.tables WHERE table_schema = '" + (Escape-MysqlString $db) + "' AND table_type = 'BASE TABLE';"
    $result = Invoke-MysqlCommand -Client $client -Profile $profile -MysqlArgs @("-N", "-s", "-e", $sql)
    if ($result.Code -ne 0) {
        throw "读取表列表失败：$(Get-MysqlErrorText $result)"
    }
    $names = @()
    foreach ($line in ($result.Stdout -split "\r?\n")) {
        $name = $line.Trim()
        if ($name) { $names += $name }
    }
    return @($names)
}

function Split-ClearableTables([string[]]$Tables) {
    $clear = New-Object System.Collections.ArrayList
    $skip = New-Object System.Collections.ArrayList
    foreach ($table in @($Tables)) {
        if (Test-SkipTruncateTable $table) {
            [void]$skip.Add($table)
        } else {
            [void]$clear.Add($table)
        }
    }
    return @{
        Clear = @($clear.ToArray())
        Skip = @($skip.ToArray())
    }
}

function Clear-DatabaseData {
    param($Client, $Profile, [string]$Database, [string[]]$Tables)
    $split = Split-ClearableTables $Tables
    $dbIdent = Quote-MysqlIdent $Database
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("SET NAMES utf8mb4;")
    [void]$lines.Add("SET FOREIGN_KEY_CHECKS=0;")
    [void]$lines.Add("SET UNIQUE_CHECKS=0;")
    [void]$lines.Add("USE $dbIdent;")
    foreach ($table in @($split.Clear)) {
        [void]$lines.Add("TRUNCATE TABLE $dbIdent." + (Quote-MysqlIdent $table) + ";")
    }
    [void]$lines.Add("SET UNIQUE_CHECKS=1;")
    [void]$lines.Add("SET FOREIGN_KEY_CHECKS=1;")
    $sql = ($lines.ToArray() -join "`n") + "`n"
    $result = Invoke-MysqlCommand -Client $Client -Profile $Profile -MysqlArgs @("--default-character-set=utf8mb4") -InputText $sql
    if ($result.Code -ne 0) {
        throw "清空失败：$(Get-MysqlErrorText $result)"
    }
}

function Backup-Databases {
    param($Client, $Profile, [string[]]$Databases, [string]$Mode, [string]$SaveDir)
    if (-not (Test-Path $SaveDir)) {
        New-Item -ItemType Directory -Path $SaveDir -Force | Out-Null
    }
    $stamp = Get-Timestamp
    $modeName = if ($Mode -eq "schema") { "schema" } else { "full" }
    $common = @(
        "--default-character-set=utf8mb4",
        "--set-charset",
        "--single-transaction",
        "--routines",
        "--triggers",
        "--events",
        "--hex-blob",
        "--set-gtid-purged=OFF"
    )
    if ($Mode -eq "schema") { $common += "--no-data" }

    $ok = @()
    $fail = @()
    foreach ($db in $Databases) {
        $file = Join-Path $SaveDir "$db-$modeName-$stamp.sql"
        Write-Info "正在导出 $db ..."
        $result = Invoke-MysqlCommand -Client $Client -Profile $Profile -Dump -MysqlArgs ($common + @($db)) -OutFile $file
        $size = if (Test-Path $file) { (Get-Item $file).Length } else { 0 }
        if ($result.Code -ne 0 -or $size -le 0) {
            $err = Get-MysqlErrorText $result
            if (Test-Path $file) { Remove-Item -LiteralPath $file -Force }
            $fail += [pscustomobject]@{ Name = $db; Error = $err }
            Write-Err "失败：$db  $err"
            continue
        }
        $header = New-Object byte[] ([Math]::Min(400, $size))
        $fs = [IO.File]::OpenRead($file)
        try { [void]$fs.Read($header, 0, $header.Length) } finally { $fs.Dispose() }
        $preview = [Text.Encoding]::UTF8.GetString($header)
        if ($preview -notmatch "utf8" -and $preview -notmatch "SET NAMES") {
            Write-Warn "警告：$db 未检测到 utf8 字符集声明"
        }
        $ok += [pscustomobject]@{ Name = $db; File = $file; Size = $size }
        Write-Ok ("完成：{0}  ({1:N1} KB)" -f $db, ($size / 1024))
    }
    return @{ Ok = $ok; Fail = $fail }
}

function Main {
    Draw-Header
    Write-Info "正在检测备份客户端..."
    $client = Get-Client
    if (-not $client) {
        Write-Err "未找到 mysql/mysqldump，也没有可用的 Docker MySQL 容器。"
        Write-Host "请先启动本地 Docker 中的 MySQL，或安装 MySQL 客户端后再试。"
        Pause-Exit 1
    }
    if ($client.Mode -eq "exe") {
        Write-Ok "使用本地客户端"
    } elseif ($client.Mode -eq "docker") {
        Write-Ok "使用 Docker 容器 $($client.Container) 中的 mysqldump"
    } else {
        Write-Ok "将通过临时 Docker 容器 mysql:8.4 作为客户端"
    }
    Start-Sleep -Milliseconds 400

    $data = Load-Profiles
    $profile = $null
    while (-not $profile) {
        $profile = Select-Profile $data $client
        if (-not $profile) { Pause-Exit 0 }
        if (-not $profile._password) {
            Draw-Header
            Write-Warn "未能读取已保存密码，需要重新输入。"
            $profile._password = Read-Password "密码"
            $profile.password = Protect-Password $profile._password
        }

        Draw-Header
        Write-Info "正在检测连接  $($profile.user)@$($profile.host):$($profile.port) ..."
        $test = Test-DbConnection $client $profile
        if ($test.Ok) {
            Write-Ok $test.Message
            Upsert-Profile $data $profile
            $data = Load-Profiles
            Start-Sleep -Milliseconds 500
            break
        }
        Write-Err $test.Message
        Start-Sleep -Milliseconds 600
        $profile = Repair-Credentials $client $profile
        if ($profile) {
            Upsert-Profile $data $profile
            $data = Load-Profiles
            break
        }
        $data = Load-Profiles
    }

    Draw-Header
    Write-Info "正在读取数据库列表..."
    try {
        $databases = @(Get-DatabaseNames $client $profile)
    } catch {
        Write-Err $_.Exception.Message
        Pause-Exit 1
    }
    if ($databases.Count -eq 0) {
        Write-Warn "该连接下没有可操作的业务数据库。"
        Pause-Exit 0
    }

    $actionIndex = Read-ArrowMenu -Title "请选择操作" -Items @(
        "备份数据库",
        "清空某个数据库的全部数据（保留表结构）"
    )
    if ($actionIndex -lt 0) { Pause-Exit 0 }

    if ($actionIndex -eq 1) {
        $dbIndex = Read-ArrowMenu -Title "选择要清空数据的数据库（只选一个）" -Items $databases
        if ($dbIndex -lt 0) { Pause-Exit 0 }
        $targetDb = [string]$databases[$dbIndex]
        if (Test-SystemDatabase $targetDb) {
            Write-Err "系统库不允许清空：$targetDb"
            Pause-Exit 1
        }

        Draw-Header
        Write-Info "正在读取 $targetDb 的表..."
        try {
            $allTables = @(Get-TableNames $client $profile $targetDb)
        } catch {
            Write-Err $_.Exception.Message
            Pause-Exit 1
        }
        $split = Split-ClearableTables $allTables
        $tables = @($split.Clear)
        $skipped = @($split.Skip)

        Draw-Header
        Write-Err "即将清空数据库全部数据，表结构会保留。"
        Write-Host ""
        Write-Host "连接    : $($profile.user)@$($profile.host):$($profile.port)"
        Write-Host "数据库  : $targetDb"
        Write-Host ("数据表  : {0} 张" -f $tables.Count)
        if ($skipped.Count -gt 0) {
            Write-Warn ("跳过    : {0}（保留迁移记录）" -f ($skipped -join ", "))
        }
        if ($profile.kind -eq "remote") {
            Write-Host ""
            Write-Warn "这是远程连接，请确认不是生产库。"
        }
        if ($tables.Count -eq 0) {
            Write-Host ""
            Write-Ok "没有可清空的业务表。"
            Pause-Exit 0
        }
        Write-Host ""
        Write-Host "预览表名：" -ForegroundColor DarkGray
        $preview = @($tables | Select-Object -First 12)
        foreach ($t in $preview) { Write-Host ("  " + $t) }
        if ($tables.Count -gt 12) {
            Write-Host ("  ... 还有 {0} 张表" -f ($tables.Count - 12))
        }
        Write-Host ""
        $typed = Read-Line "请输入数据库名称以确认清空"
        if ($typed -ne $targetDb) {
            Write-Err "名称不一致，已取消。"
            Pause-Exit 0
        }

        $prep = Read-ArrowMenu -Title "清空前是否先备份 $targetDb ？" -Items @(
            "先全量备份再清空（推荐）",
            "直接清空，不备份"
        )
        if ($prep -lt 0) { Pause-Exit 0 }
        if ($prep -eq 0) {
            $saveDir = Select-SaveDir
            Draw-Header
            Write-Info "正在备份 $targetDb ..."
            $backup = Backup-Databases -Client $client -Profile $profile -Databases @($targetDb) -Mode "full" -SaveDir $saveDir
            if ($backup.Fail.Count -gt 0) {
                Write-Err "备份失败，已中止清空。"
                Pause-Exit 1
            }
            Write-Ok "备份完成，开始清空。"
            Start-Sleep -Milliseconds 400
        }

        $go = Read-ArrowMenu -Title "最后确认：清空 $targetDb 的全部数据？" -Items @("确认清空", "取消")
        if ($go -ne 0) { Pause-Exit 0 }

        Draw-Header
        Write-Info "正在清空 $targetDb ($($tables.Count) 张表) ..."
        try {
            Clear-DatabaseData -Client $client -Profile $profile -Database $targetDb -Tables $allTables
        } catch {
            Write-Err $_.Exception.Message
            Pause-Exit 1
        }
        Write-Ok "已清空 $targetDb 的业务数据，表结构仍在。"
        if ($skipped.Count -gt 0) {
            Write-Ok ("已保留 {0}" -f ($skipped -join ", "))
        }
        Pause-Exit 0
    }

    $picked = Read-MultiSelect -Title "选择要备份的数据库（可多选）" -Items $databases
    if ($null -eq $picked) { Pause-Exit 0 }
    if ($picked.Count -eq 0) {
        Write-Warn "未选择任何数据库。"
        Pause-Exit 0
    }
    $selectedDbs = @($picked | ForEach-Object { $databases[$_] })

    $modeIndex = Read-ArrowMenu -Title "选择备份方式" -Items @(
        "全量保存（结构 + 数据）",
        "仅保存结构"
    )
    if ($modeIndex -lt 0) { Pause-Exit 0 }
    $mode = if ($modeIndex -eq 1) { "schema" } else { "full" }

    $saveDir = Select-SaveDir
    Draw-Header
    Write-Host "连接    : $($profile.user)@$($profile.host):$($profile.port)"
    Write-Host "数据库  : $($selectedDbs -join ', ')"
    Write-Host "方式    : $(if ($mode -eq 'schema') { '仅结构' } else { '全量' })"
    Write-Host "保存到  : $saveDir"
    Write-Host ""
    $go = Read-ArrowMenu -Title "确认开始备份？" -Items @("开始备份", "取消")
    if ($go -ne 0) { Pause-Exit 0 }

    Draw-Header
    $result = Backup-Databases -Client $client -Profile $profile -Databases $selectedDbs -Mode $mode -SaveDir $saveDir
    Write-Host ""
    if ($result.Ok.Count -gt 0) {
        Write-Ok "备份完成 $($result.Ok.Count) 个数据库："
        foreach ($item in $result.Ok) {
            Write-Host ("  " + $item.File)
        }
    }
    if ($result.Fail.Count -gt 0) {
        Write-Err "失败 $($result.Fail.Count) 个："
        foreach ($item in $result.Fail) {
            Write-Host ("  " + $item.Name + "  " + $item.Error)
        }
        Pause-Exit 1
    }
    Pause-Exit 0
}

try {
    Main
} catch {
    Write-Err $_.Exception.Message
    Pause-Exit 1
}
