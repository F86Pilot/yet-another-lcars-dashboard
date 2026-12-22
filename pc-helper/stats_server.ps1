<#
Windows PC stats helper for the LCARS dashboard.

Serves http://<pc>:8089/stats as JSON in the same shape as the Mac helper: CPU, memory,
disk, uptime, network, plus the GPU and the top apps by CPU, memory and GPU.
Plain Windows PowerShell 5.1, nothing to install. install.ps1 runs it at startup as a
scheduled task, so the dashboard's PC panel appears whenever the PC is on.

Numbers come straight from Windows' performance counters (what Task Manager reads),
read in bulk through .NET: about 0.1 s of CPU every 3 s.
#>
param(
    [int]$Port = 8089,
    [string]$Listen = '0.0.0.0',
    [switch]$Test      # take two readings, print them, exit (no port opened)
)

$ErrorActionPreference = 'Stop'
$Dir = if ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { $env:TEMP }
$Log = Join-Path $Dir 'helper.log'
$STALE_AFTER = 15     # seconds: older than this, /stats answers 503 instead of old numbers
$RESTART_AFTER = 60   # seconds: no reading this long, the sampler is started afresh

function Write-Log([string]$msg) {
    try {
        if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 512KB) { Remove-Item $Log -Force }
        Add-Content -Path $Log -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
    } catch { }
}

# Stay out of the way of games and encodes
try { (Get-Process -Id $PID).PriorityClass = 'BelowNormal' } catch { }

$shared = [hashtable]::Synchronized(@{ json = $null; at = [datetime]::MinValue })

# ------------------------------------------------------------------
# The sampler: runs in its own runspace, every 3 s stores one JSON reading in $shared
# ------------------------------------------------------------------
$sampler = {
    param($shared, $Log)
    $ErrorActionPreference = 'Stop'

    function Write-Log([string]$msg) {
        try { Add-Content -Path $Log -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg) } catch { }
    }

    # Each category is read whole in one call. Instance and counter names come back lower-case.
    $cats = @{}
    foreach ($n in 'Processor Information', 'Memory', 'Network Interface', 'Process', 'GPU Engine', 'GPU Adapter Memory') {
        try { $cats[$n] = New-Object System.Diagnostics.PerformanceCounterCategory $n }
        catch { Write-Log "counter category '$n' not available: $($_.Exception.Message)" }
    }

    $os = Get-CimInstance Win32_OperatingSystem
    $ramTotal = [int64]$os.TotalVisibleMemorySize * 1024
    $boot = $os.LastBootUpTime
    $ncpu = [Environment]::ProcessorCount
    $drive = New-Object System.IO.DriveInfo ($env:SystemDrive.TrimEnd(':'))

    # Dedicated video memory: the registry has the real size (WMI tops out at 4 GB)
    $vram = 0; $gpuName = $null
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        $size = $p.'HardwareInformation.qwMemorySize'
        if ($size -and [int64]$size -gt $vram) { $vram = [int64]$size; $gpuName = $p.DriverDesc }
    }

    $pretty = @{}   # process name -> its friendly name ("chrome" -> "Google Chrome")
    function Get-Pretty([string]$name, [int64]$procId) {
        if (-not $pretty.ContainsKey($name)) {
            $label = $name
            try {
                $d = (Get-Process -Id $procId -ErrorAction Stop).Description
                if ($d -and $d.Length -le 40) { $label = $d.Trim() }
            } catch { }
            $pretty[$name] = $label
        }
        $pretty[$name]
    }

    function Get-Rate($a, $b) {
        if ($null -eq $a -or $null -eq $b) { return 0.0 }
        try { [System.Diagnostics.CounterSample]::Calculate($a.Sample, $b.Sample) } catch { 0.0 }
    }

    function Get-Top($totals, [int]$n = 5) {
        $out = New-Object System.Collections.Generic.List[object]
        foreach ($kv in ($totals.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $n)) {
            if ($kv.Value -gt 0) { $out.Add(@{ name = $kv.Key; value = $kv.Value }) }
        }
        , $out.ToArray()
    }

    # Friendly names only for the few that make a top list
    function Rename($top) {
        foreach ($row in $top) { $row.name = Get-Pretty $row.name $pidByName[$row.name] }
        , $top
    }

    $prev = $null
    $rxHist = New-Object System.Collections.Generic.List[int64]
    $txHist = New-Object System.Collections.Generic.List[int64]

    while ($true) {
        try {
            $cur = @{}
            foreach ($k in $cats.Keys) { $cur[$k] = $cats[$k].ReadCategory() }

            if ($prev) {
                # CPU: "% Processor Utility" is what Task Manager shows (it can pass 100 when boosting)
                $pi = 'Processor Information'
                $cpu = [math]::Min(100, (Get-Rate $prev[$pi]['% processor utility']['_total'] $cur[$pi]['% processor utility']['_total']))

                $avail = [int64](@($cur['Memory']['available bytes'].Values)[0].RawValue)

                # Network: the adapter that has moved the most bytes
                $ni = 'Network Interface'
                $iface = $cur[$ni]['bytes received/sec'].Keys | Sort-Object { $cur[$ni]['bytes received/sec'][$_].RawValue } -Descending | Select-Object -First 1
                $rx = Get-Rate $prev[$ni]['bytes received/sec'][$iface] $cur[$ni]['bytes received/sec'][$iface]
                $tx = Get-Rate $prev[$ni]['bytes sent/sec'][$iface] $cur[$ni]['bytes sent/sec'][$iface]
                $rxHist.Add([int64]$rx); $txHist.Add([int64]$tx)
                while ($rxHist.Count -gt 90) { $rxHist.RemoveAt(0); $txHist.RemoveAt(0) }

                # Top apps by CPU and memory. "chrome#3" is the fourth chrome.exe; the pid check
                # skips a name that moved to another process since the last round.
                $pc = $cur['Process']; $pp = $prev['Process']
                $cpuBy = @{}; $memBy = @{}; $nameByPid = @{}; $pidByName = @{}
                foreach ($inst in $pc['id process'].Keys) {
                    if ($inst -eq '_total' -or $inst -eq 'idle') { continue }
                    $procId = [int64]$pc['id process'][$inst].RawValue
                    $name = $inst -replace '#\d+$', ''
                    $nameByPid[$procId] = $name
                    if (-not $pidByName.ContainsKey($name)) { $pidByName[$name] = $procId }
                    $memBy[$name] = [int64]$memBy[$name] + [int64]$pc['working set - private'][$inst].RawValue
                    $before = $pp['id process'][$inst]
                    if ($before -and [int64]$before.RawValue -eq $procId) {
                        $v = (Get-Rate $pp['% processor time'][$inst] $pc['% processor time'][$inst]) / $ncpu
                        $cpuBy[$name] = [double]$cpuBy[$name] + [math]::Max(0, $v)
                    }
                }

                # GPU: like Task Manager, busiest engine = the GPU's load; per app, its busiest engine
                $gpu = $null; $gpuBy = @{}
                if ($cats.ContainsKey('GPU Engine')) {
                    $ge = 'GPU Engine'; $engine = @{}; $appEngine = @{}
                    foreach ($inst in $cur[$ge]['utilization percentage'].Keys) {
                        if ($inst -notmatch '^pid_(\d+)_(.+)_engtype_') { continue }
                        $v = Get-Rate $prev[$ge]['utilization percentage'][$inst] $cur[$ge]['utilization percentage'][$inst]
                        if ($v -le 0) { continue }
                        $engine[$Matches[2]] = [double]$engine[$Matches[2]] + $v
                        $key = $Matches[1] + '|' + $Matches[2]
                        $appEngine[$key] = [double]$appEngine[$key] + $v
                    }
                    foreach ($kv in $appEngine.GetEnumerator()) {
                        $procId = [int64]($kv.Key.Split('|')[0])
                        $name = if ($nameByPid.ContainsKey($procId)) { $nameByPid[$procId] } else { "pid $procId" }
                        if (-not $pidByName.ContainsKey($name)) { $pidByName[$name] = $procId }
                        $gpuBy[$name] = [math]::Max([double]$gpuBy[$name], [math]::Min(100, $kv.Value))
                    }
                    $load = 0.0; foreach ($v in $engine.Values) { if ($v -gt $load) { $load = $v } }
                    $vramUsed = 0
                    if ($cats.ContainsKey('GPU Adapter Memory')) {
                        foreach ($d in $cur['GPU Adapter Memory']['dedicated usage'].Values) { if ($d.RawValue -gt $vramUsed) { $vramUsed = [int64]$d.RawValue } }
                    }
                    $gpu = @{ percent = [math]::Round([math]::Min(100, $load), 1); mem_used = $vramUsed; mem_total = $vram; name = $gpuName }
                }

                $round1 = @{}; foreach ($kv in $cpuBy.GetEnumerator()) { $round1[$kv.Key] = [math]::Round($kv.Value, 1) }
                $round2 = @{}; foreach ($kv in $gpuBy.GetEnumerator()) { $round2[$kv.Key] = [math]::Round($kv.Value, 1) }

                $data = @{
                    cpu_percent    = [math]::Round($cpu, 1)
                    ram            = @{ used = $ramTotal - $avail; total = $ramTotal }
                    disk           = @{ used = $drive.TotalSize - $drive.TotalFreeSpace; total = $drive.TotalSize }
                    uptime_seconds = [int64]((Get-Date) - $boot).TotalSeconds
                    temp_c         = $null   # Windows has no built-in CPU temperature reading
                    gpu            = $gpu
                    net            = @{ iface = $iface; rx_bps = [int64]$rx; tx_bps = [int64]$tx;
                                        rx_hist = $rxHist.ToArray(); tx_hist = $txHist.ToArray() }
                    # No per-app network on Windows without a driver, so the PC's third view is the GPU
                    top            = @{ cpu = (Rename (Get-Top $round1)); mem = (Rename (Get-Top $memBy));
                                        gpu = (Rename (Get-Top $round2)); net = $null; net_kind = 'apps' }
                }
                $shared.json = $data | ConvertTo-Json -Depth 6 -Compress
                $shared.at = [datetime]::UtcNow
            }
            $prev = $cur
        } catch {
            # One bad round must never stop the readings
            Write-Log ("sample: " + $_.Exception.Message)
        }
        Start-Sleep -Seconds 3
    }
}

function Start-Sampler {
    $ps = [powershell]::Create()
    [void]$ps.AddScript($sampler).AddArgument($shared).AddArgument($Log)
    @{ ps = $ps; handle = $ps.BeginInvoke(); started = [datetime]::UtcNow }
}

if ($Test) {
    $run = Start-Sampler
    $deadline = (Get-Date).AddSeconds(30)
    while (-not $shared.json -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    Start-Sleep -Seconds 3.5   # a second reading, so the CPU per app has two rounds to compare
    if ($shared.json) { $shared.json } else { "no reading after 30 s; see $Log" }
    $run.ps.Stop()
    exit 0
}

# ------------------------------------------------------------------
# A tiny HTTP server: GET /stats. A raw socket needs no URL reservation, only a firewall rule.
# ------------------------------------------------------------------
$listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Parse($Listen), $Port)
try { $listener.Start() } catch { Write-Log "port $Port is busy (already running?), exiting"; exit 0 }
Write-Log "started on port $Port"
$run = Start-Sampler

function Send-Response($stream, [int]$code, [string]$reason, [string]$body, [string]$type = 'text/plain') {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $head = "HTTP/1.1 $code $reason`r`nContent-Type: $type`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n"
    $h = [System.Text.Encoding]::ASCII.GetBytes($head)
    $stream.Write($h, 0, $h.Length); $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
}

while ($true) {
    # Watchdog: if readings stop (or never start), start a fresh sampler
    $last = if ($shared.at -gt $run.started) { $shared.at } else { $run.started }
    if ($run.handle.IsCompleted -or ([datetime]::UtcNow - $last).TotalSeconds -gt $RESTART_AFTER) {
        Write-Log "watchdog: no reading for $RESTART_AFTER s, restarting the sampler"
        try { $run.ps.Stop(); $run.ps.Dispose() } catch { }
        $run = Start-Sampler
    }

    if (-not $listener.Pending()) { Start-Sleep -Milliseconds 100; continue }
    $client = $listener.AcceptTcpClient()
    try {
        $client.ReceiveTimeout = 2000; $client.SendTimeout = 2000
        $stream = $client.GetStream()
        $reader = New-Object System.IO.StreamReader ($stream, [System.Text.Encoding]::ASCII, $false, 1024, $true)
        $request = $reader.ReadLine()
        while ($true) { $line = $reader.ReadLine(); if ([string]::IsNullOrEmpty($line)) { break } }
        $path = if ($request) { ($request -split ' ')[1] } else { '' }
        $age = ([datetime]::UtcNow - $shared.at).TotalSeconds
        if ($path -ne '/stats') { Send-Response $stream 404 'Not Found' 'not found' }
        elseif (-not $shared.json -or $age -gt $STALE_AFTER) {
            # Old numbers look live on the wall, so say so instead
            Send-Response $stream 503 'Service Unavailable' $(if ($shared.json) { 'no fresh reading' } else { 'starting up' })
        }
        else { Send-Response $stream 200 'OK' $shared.json 'application/json' }
    } catch {
        Write-Log ("request: " + $_.Exception.Message)
    } finally {
        $client.Close()
    }
}
