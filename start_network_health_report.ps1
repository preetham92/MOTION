# Network Health Console - local backend (PowerShell 5.1, nothing to install)
# Run:  powershell -ExecutionPolicy Bypass -File .\start_network_health_report.ps1
# Then use the page that opens at http://localhost:8080/  (Ctrl+C here to stop)
param([int]$Port = 8080)

$ErrorActionPreference = "Continue"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($scriptDir)) { $scriptDir = (Get-Location).Path }
$indexFile = Join-Path $scriptDir "index.html"

$ssh = Get-Command ssh -ErrorAction SilentlyContinue
if (-not $ssh)                              { Write-Host "ERROR: SSH client not found." -ForegroundColor Red; exit 1 }
if (-not (Test-Path -LiteralPath $indexFile)) { Write-Host "ERROR: index.html must sit next to this script." -ForegroundColor Red; exit 1 }

# ---------------- Reports folder ----------------
$reportDir = Join-Path $scriptDir "reports"
try { New-Item -ItemType Directory -Path $reportDir -Force -ErrorAction Stop | Out-Null }
catch { $reportDir = $env:TEMP }

# ---------------- Credentials (idpass.txt: line 1 = username, line 2 = password) ----------------
# The network folder is checked first, then Desktop\preetham on this PC.
# The file is re-read automatically whenever it is saved, so a password change needs no restart.
$credDirs = @(
    "\\Global.tesco.org\dfsroot\uk\HeadOffice\Profile\VMHZRedirected\INE12493141\Desktop\preetham",
    (Join-Path ([Environment]::GetFolderPath("Desktop")) "preetham")
)
$script:credFile    = $null
$script:credStamp   = $null
$script:authBlocked = $false

# askpass helper: writes the password to ssh as raw UTF-8 bytes (no console codepage involved),
# so non-ASCII characters in the password survive intact.
$askpass = Join-Path $env:TEMP "ssh_askpass.cmd"
$askpassPs = '$b=[Text.Encoding]::UTF8.GetBytes($env:SSH_PW+[char]10);$o=[Console]::OpenStandardOutput();$o.Write($b,0,$b.Length);$o.Flush()'
Set-Content -LiteralPath $askpass -Encoding ASCII -Value @('@echo off', ('powershell -NoProfile -NonInteractive -Command "{0}"' -f $askpassPs))
$env:SSH_ASKPASS = $askpass; $env:SSH_ASKPASS_REQUIRE = "force"; $env:DISPLAY = "localhost:0"

function Find-CredFiles {
    $found = @()
    foreach ($d in $credDirs) {
        if (Test-Path -LiteralPath $d -PathType Container) {
            $f = @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "idpass*" } |
                   Sort-Object @{ Expression = { $_.Name -ne "idpass.txt" } }, Name)
            if ($f.Count -gt 0) { $found += $f[0] }
        }
    }
    return ,$found
}

# Reads a text file whatever encoding it was saved in: UTF-8 (with or without BOM), UTF-16, or ANSI (Windows-1252)
function Read-TextSmart([string]$p) {
    $bytes = [IO.File]::ReadAllBytes($p)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { return [Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3) }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { return [Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2) }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) { return [Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2) }
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString($bytes) }
    catch { return [Text.Encoding]::GetEncoding(1252).GetString($bytes) }
}

function Load-Credentials {
    $files = Find-CredFiles
    if ($files.Count -eq 0) { Write-Host "ERROR: credential file (idpass*) not found in:" -ForegroundColor Red; $credDirs | ForEach-Object { Write-Host "       $_" -ForegroundColor Red }; return $false }
    $f = $files[0]
    $trimChars = [char[]]@(0xFEFF, 32, 9)
    $text  = Read-TextSmart $f.FullName
    $lines = @(($text -split "`r?`n") | ForEach-Object { ([string]$_).Trim($trimChars) } | Where-Object { $_ -ne "" })
    if ($lines.Count -lt 2) { Write-Host "ERROR: $($f.FullName) needs username (line 1) and password (line 2)." -ForegroundColor Red; return $false }
    $script:username  = $lines[0]
    $env:SSH_PW       = $lines[1]
    $script:credFile  = $f.FullName
    $script:credStamp = $f.LastWriteTime
    Write-Host ("Credentials loaded: {0}" -f $f.FullName) -ForegroundColor Cyan
    Write-Host ("  user: {0}   password length: {1}   file saved: {2}" -f $script:username, $lines[1].Length, $f.LastWriteTime) -ForegroundColor Gray
    $nonAscii = @($lines[1].ToCharArray() | Where-Object { [int]$_ -gt 126 -or [int]$_ -lt 32 } | ForEach-Object { 'U+{0:X4}' -f [int]$_ })
    if ($nonAscii.Count -gt 0) {
        Write-Host ("  NOTE: password contains non-ASCII character(s): {0}  (U+2019 is a curly apostrophe - if you type a straight ' at the keyboard, retype it in idpass.txt)" -f ($nonAscii -join ", ")) -ForegroundColor Yellow
    }
    if ($files.Count -gt 1) {
        Write-Host "  NOTE: another idpass file exists and is being ignored: $($files[1].FullName) (saved $($files[1].LastWriteTime))" -ForegroundColor Yellow
    }
    return $true
}

function Refresh-CredsIfChanged {
    if (-not $script:credFile) { return }
    try { $stamp = (Get-Item -LiteralPath $script:credFile -ErrorAction Stop).LastWriteTime } catch { return }
    if ($stamp -ne $script:credStamp) {
        Write-Host "idpass file changed - reloading credentials..." -ForegroundColor Cyan
        if (Load-Credentials) { $script:authBlocked = $false }
    }
}

if (-not (Load-Credentials)) { exit 1 }
$username = $script:username

# ---------------- Approved read-only commands (the page sends IDs only) ----------------
$baseCatalog = [ordered]@{
    router = @(
        @{ id = "route0";   label = "Default route";      cmd = "show route 0"; parse = "route" }
        @{ id = "routesum"; label = "Route summary";      cmd = "show route summary" }
        @{ id = "bgp";      label = "BGP summary";        cmd = "show bgp summary" }
        @{ id = "ospf";     label = "OSPF neighbors";     cmd = "show ospf neighbor" }
        @{ id = "ifterse";  label = "Interfaces (terse)"; cmd = "show interfaces terse" }
        @{ id = "alarms";   label = "Chassis alarms";     cmd = "show chassis alarms"; check = "alarms" }
        @{ id = "uptime";   label = "System uptime";      cmd = "show system uptime" }
    )
    switch = @(
        @{ id = "ifterse";  label = "Interfaces (terse)"; cmd = "show interfaces terse" }
        @{ id = "ifdown";   label = "Ports down";         cmd = "show interfaces terse | match down" }
        @{ id = "ifmedia";  label = "Port speed / duplex"; cmd = "show interfaces media" }
        @{ id = "ifdesc";   label = "Port descriptions";  cmd = "show interfaces descriptions" }
        @{ id = "optics";   label = "Optics (SFP levels)"; cmd = "show interfaces diagnostics optics" }
        @{ id = "esw";      label = "Switching ports (VLAN/STP state)"; cmd = "show ethernet-switching interface" }
        @{ id = "macs";     label = "MAC table";          cmd = "show ethernet-switching table" }
        @{ id = "poe";      label = "PoE status";         cmd = "show poe interface" }
        @{ id = "vlans";    label = "VLANs";              cmd = "show vlans" }
        @{ id = "lldp";     label = "LLDP neighbors";     cmd = "show lldp neighbors" }
        @{ id = "stp";      label = "Spanning tree";      cmd = "show spanning-tree bridge" }
        @{ id = "vc";       label = "Virtual chassis";    cmd = "show virtual-chassis" }
        @{ id = "alarms";   label = "Chassis alarms";     cmd = "show chassis alarms"; check = "alarms" }
        @{ id = "uptime";   label = "System uptime";      cmd = "show system uptime" }
    )
}

# Commands that take a port: {port} is replaced by each port typed on the page (validated below)
$portCmds = @(
    @{ id = "portspeed";  label = "Port speed";        cmd = "show interfaces {port} | match speed"; param = "port" }
    @{ id = "portdetail"; label = "Port detail";       cmd = "show interfaces {port}";               param = "port" }
    @{ id = "portmedia";  label = "Port media/duplex"; cmd = "show interfaces {port} media";         param = "port" }
    @{ id = "portoptics"; label = "Port optics";       cmd = "show interfaces diagnostics optics {port}"; param = "port" }
)
$baseCatalog["router"] = @($baseCatalog["router"]) + $portCmds
$baseCatalog["switch"] = @($baseCatalog["switch"]) + $portCmds

# ---------------- Custom commands (saved in custom_commands.json next to this script) ----------------
function Norm-Cmd([string]$c) { ($c -replace '\s+', ' ').Trim() }

# Read-only guard: must start with "show", limited characters, pipes only to display filters
function Test-ReadOnlyCmd([string]$c) {
    if ([string]::IsNullOrWhiteSpace($c) -or $c.Length -gt 200) { return $false }
    if ($c -notmatch '^show\s') { return $false }
    if ($c -notmatch '^[A-Za-z0-9 _.:/{}|*,^\-]+$') { return $false }
    $parts = $c -split '\|'
    for ($i = 1; $i -lt $parts.Count; $i++) {
        if ($parts[$i].Trim() -notmatch '^(match|except|count|find|last|no-more|trim|display|resolve)(\s|$)') { return $false }
    }
    return $true
}

function Rebuild-Catalog {
    $c = [ordered]@{}
    foreach ($k in $baseCatalog.Keys) { $c[$k] = @($baseCatalog[$k]) + @($customCmds[$k] | Where-Object { $_ }) }
    $script:catalog = $c
}

function Save-Custom {
    $o = @{}
    foreach ($k in $customCmds.Keys) { $o[$k] = @($customCmds[$k] | ForEach-Object { @{ id = $_.id; label = $_.label; cmd = $_.cmd } }) }
    ConvertTo-Json -InputObject $o -Depth 4 | Set-Content -LiteralPath $customFile -Encoding UTF8
}

function Read-Body($ctx) { (New-Object IO.StreamReader($ctx.Request.InputStream, [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json }

$customFile = Join-Path $scriptDir "custom_commands.json"
$customCmds = @{ router = @(); switch = @() }
if (Test-Path -LiteralPath $customFile) {
    try {
        $j = Get-Content -LiteralPath $customFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @("router", "switch")) {
            # re-validated on load, so hand-editing the file cannot bypass the read-only guard
            $customCmds[$k] = @(@($j.$k) | Where-Object { $_ -and (Test-ReadOnlyCmd (Norm-Cmd $_.cmd)) } | ForEach-Object {
                $cm = Norm-Cmd $_.cmd
                @{ id = [string]$_.id; label = [string]$_.label; cmd = $cm; custom = $true; param = $(if ($cm -match '\{port\}') { "port" } else { $null }) } })
        }
    } catch { Write-Host "Could not read custom_commands.json - starting with none." -ForegroundColor Yellow }
}
Rebuild-Catalog

# ---------------- Helpers ----------------
function Invoke-Ssh([string]$dev, [string]$cmd) {
    Refresh-CredsIfChanged
    if ($script:authBlocked) {
        return @{ code = 255; text = "Skipped: the login was rejected earlier, so no further attempts are made (protects the account from lockout). Fix idpass.txt (it reloads automatically when saved) or restart this script." }
    }
    $user = $script:username
    $raw = & $ssh.Source -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR `
        -o NumberOfPasswordPrompts=1 -o PreferredAuthentications=password,keyboard-interactive `
        "$user@$dev" $cmd 2>&1 | ForEach-Object { "$_" }
    $code  = $LASTEXITCODE
    $lines = @($raw -split "`r?`n")
    $b = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match 'law enforcement officials') { $b = $i } }
    if ($b -ge 0) {
        if ($b + 1 -le $lines.Count - 1) { $lines = @($lines[($b + 1)..($lines.Count - 1)]) } else { $lines = @() }
    }
    $out = (($lines -join "`n").Trim())
    if ($code -eq 255 -and $out -match 'Permission denied') {
        $script:authBlocked = $true
        Write-Host "  LOGIN REJECTED for $user@$dev - stopping further attempts to avoid locking the account." -ForegroundColor Red
        Write-Host "  Credentials came from: $($script:credFile) (saved $($script:credStamp))" -ForegroundColor Yellow
        Write-Host "  Fix the password in that file and save it - it reloads automatically." -ForegroundColor Yellow
        $out = $out + "`nLogin rejected for $user (credentials file: $($script:credFile)). Further attempts are paused to avoid account lockout; save a corrected idpass.txt or restart the script."
    }
    return @{ code = $code; text = $out }
}

function Parse-JunosRoute([string[]]$Lines) {
    $tables = New-Object System.Collections.ArrayList
    $tbl = $null; $row = $null; $prefix = ""
    foreach ($l in $Lines) {
        if ($l -match '^(\S+): (\d+) destinations, (\d+) routes \((\d+) active, (\d+) holddown, (\d+) hidden\)') {
            $tbl = [pscustomobject]@{ name = $matches[1]; dest = [int]$matches[2]; routes = [int]$matches[3]; active = [int]$matches[4]
                                      hold = [int]$matches[5]; hidden = [int]$matches[6]; rows = (New-Object System.Collections.ArrayList) }
            [void]$tables.Add($tbl); $row = $null; continue
        }
        if ($null -eq $tbl) { continue }
        if ($l -match '^\s*([0-9a-fA-F:.]+/\d+)?\s*([*+\-]*)\[([\w\-]+)/(\d+)\]\s+([^,]+?)\s*(?:,\s*(.*))?$') {
            $p = $matches[1]; $mark = $matches[2]; $proto = $matches[3]; $pref = $matches[4]; $age = $matches[5]; $extra = $matches[6]
            if ($p) { $prefix = $p }
            $row = [pscustomobject]@{ prefix = $prefix; active = [bool]($mark -match '[*+]'); proto = $proto; pref = $pref; age = $age
                                      extra = $extra; asPath = ""; nextHop = ""; via = "" }
            [void]$tbl.rows.Add($row); continue
        }
        if ($null -eq $row) { continue }
        if ($l -match '^\s*AS path:\s*([^,]*)') { $row.asPath = $matches[1].Trim(); continue }
        if ($l -match '^\s*>?\s*(?:to (\S+)\s+)?via (\S+)') {
            $nh = $matches[1]; $via = $matches[2]
            if ($row.via -eq "") { $row.nextHop = $nh; $row.via = $via }
            else { $row.nextHop = "$($row.nextHop), $nh"; $row.via = "$($row.via), $via" }
        }
    }
    return ,$tables
}

function Invoke-Device($dev, $type, $ids, $ports, $adhoc, $runId) {
    $t0 = Get-Date
    $status = "ok"
    $results = New-Object System.Collections.ArrayList
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine(("=" * 60)); [void]$sb.AppendLine("DEVICE: $dev ($type)")
    [void]$sb.AppendLine("TIME: $(Get-Date)");  [void]$sb.AppendLine(("=" * 60))

    $jobs = @()
    foreach ($id in $ids) {
        $e = $catalog[$type] | Where-Object { $_.id -eq $id } | Select-Object -First 1
        if (-not $e) { continue }
        if ($e.param -eq "port") { foreach ($pt in $ports) { $jobs += @{ e = $e; cmd = $e.cmd.Replace('{port}', $pt); label = "$($e.label) - $pt" } } }
        else { $jobs += @{ e = $e; cmd = $e.cmd; label = $e.label } }
    }
    if ($adhoc) {
        if ($adhoc -match '\{port\}') { foreach ($pt in $ports) { $jobs += @{ e = @{ id = "adhoc" }; cmd = $adhoc.Replace('{port}', $pt); label = "Custom - $pt" } } }
        else { $jobs += @{ e = @{ id = "adhoc" }; cmd = $adhoc; label = "Custom" } }
    }
    foreach ($j in $jobs) {
        $entry = $j.e; $cmdText = $j.cmd
        Write-Host "  [$dev] $cmdText" -ForegroundColor Gray
        $s = Get-Date
        $r = Invoke-Ssh $dev $cmdText
        $tables = @()
        if ($entry.parse -eq "route") { $tables = Parse-JunosRoute ($r.text -split "`n") }
        $bad = ($r.code -ne 0) -or [string]::IsNullOrWhiteSpace($r.text) -or ($r.text -match 'syntax error|unknown command')
        $att = ($entry.check -eq "alarms") -and ($r.text -notmatch 'No alarms currently active')
        if ($bad) { $status = "failed" } elseif ($att -and $status -ne "failed") { $status = "attention" }

        [void]$results.Add(@{ id = $entry.id; label = $j.label; cmd = $cmdText; exit = $r.code
                              seconds = [math]::Round(((Get-Date) - $s).TotalSeconds, 1)
                              output = $r.text; tables = $tables; attention = ($att -and -not $bad) })
        [void]$sb.AppendLine(""); [void]$sb.AppendLine(">>> $cmdText"); [void]$sb.AppendLine($r.text)
        if ($r.code -ne 0) { [void]$sb.AppendLine("SSH exit code: $($r.code)") }
        if ($script:authBlocked) { [void]$sb.AppendLine("Remaining commands skipped: login rejected."); break }
    }
    [void]$sb.AppendLine(""); [void]$sb.AppendLine("Finished: $(Get-Date)")

    if ($runId -notmatch '^\d{8,14}$') { $runId = Get-Date -Format "yyyyMMddHHmmss" }
    $file = Join-Path $reportDir "health_report_$runId.txt"
    try { Add-Content -LiteralPath $file -Value $sb.ToString() -Encoding UTF8 -ErrorAction Stop } catch { $file = "(could not save: $($_.Exception.Message))" }

    return @{ device = $dev; status = $status; seconds = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
             commands = @($results); text = $sb.ToString(); file = $file }
}

function Send($ctx, [int]$code, [string]$type, [string]$body) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    $ctx.Response.StatusCode = $code; $ctx.Response.ContentType = $type
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.Close()
}

# ---------------- Server ----------------
$token    = [guid]::NewGuid().ToString("N")   # blocks other web pages from calling this local API
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Prefixes.Add("http://127.0.0.1:$Port/")

try {
    $listener.Start()
    Write-Host ""
    Write-Host "Network Health Console running at http://localhost:$Port/  (user: $username)" -ForegroundColor Cyan
    Write-Host "Reports are saved in: $reportDir" -ForegroundColor Gray
    Write-Host "Press Ctrl+C to stop." -ForegroundColor Gray
    # Open in Chrome (dark mode, own profile so the flag always applies); falls back to the default browser
    $url = "http://localhost:$Port/"
    $chrome = @(
        (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" -ErrorAction SilentlyContinue).'(default)',
        (Get-ItemProperty "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" -ErrorAction SilentlyContinue).'(default)',
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if ($chrome) {
        $profileDir = Join-Path $env:LOCALAPPDATA "NETVIEW\chrome-profile"
        Start-Process -FilePath $chrome -ArgumentList @("--user-data-dir=`"$profileDir`"", "--force-dark-mode", "--new-window", "--no-first-run", "--no-default-browser-check", $url)
    } else { Start-Process $url }

    while ($listener.IsListening) {
        $task = $listener.GetContextAsync()
        while (-not $task.AsyncWaitHandle.WaitOne(300)) { }
        $ctx = $task.GetAwaiter().GetResult()
        try {
            $path = $ctx.Request.Url.AbsolutePath
            if ($path -eq "/") {
                $html = (Get-Content -LiteralPath $indexFile -Raw -Encoding UTF8).Replace("__TOKEN__", $token)
                Send $ctx 200 "text/html; charset=utf-8" $html
            }
            elseif ($ctx.Request.Headers["X-Token"] -ne $token) { Send $ctx 403 "application/json" '{"error":"forbidden"}' }
            elseif ($path -eq "/api/commands") {
                $out = @{}
                foreach ($k in $catalog.Keys) { $out[$k] = @($catalog[$k] | ForEach-Object { @{ id = $_.id; label = $_.label; cmd = $_.cmd; param = $_.param; custom = [bool]$_.custom } }) }
                Send $ctx 200 "application/json" (ConvertTo-Json -InputObject $out -Depth 5)
            }
            elseif ($path -eq "/api/run" -and $ctx.Request.HttpMethod -eq "POST") {
                $reader = New-Object IO.StreamReader($ctx.Request.InputStream, [Text.Encoding]::UTF8)
                $body = $reader.ReadToEnd() | ConvertFrom-Json
                $dev  = [string]$body.device
                $type = [string]$body.type
                $adhoc = Norm-Cmd ([string]$body.custom)
                $badAdhoc = ($adhoc -ne "") -and -not (Test-ReadOnlyCmd $adhoc)
                $ports = @(([string]$body.port) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
                $badPort = @($ports | Where-Object { $_ -notmatch '^([a-z]{2,3}-\d+/\d+/\d+(:\d+)?|ae\d+)(\.\d+)?$' }).Count -gt 0
                $needPort = @(@($body.commands) | Where-Object { $id = $_; $catalog[$type] | Where-Object { $_.id -eq $id -and $_.param -eq "port" } }).Count -gt 0 -or ($adhoc -match '\{port\}')
                if ($dev -notmatch '^[A-Za-z0-9][A-Za-z0-9._:\-]*$') { Send $ctx 400 "application/json" '{"error":"invalid device address"}' }
                elseif ($badAdhoc)                                    { Send $ctx 400 "application/json" '{"error":"custom command not allowed: only read-only show commands are permitted (pipes: match, except, count, find, last, display)"}' }
                elseif ($badPort)                                     { Send $ctx 400 "application/json" '{"error":"invalid port name (example: xe-0/2/3)"}' }
                elseif ($needPort -and $ports.Count -eq 0)            { Send $ctx 400 "application/json" '{"error":"enter a port for the port commands"}' }
                elseif (-not $catalog.Contains($type))                { Send $ctx 400 "application/json" '{"error":"invalid device type"}' }
                else {
                    Write-Host "Checking $dev ..." -ForegroundColor Cyan
                    $res = Invoke-Device $dev $type @($body.commands) $ports $adhoc ([string]$body.runId)
                    Send $ctx 200 "application/json" (ConvertTo-Json -InputObject $res -Depth 8)
                }
            }
            elseif ($path -eq "/api/custom/add" -and $ctx.Request.HttpMethod -eq "POST") {
                $b = Read-Body $ctx
                $type = [string]$b.type; $cm = Norm-Cmd ([string]$b.cmd); $lbl = ([string]$b.label).Trim()
                if (-not $customCmds.ContainsKey($type)) { Send $ctx 400 "application/json" '{"error":"invalid device type"}' }
                elseif (-not (Test-ReadOnlyCmd $cm))      { Send $ctx 400 "application/json" '{"error":"not allowed: only read-only show commands (pipes: match, except, count, find, last, display)"}' }
                elseif (@($catalog[$type] | Where-Object { $_.cmd -eq $cm }).Count -gt 0) { Send $ctx 400 "application/json" '{"error":"that command is already in the catalog"}' }
                else {
                    if ($lbl -eq "") { $lbl = $cm }
                    if ($lbl.Length -gt 60) { $lbl = $lbl.Substring(0, 60) }
                    $id  = "c" + [guid]::NewGuid().ToString("N").Substring(0, 8)
                    $new = @{ id = $id; label = $lbl; cmd = $cm; custom = $true; param = $(if ($cm -match '\{port\}') { "port" } else { $null }) }
                    $customCmds[$type] = @($customCmds[$type]) + ,$new
                    Save-Custom; Rebuild-Catalog
                    Send $ctx 200 "application/json" (ConvertTo-Json -InputObject @{ ok = $true; id = $id })
                }
            }
            elseif ($path -eq "/api/custom/delete" -and $ctx.Request.HttpMethod -eq "POST") {
                $b = Read-Body $ctx; $type = [string]$b.type; $delId = [string]$b.id
                if (-not $customCmds.ContainsKey($type)) { Send $ctx 400 "application/json" '{"error":"invalid device type"}' }
                else {
                    $customCmds[$type] = @($customCmds[$type] | Where-Object { $_.id -ne $delId })
                    Save-Custom; Rebuild-Catalog
                    Send $ctx 200 "application/json" '{"ok":true}'
                }
            }
            else { Send $ctx 404 "application/json" '{"error":"not found"}' }
        }
        catch {
            try { Send $ctx 500 "application/json" (ConvertTo-Json -InputObject @{ error = $_.Exception.Message }) } catch { }
        }
    }
}
finally {
    if ($listener.IsListening) { $listener.Stop() }
    Remove-Item -LiteralPath $askpass -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\SSH_PW, Env:\SSH_ASKPASS, Env:\SSH_ASKPASS_REQUIRE, Env:\DISPLAY -ErrorAction SilentlyContinue
    Write-Host "Stopped." -ForegroundColor Yellow
}