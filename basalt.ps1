# Basalt launcher: pick a JSON config from <repo>\configs by model and context,
# or start/stop a detached server with a saved default config.
$ErrorActionPreference = 'Stop'

$Here = $PSScriptRoot
if (-not $Here) { $Here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$Repo = [System.IO.Path]::GetFullPath((Join-Path $Here '..\..'))
$Exe = Join-Path $Repo 'bin\basalt.exe'
$ConfigDir = Join-Path $Repo 'configs'
$StateDir = Join-Path $Repo '.basalt-state'
$DefaultFile = Join-Path $StateDir 'launcher-default.json'
$ServerFile = Join-Path $StateDir 'launcher-server.json'
$LogFile = Join-Path $StateDir 'server.log'
$StartTimeoutSeconds = 300
$FallbackPort = 8080

function Fail {
    param([string]$Message, [string[]]$Lines = @())
    [Console]::Error.WriteLine($Message)
    foreach ($line in $Lines) { [Console]::Error.WriteLine($line) }
    exit 2
}

function ConvertTo-ContextTokens {
    param([string]$Text)
    if ($null -eq $Text) { return $null }
    $t = $Text.Trim()
    if ($t -eq '') { return $null }
    if ($t -match '^[0-9][0-9,_]*$') {
        $digits = $t -replace '[, _]', ''
        if ($digits -match '^\d+$') {
            $v = [int64]0
            if ([int64]::TryParse($digits, [ref]$v)) {
                if ($v -gt 0) { return $v }
            }
        }
        return $null
    }
    $m = [regex]::Match($t, '^(?<num>\d+(?:\.\d+)?)\s*(?<unit>ki|k|mi|m)$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) { return $null }
    $num = [decimal]0
    if (-not [decimal]::TryParse($m.Groups['num'].Value, [System.Globalization.NumberStyles]::AllowDecimalPoint, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$num)) { return $null }
    $unit = $m.Groups['unit'].Value.ToLowerInvariant()
    if ($unit -eq 'k') { $mult = [decimal]1000 }
    elseif ($unit -eq 'ki') { $mult = [decimal]1024 }
    elseif ($unit -eq 'm') { $mult = [decimal]1000000 }
    elseif ($unit -eq 'mi') { $mult = [decimal]1048576 }
    else { return $null }
    $val = $num * $mult
    if ($val -ne [decimal]::Truncate($val)) { return $null }
    if ($val -le 0 -or $val -gt [decimal][int64]::MaxValue) { return $null }
    return [int64]$val
}

function Format-Context {
    param([int64]$Tokens)
    if ($Tokens % 1000 -eq 0) { return ('{0}k' -f ($Tokens / 1000)) }
    if ($Tokens % 1024 -eq 0) { return ('{0}ki' -f ($Tokens / 1024)) }
    return [string]$Tokens
}

function Format-ConfigLabel {
    param($Entry)
    return ("{0} {1}" -f $Entry.ModelKey, (Format-Context $Entry.Context))
}

function Get-ConfigEntries {
    $entries = @()
    if (-not (Test-Path -LiteralPath $ConfigDir -PathType Container)) { return $entries }
    $files = @(Get-ChildItem -LiteralPath $ConfigDir -Filter '*.json' -File | Sort-Object Name)
    foreach ($file in $files) {
        # The server writes <config>.totals.json token-count files next to configs; those are not launcher configs.
        if ($file.Name -like '*.totals.json') { continue }
        try {
            $cfg = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            [Console]::Error.WriteLine("warning: skipping configs\$($file.Name): $_")
            continue
        }
        if ($null -eq $cfg -or $null -eq $cfg.PSObject.Properties['models']) {
            [Console]::Error.WriteLine("warning: skipping configs\$($file.Name): no models list")
            continue
        }
        $i = 0
        foreach ($model in @($cfg.models)) {
            if ($null -eq $model -or $null -eq $model.PSObject.Properties['model']) {
                [Console]::Error.WriteLine("warning: skipping configs\$($file.Name) models[$i]: no model path")
                $i++
                continue
            }
            $modelPath = [string]$model.model
            $leaf = [System.IO.Path]::GetFileName(($modelPath -replace '/', '\'))
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($leaf)
            $key = (($stem -split '-')[0]).ToLowerInvariant()
            $ctx = [int64]8192
            $ctxProp = $model.PSObject.Properties['max-context']
            if ($null -ne $ctxProp -and $null -ne $ctxProp.Value) {
                try { $ctx = [int64]$ctxProp.Value } catch {
                    [Console]::Error.WriteLine("warning: skipping configs\$($file.Name) models[$i]: bad max-context")
                    $i++
                    continue
                }
            }
            $entries += [pscustomobject]@{
                ModelKey = $key
                ModelStem = $stem
                Context = $ctx
                FileName = $file.Name
                FullName = $file.FullName
            }
            $i++
        }
    }
    return $entries
}

function Get-ModelHits {
    param([object[]]$Entries, [string]$Name)
    $lower = $Name.ToLowerInvariant()
    return @($Entries | Where-Object { $_.ModelKey.ToLowerInvariant() -eq $lower -or $_.ModelStem.ToLowerInvariant() -eq $lower })
}

function Get-ConfigLines {
    param([object[]]$Entries)
    if (@($Entries).Count -eq 0) { return @("  (no configs found in $ConfigDir)") }
    $sorted = @($Entries | Sort-Object ModelKey, Context, FileName)
    $labels = @()
    foreach ($e in $sorted) { $labels += (Format-ConfigLabel $e) }
    $width = 0
    foreach ($l in $labels) { if ($l.Length -gt $width) { $width = $l.Length } }
    $lines = @()
    for ($j = 0; $j -lt $sorted.Count; $j++) {
        $e = $sorted[$j]
        $label = $labels[$j].PadRight($width)
        $lines += ("  basalt {0}   -> configs\{1}  ({2}, {3} tokens)" -f $label, $e.FileName, $e.ModelStem, $e.Context.ToString('N0'))
    }
    return $lines
}

function Resolve-ConfigTarget {
    param([string]$ModelArg, [string]$ContextArg, [object[]]$Entries)
    $modelHits = @(Get-ModelHits $Entries $ModelArg)
    if ($modelHits.Count -eq 0) {
        $lines = @('Available configs:') + @(Get-ConfigLines $Entries)
        Fail "Unknown model '$ModelArg'." $lines
    }
    $ctx = ConvertTo-ContextTokens $ContextArg
    if ($null -eq $ctx) {
        $lines = @("Contexts available for '$ModelArg':") + @(Get-ConfigLines $modelHits)
        Fail "Invalid context '$ContextArg' for '$ModelArg'. Use a number like 400k, 400000, or 256ki." $lines
    }
    $targets = @($modelHits | Where-Object { $_.Context -eq $ctx })
    if ($targets.Count -eq 0) {
        $lines = @("Contexts available for '$ModelArg':") + @(Get-ConfigLines $modelHits)
        Fail "No config for '$ModelArg' at $ContextArg ($ctx tokens)." $lines
    }
    if ($targets.Count -gt 1) {
        $lines = @("Configs matching '$ModelArg' at $ctx tokens:") + @(Get-ConfigLines $targets)
        Fail "Ambiguous config for '$ModelArg' at $ctx tokens; multiple files match." $lines
    }
    return $targets[0]
}

function Ensure-StateDir {
    if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
        New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    }
}

function Read-Default {
    if (-not (Test-Path -LiteralPath $DefaultFile -PathType Leaf)) { return $null }
    try {
        $d = Get-Content -LiteralPath $DefaultFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $d -or $null -eq $d.PSObject.Properties['config']) { return $null }
        if ([string]::IsNullOrWhiteSpace([string]$d.config)) { return $null }
        return $d
    } catch { return $null }
}

function Resolve-DefaultTarget {
    param([object[]]$Entries)
    $d = Read-Default
    if ($null -eq $d) {
        $lines = @('Set one with: basalt default <model> <context>', 'Available configs:') + @(Get-ConfigLines $Entries)
        Fail "No default config set. Use: basalt default <model> <context>" $lines
    }
    $name = [string]$d.config
    $match = @($Entries | Where-Object { $_.FileName -ieq $name })
    if ($match.Count -eq 1) { return $match[0] }
    $lines = @("Default points at configs\$name, which was not found.", 'Run: basalt default <model> <context>', 'Available configs:') + @(Get-ConfigLines $Entries)
    Fail "Default config not found: configs\$name" $lines
}

function Get-ConfigPort {
    param($Entry)
    $port = $FallbackPort
    try {
        $cfg = Get-Content -LiteralPath $Entry.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $cfg.PSObject.Properties['server'] -and $null -ne $cfg.server -and $null -ne $cfg.server.PSObject.Properties['port']) {
            $p = 0
            if ([int]::TryParse([string]$cfg.server.port, [ref]$p) -and $p -gt 0 -and $p -lt 65536) { $port = $p }
        }
    } catch { }
    return $port
}

function Get-ArgPort {
    param([string[]]$ServeArgs, [int]$Fallback)
    $port = $Fallback
    for ($i = 0; $i -lt $ServeArgs.Count; $i++) {
        $a = [string]$ServeArgs[$i]
        if ($a -eq '--port' -and ($i + 1) -lt $ServeArgs.Count) {
            $p = 0
            if ([int]::TryParse([string]$ServeArgs[$i + 1], [ref]$p) -and $p -gt 0 -and $p -lt 65536) { $port = $p }
            $i++
        } elseif ($a -match '^--port=(.+)$') {
            $p = 0
            if ([int]::TryParse($Matches[1], [ref]$p) -and $p -gt 0 -and $p -lt 65536) { $port = $p }
        }
    }
    return $port
}

function Get-Health {
    param([int]$Port)
    try {
        $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 2
        if ($resp.StatusCode -eq 200) { return ($resp.Content | ConvertFrom-Json) }
    } catch { }
    return $null
}

function Test-PortListening {
    param([int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(200, $false)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Test-TrackedProcess {
    param($State)
    if ($null -eq $State -or $null -eq $State.PSObject.Properties['pid']) { return $false }
    $procId = 0
    if (-not [int]::TryParse([string]$State.pid, [ref]$procId)) { return $false }
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($null -eq $proc) { return $false }
    if ($proc.ProcessName -ieq 'cmd') {
        try {
            $cim = Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction Stop
            if ($null -ne $cim -and $cim.CommandLine -and $cim.CommandLine -like '*basalt.exe*') { return $true }
        } catch { }
        return $false
    }
    try {
        if ($proc.Path) { return ([System.IO.Path]::GetFullPath($proc.Path) -ieq $Exe) }
    } catch { }
    return ($proc.ProcessName -ieq 'basalt')
}

function Get-DescendantPids {
    param([int]$RootPid)
    $result = @()
    try { $all = @(Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId) } catch { return $result }
    $known = @{}
    $known[[int]$RootPid] = $true
    $queue = New-Object System.Collections.ArrayList
    [void]$queue.Add([int]$RootPid)
    $i = 0
    while ($i -lt $queue.Count) {
        $cur = [int]$queue[$i]
        $i++
        foreach ($p in $all) {
            $child = [int]$p.ProcessId
            if ([int]$p.ParentProcessId -eq $cur -and -not $known.ContainsKey($child)) {
                $known[$child] = $true
                $result += $child
                [void]$queue.Add($child)
            }
        }
    }
    return $result
}

function Read-ServerState {
    if (-not (Test-Path -LiteralPath $ServerFile -PathType Leaf)) { return $null }
    try {
        $state = Get-Content -LiteralPath $ServerFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $state -or $null -eq $state.PSObject.Properties['pid']) { return $null }
        return $state
    } catch { return $null }
}

function Get-RunningState {
    $state = Read-ServerState
    if ($null -eq $state) {
        if (Test-Path -LiteralPath $ServerFile -PathType Leaf) { Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue }
        return $null
    }
    if (Test-TrackedProcess $state) { return $state }
    Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue
    return $null
}

function Start-Server {
    param($Entry, [string[]]$ServeArgs)
    Ensure-StateDir
    $running = Get-RunningState
    if ($null -ne $running) {
        $configName = Split-Path -Leaf ([string]$running.config)
        Write-Output ("Basalt is already running (pid {0}, {1}, configs\{2}). Use 'basalt stop' first to change it." -f $running.pid, $running.url, $configName)
        return
    }
    $port = Get-ArgPort -ServeArgs $ServeArgs -Fallback (Get-ConfigPort $Entry)
    if (Test-PortListening $port) {
        Fail ("Port {0} is already in use. Use '--port N' to choose another port." -f $port) @("Server not started.")
    }
    $label = Format-ConfigLabel $Entry
    $parts = @(('"' + $Exe + '"'), 'serve', '--config', ('"' + $Entry.FullName + '"'))
    foreach ($a in @($ServeArgs)) {
        $s = [string]$a
        if ($s -match '[\s"]') { $s = '"' + ($s -replace '"', '\"') + '"' }
        $parts += $s
    }
    Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
    $inner = ($parts -join ' ') + ' > "' + $LogFile + '" 2>&1'
    $cmdArgs = '/d /s /c "' + $inner + '"'
    try {
        # cmd.exe keeps the detached tree off the caller's stdio handles and waits for the server.
        $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList $cmdArgs -WorkingDirectory $Repo -WindowStyle Hidden -PassThru
    } catch {
        Fail "Failed to start bin\basalt.exe: $($_.Exception.Message)"
    }
    $url = "http://127.0.0.1:$port"
    $state = [ordered]@{
        pid = $proc.Id
        port = $port
        url = $url
        config = "configs\$($Entry.FileName)"
        model = $Entry.ModelKey
        context = $Entry.Context
        started = (Get-Date).ToString('o')
        log = $LogFile
    }
    ($state | ConvertTo-Json) | Set-Content -LiteralPath $ServerFile -Encoding UTF8
    Write-Output ("Starting Basalt {0} ({1}) on {2} (pid {3})..." -f $label, $Entry.FileName, $url, $proc.Id)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline = (Get-Date).AddSeconds($StartTimeoutSeconds)
    $lastPct = -1
    while ($true) {
        if ($proc.HasExited) {
            Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue
            $tail = @()
            if (Test-Path -LiteralPath $LogFile) { $tail = @(Get-Content -LiteralPath $LogFile -Tail 30 -ErrorAction SilentlyContinue) }
            $lines = @()
            if ($tail.Count -gt 0) { $lines += '--- last log lines ---'; $lines += $tail; $lines += '---' }
            $lines += "Log: $LogFile"
            Fail ("Basalt exited during startup (exit code {0})." -f $proc.ExitCode) $lines
        }
        $health = Get-Health $port
        if ($null -ne $health) {
            if ($null -ne $health.PSObject.Properties['loaded'] -and $health.loaded -eq $true) {
                $secs = [math]::Round($watch.Elapsed.TotalSeconds, 1)
                Write-Output ("Basalt is running at {0} (pid {1}, loaded in {2}s)." -f $url, $proc.Id, $secs)
                Write-Output ("Config: configs\{0}  Log: {1}" -f $Entry.FileName, $LogFile)
                return
            }
            if ($null -ne $health.PSObject.Properties['percent'] -and $null -ne $health.percent) {
                $pct = [int]$health.percent
                if ($pct -ne $lastPct -and ($lastPct -lt 0 -or ($pct - $lastPct) -ge 5)) {
                    Write-Output ("  loading {0}%..." -f $pct)
                    $lastPct = $pct
                }
            }
        }
        if ((Get-Date) -ge $deadline) {
            Fail ("Timed out after {0}s waiting for {1} to load." -f $StartTimeoutSeconds, $url) @("Server pid $($proc.Id) is still running. Log: $LogFile", "Stop it with: basalt stop")
        }
        Start-Sleep -Milliseconds 500
    }
}

function Stop-Server {
    $state = Get-RunningState
    if ($null -eq $state) {
        Write-Output 'Basalt is not running.'
        return
    }
    $procId = [int]$state.pid
    $port = 0
    if ($null -ne $state.PSObject.Properties['port']) { [void][int]::TryParse([string]$state.port, [ref]$port) }
    $pids = @($procId) + @(Get-DescendantPids $procId)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & taskkill.exe /PID $procId /T /F 2>&1 | Out-Null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $deadline = (Get-Date).AddSeconds(10)
    while ($true) {
        $alive = @($pids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        if ($alive.Count -eq 0) { break }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 100
    }
    $alive = @($pids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    if ($alive.Count -gt 0) {
        foreach ($p in $alive) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 300
        $alive = @($pids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    }
    if ($alive.Count -gt 0) {
        Fail ("Some Basalt processes did not exit: {0} (taskkill exited {1})." -f ($alive -join ', '), $code) @("Try: taskkill /PID $procId /T /F")
    }
    Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue
    if ($port -gt 0) {
        $deadline = (Get-Date).AddSeconds(5)
        while ((Test-PortListening $port) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
        if (Test-PortListening $port) { Write-Output ("Warning: port {0} is still accepting connections." -f $port) }
    }
    Write-Output ("Stopped Basalt (pid {0})." -f $procId)
}

function Show-Status {
    $state = Get-RunningState
    if ($null -eq $state) {
        Write-Output 'Basalt is not running.'
        exit 1
    }
    $port = 0
    [void][int]::TryParse([string]$state.port, [ref]$port)
    $health = $null
    if ($port -gt 0) { $health = Get-Health $port }
    $healthText = 'not responding'
    $detail = ''
    if ($null -ne $health) {
        if ($null -ne $health.PSObject.Properties['loaded'] -and $health.loaded -eq $true) { $healthText = 'loaded' }
        elseif ($null -ne $health.PSObject.Properties['loading'] -and $health.loading -eq $true) {
            $healthText = 'loading'
            if ($null -ne $health.PSObject.Properties['percent'] -and $null -ne $health.percent) { $healthText += " ($($health.percent)%)" }
        } elseif ($null -ne $health.PSObject.Properties['status']) { $healthText = [string]$health.status }
        $parts = @()
        if ($null -ne $health.PSObject.Properties['model'] -and $health.model) { $parts += "model=$($health.model)" }
        if ($null -ne $health.PSObject.Properties['max_context'] -and $health.max_context) { $parts += "max_context=$($health.max_context)" }
        if ($parts.Count -gt 0) { $detail = ' (' + ($parts -join ', ') + ')' }
    }
    $label = ''
    if ($null -ne $state.PSObject.Properties['model'] -and $null -ne $state.PSObject.Properties['context']) {
        $label = " ($($state.model) $(Format-Context ([int64]$state.context)))"
    }
    Write-Output ("Basalt is running: pid {0}, {1}" -f $state.pid, $state.url)
    Write-Output ("  Config: {0}{1}" -f $state.config, $label)
    Write-Output ("  Health: {0}{1}" -f $healthText, $detail)
    Write-Output ("  Log:    {0}" -f $state.log)
}

function Invoke-Engine {
    param([string[]]$Cli)
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { Fail "basalt.exe not found at $Exe" }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    Push-Location -LiteralPath $Repo
    try {
        & $Exe @Cli
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $prev
    }
    if ($null -eq $code) { $code = 0 }
    exit $code
}

function Show-Usage {
    param([object[]]$Entries)
    Write-Output 'Basalt launcher'
    Write-Output ''
    Write-Output 'Usage:'
    Write-Output '  basalt <model> <context> [args...]      run serve in the foreground with the matching config'
    Write-Output '  basalt start [model context] [args...]  start the server detached (saved default if omitted)'
    Write-Output '  basalt stop                             stop the server started by basalt start'
    Write-Output '  basalt status                           show the started server and its health'
    Write-Output '  basalt default [model context|--clear]  show or set the default config for start'
    Write-Output '  basalt list                             list available configs'
    Write-Output '  basalt help                             show this help'
    Write-Output '  basalt <engine args...>                 pass through to bin\basalt.exe (serve, generate, --version, ...)'
    Write-Output ''
    Write-Output 'Examples:'
    Write-Output '  basalt start'
    Write-Output '  basalt start qwen4 400k --port 8091'
    Write-Output '  basalt status'
    Write-Output '  basalt stop'
    Write-Output '  basalt qwen4 400k --port 8091'
    Write-Output ''
    $d = Read-Default
    if ($null -eq $d) { Write-Output 'Default: (not set; run: basalt default <model> <context>)' }
    elseif ($null -ne $d.PSObject.Properties['model'] -and $null -ne $d.PSObject.Properties['context']) {
        Write-Output ("Default: {0} {1} -> configs\{2}" -f $d.model, (Format-Context ([int64]$d.context)), $d.config)
    } else { Write-Output ("Default: configs\{0}" -f $d.config) }
    Write-Output "Repo:    $Repo"
    Write-Output "Configs: $ConfigDir"
    Write-Output ''
    Write-Output 'Available configs:'
    foreach ($line in @(Get-ConfigLines $Entries)) { Write-Output $line }
}

$cli = @($args)
if ($cli.Count -eq 0) {
    Show-Usage -Entries @(Get-ConfigEntries)
    exit 0
}
$first = [string]$cli[0]
$firstLower = $first.ToLowerInvariant()
if ($firstLower -eq 'list' -or $firstLower -eq 'ls') {
    Write-Output 'Available configs:'
    foreach ($line in @(Get-ConfigLines @(Get-ConfigEntries))) { Write-Output $line }
    exit 0
}
if ($firstLower -eq 'help' -or $firstLower -eq '-h' -or $firstLower -eq '--help') {
    Show-Usage -Entries @(Get-ConfigEntries)
    exit 0
}

if ($firstLower -eq 'default') {
    $entries = @(Get-ConfigEntries)
    if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
        Show-Usage -Entries $entries
        exit 0
    }
    if ($cli.Count -eq 1) {
        $d = Read-Default
        if ($null -eq $d) { Write-Output 'No default config set.' }
        else {
            $found = @($entries | Where-Object { $_.FileName -ieq [string]$d.config })
            if ($found.Count -eq 1) { Write-Output ("Default: {0} -> configs\{1}" -f (Format-ConfigLabel $found[0]), $found[0].FileName) }
            else { Write-Output ("Default: configs\{0} (missing)" -f $d.config) }
        }
        exit 0
    }
    if ($cli.Count -eq 2 -and ([string]$cli[1]).ToLowerInvariant() -eq '--clear') {
        if (Test-Path -LiteralPath $DefaultFile -PathType Leaf) { Remove-Item -LiteralPath $DefaultFile -Force }
        Write-Output 'Default config cleared.'
        exit 0
    }
    if ($cli.Count -ne 3) {
        $lines = @("Usage: basalt default <model> <context> | basalt default | basalt default --clear", '', 'Available configs:') + @(Get-ConfigLines $entries)
        Fail 'Invalid arguments for basalt default.' $lines
    }
    $target = Resolve-ConfigTarget ([string]$cli[1]) ([string]$cli[2]) $entries
    Ensure-StateDir
    $d = [ordered]@{ config = $target.FileName; model = $target.ModelKey; context = $target.Context }
    ($d | ConvertTo-Json) | Set-Content -LiteralPath $DefaultFile -Encoding UTF8
    Write-Output ("Default set to {0} -> configs\{1}" -f (Format-ConfigLabel $target), $target.FileName)
    exit 0
}

if ($firstLower -eq 'start') {
    $entries = @(Get-ConfigEntries)
    if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
        Show-Usage -Entries $entries
        exit 0
    }
    $rest = @()
    if ($cli.Count -gt 1) { $rest = @($cli[1..($cli.Count - 1)]) }
    if ($rest.Count -eq 0) {
        $target = Resolve-DefaultTarget $entries
        $serveArgs = @()
    } elseif (([string]$rest[0]).StartsWith('-')) {
        $target = Resolve-DefaultTarget $entries
        $serveArgs = @($rest)
    } else {
        $name = [string]$rest[0]
        if ($rest.Count -lt 2) {
            $hits = @(Get-ModelHits $entries $name)
            if ($hits.Count -eq 0) {
                $lines = @('Available configs:') + @(Get-ConfigLines $entries)
                Fail "Unknown model '$name'." $lines
            }
            $lines = @("Contexts available for '$name':") + @(Get-ConfigLines $hits)
            Fail "Missing context for '$name'. Use: basalt start $name <context>" $lines
        }
        $target = Resolve-ConfigTarget $name ([string]$rest[1]) $entries
        if ($rest.Count -gt 2) { $serveArgs = @($rest[2..($rest.Count - 1)]) } else { $serveArgs = @() }
    }
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { Fail "basalt.exe not found at $Exe" }
    Start-Server $target $serveArgs
    exit 0
}

if ($firstLower -eq 'stop') {
    if ($cli.Count -gt 1) {
        if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
            Show-Usage -Entries @(Get-ConfigEntries)
            exit 0
        }
        Fail 'Usage: basalt stop'
    }
    Stop-Server
    exit 0
}

if ($firstLower -eq 'status') {
    if ($cli.Count -gt 1) {
        if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
            Show-Usage -Entries @(Get-ConfigEntries)
            exit 0
        }
        Fail 'Usage: basalt status'
    }
    Show-Status
    exit 0
}

if ($firstLower -eq 'serve' -or $firstLower -eq 'generate' -or $first.StartsWith('-')) {
    Invoke-Engine ([string[]]$cli)
}

$entries = @(Get-ConfigEntries)
$modelHits = @(Get-ModelHits $entries $first)
if ($modelHits.Count -eq 0) {
    if ($cli.Count -ge 2 -and $null -ne (ConvertTo-ContextTokens ([string]$cli[1]))) {
        $lines = @('Available configs:') + @(Get-ConfigLines $entries)
        Fail "Unknown model '$first'." $lines
    }
    Invoke-Engine ([string[]]$cli)
}
if ($cli.Count -lt 2) {
    $lines = @("Contexts available for '$first':") + @(Get-ConfigLines $modelHits)
    Fail "Missing context for '$first'. Use: basalt $first <context>" $lines
}
$target = Resolve-ConfigTarget $first ([string]$cli[1]) $entries
$rest = @()
if ($cli.Count -gt 2) { $rest = @($cli[2..($cli.Count - 1)]) }
$argList = @('serve', '--config', $target.FullName) + @($rest)
Invoke-Engine ([string[]]$argList)
