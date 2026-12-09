<#
  pheme: forward this PC's microphone and speakers to a Linux server over SSH,
  so voice tools there (Claude Code /voice, arecord, ...) hear you.

  Path:  Windows default mic -> WSLg sound server -> socat in WSL (127.0.0.1:PORT)
         -> Windows ssh -R -> /run/user/<uid>/pheme-<time>.sock on the server,
            linked as /run/user/<uid>/pheme.sock

  Usage: pheme.ps1 help | install | status | test | on | off | log | uninstall | run
  (run = the reconnect loop started by the scheduled task; "pheme" on PATH calls this script)
#>
param(
    [ValidateSet('help', 'install', 'status', 'test', 'on', 'off', 'log', 'uninstall', 'run')]
    [string]$Cmd = 'help',
    [switch]$Pause
)

# 'Continue' on purpose: ssh/wsl write to stderr, which 'Stop' would turn into exceptions
$ErrorActionPreference = 'Continue'
$env:WSL_UTF8 = '1'   # make wsl.exe print UTF-8 instead of UTF-16

$App = Join-Path $env:LOCALAPPDATA 'Pheme'
$CfgFile = Join-Path $App 'config.json'
$SshCfg = Join-Path $App 'ssh_config'
$Key = Join-Path $env:USERPROFILE '.ssh\pheme_ed25519'
$Log = Join-Path $App 'tunnel.log'
$StateFile = Join-Path $App 'state.txt'   # what the run loop is doing right now
$AppScript = Join-Path $App 'pheme.ps1'
$Task = 'Pheme'
$Alias = 'pheme'
$WslgSock = '/mnt/wslg/PulseServer'
$Shim = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pheme.cmd'

# ---------- helpers ----------

function Say($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
$script:StepNo = 0
$StepCount = 6
function Step($msg) { $script:StepNo++; Write-Host ''; Say "[$script:StepNo/$StepCount] $msg" }

# One spinner frame on the current line; Clear-Spin wipes it
$SpinFrames = '|', '/', '-', '\'
function Show-Spin($label, $seconds) {
    $f = $SpinFrames[[int]([Environment]::TickCount / 150) % 4]
    Write-Host -NoNewline ("`r    {0} {1} ({2}s)   " -f $f, $label, [int]$seconds) -ForegroundColor DarkGray
}
function Clear-Spin { Write-Host -NoNewline ("`r" + (' ' * 100) + "`r") }

# Run a program as a background job while showing a spinner; returns @{Code; Out}.
# A job (not Start-Process) so arguments are passed exactly like a direct call:
# Start-Process needs hand-quoting, and wsl.exe takes -d "Ubuntu" literally, quotes included.
function Invoke-Spin([string]$label, [string]$exe, [string[]]$argList) {
    $j = Start-Job -ArgumentList $exe, $argList -ScriptBlock {
        param($exe, $a)
        $env:WSL_UTF8 = '1'
        & $exe @a 2>&1 | ForEach-Object { "$_" }
        "PHEME_EXIT=$LASTEXITCODE"
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($j.State -eq 'Running' -or $j.State -eq 'NotStarted') { Show-Spin $label $sw.Elapsed.TotalSeconds; Start-Sleep -Milliseconds 150 }
    Clear-Spin
    $code = 1; $out = @()
    foreach ($l in @(Receive-Job $j -Wait)) {
        if ("$l" -match '^PHEME_EXIT=(-?\d+)$') { $code = [int]$Matches[1] } elseif ("$l".Trim()) { $out += "$l" }
    }
    Remove-Job $j -Force
    return @{ Code = $code; Out = $out }
}

# Our ssh args for a one-off server command (no audio forward)
function Ssh-Args($command) { return @('-F', $SshCfg, '-o', 'ClearAllForwardings=yes', $Alias, $command) }

# Clicking a console window with QuickEdit on freezes the script until Enter; turn it off here
function Disable-QuickEdit {
    try {
        Add-Type -Namespace Pheme -Name Con -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int h);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@
        $h = [Pheme.Con]::GetStdHandle(-10); $m = 0
        if ([Pheme.Con]::GetConsoleMode($h, [ref]$m)) { [void][Pheme.Con]::SetConsoleMode($h, ($m -band -bnot 0x40) -bor 0x80) }
    } catch { }
}
function Ok($msg) { Write-Host "    OK  $msg" -ForegroundColor Green }
function Warn($msg) { Write-Host "    !!  $msg" -ForegroundColor Yellow }
function Fail($msg) { throw $msg }

function Ask($prompt, $default) {
    $suffix = if ($default) { " [$default]" } else { '' }
    $v = Read-Host "$prompt$suffix"
    if ([string]::IsNullOrWhiteSpace($v)) { return $default } else { return $v.Trim() }
}

function Confirm($prompt) {
    $v = Read-Host "$prompt [Y/n]"
    return ($v -eq '' -or $v -match '^[yY]')
}

function Load-Config {
    if (Test-Path $CfgFile) { return Get-Content $CfgFile -Raw | ConvertFrom-Json }
    return $null
}

function Save-Config($c) {
    New-Item -ItemType Directory -Force $App | Out-Null
    $c | ConvertTo-Json | Set-Content $CfgFile -Encoding UTF8
}

function Write-Log($msg) {
    if ((Test-Path $Log) -and (Get-Item $Log).Length -gt 1MB) { Move-Item -Force $Log "$Log.old" }
    "$(Get-Date -Format s)  $msg" | Add-Content $Log
}

# ssh using our private config; -Capture returns stdout+stderr instead of printing them
function Ssh-Run {
    param([string[]]$Opts = @(), [string]$Remote = '', [switch]$Capture)
    $a = @('-F', $SshCfg) + $Opts + @($Alias)
    if ($Remote) { $a += $Remote }
    if ($Capture) { & ssh.exe @a 2>&1 | ForEach-Object { "$_" } } else { & ssh.exe @a }
}

# Run a command on the server without opening the audio forward
function Remote($command) { Ssh-Run -Opts @('-o', 'ClearAllForwardings=yes') -Remote $command -Capture }

function Wsl-Root($distro, $command) { & wsl.exe -d $distro -u root -e sh -c $command 2>&1 | ForEach-Object { "$_" } }

function Test-Bridge($port) {
    try { $t = New-Object Net.Sockets.TcpClient; $t.Connect('127.0.0.1', $port); $t.Close(); return $true }
    catch { return $false }
}

function Start-Bridge($c) {
    $wslArgs = "-d $($c.Distro) -u root -e socat TCP-LISTEN:$($c.Port),bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:$WslgSock"
    Start-Process wsl.exe -ArgumentList $wslArgs -WindowStyle Hidden
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 15) {
        if ($Interactive) { Show-Spin 'Starting the bridge' $sw.Elapsed.TotalSeconds }
        Start-Sleep -Milliseconds 300
        if (Test-Bridge $c.Port) { if ($Interactive) { Clear-Spin }; return $true }
    }
    if ($Interactive) { Clear-Spin }
    return $false
}

function Stop-All($c) {
    Stop-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" |
        Where-Object { $_.CommandLine -like "*$SshCfg*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    if ($c) { Wsl-Root $c.Distro "pkill -f 'socat TCP-LISTE[N]:$($c.Port)'" | Out-Null }
}

function Write-SshConfig($c) {
    $k = $Key -replace '\\', '/'
    $lines = @(
        "Host $Alias",
        "    HostName $($c.Server)",
        "    User $($c.User)",
        "    IdentityFile `"$k`"",
        "    IdentitiesOnly yes",
        "    StrictHostKeyChecking accept-new",
        "    ConnectTimeout 10",
        "    ServerAliveInterval 15",
        "    ServerAliveCountMax 3",
        "    ExitOnForwardFailure yes",
        "    BatchMode yes"
    )
    Set-Content $SshCfg ($lines -join "`n") -Encoding ASCII
}

function Set-WslMirrored {
    $f = Join-Path $env:USERPROFILE '.wslconfig'
    $txt = ''
    if (Test-Path $f) { $txt = Get-Content $f -Raw; Copy-Item $f "$f.pheme-backup" -Force }
    if ($txt -match '(?m)^[ \t]*networkingMode[ \t]*=') {
        $txt = $txt -replace '(?m)^[ \t]*networkingMode[ \t]*=.*$', 'networkingMode=mirrored'
    } elseif ($txt -match '(?m)^\[wsl2\][ \t]*\r?$') {
        $txt = $txt -replace '(?m)^\[wsl2\][ \t]*\r?$', "[wsl2]`r`nnetworkingMode=mirrored"
    } else {
        $txt = $txt.TrimEnd() + "`r`n[wsl2]`r`nnetworkingMode=mirrored`r`n"
    }
    Set-Content $f $txt.TrimStart() -Encoding ASCII
}

function Register-Task($autostart) {
    $ps = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$AppScript`" run"
    $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless $ps"
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
    Unregister-ScheduledTask -TaskName $Task -Confirm:$false -ErrorAction SilentlyContinue
    if ($autostart) {
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        Register-ScheduledTask -TaskName $Task -Action $action -Trigger $trigger -Settings $settings | Out-Null
    } else {
        Register-ScheduledTask -TaskName $Task -Action $action -Settings $settings | Out-Null
    }
}

# ---------- install ----------

function Install-WslPart($c) {
    Step 'Checking Windows and WSL'
    if ([Environment]::OSVersion.Version.Build -lt 22000) {
        Fail 'Windows 11 is required (the WSLg sound server that carries the mic only exists there).'
    }
    & wsl.exe --status *> $null
    if ($LASTEXITCODE -ne 0) {
        Warn 'WSL is not installed. Installing it now (Windows will ask for admin rights).'
        Start-Process wsl.exe -ArgumentList '--install --no-distribution' -Verb RunAs -Wait
        & wsl.exe --status *> $null
        if ($LASTEXITCODE -ne 0) {
            $run = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$AppScript`" install -Pause"
            Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' 'PhemeSetup' $run
            Fail 'WSL needs a reboot to finish. Reboot now; setup continues automatically after you log in.'
        }
    }
    $null = Invoke-Spin 'Updating WSL' 'wsl.exe' @('--update')
    Ok 'WSL is installed'

    $distros = @(& wsl.exe --list --quiet 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and $_ -notlike 'docker-desktop*' })
    if ($LASTEXITCODE -ne 0) { $distros = @() }   # exit code != 0 means "no distributions" text, not names
    if (-not $c.Distro -or ($distros -notcontains $c.Distro)) {
        if ($distros.Count -gt 0) {
            $c.Distro = $distros[0]
        } else {
            Warn 'No Linux distribution found. Installing Ubuntu.'
            $r = Invoke-Spin 'Downloading and installing Ubuntu (a few minutes)' 'wsl.exe' @('--install', '-d', 'Ubuntu', '--no-launch')
            if ($r.Code -ne 0) { Fail "Ubuntu install failed: $($r.Out)" }
            $c.Distro = 'Ubuntu'
        }
    }
    & wsl.exe -d $c.Distro -u root -e true *> $null
    if ($LASTEXITCODE -ne 0) {
        Warn "$($c.Distro) needs its first-time setup. A window opens: create a username and password, then type 'exit'."
        Start-Process wsl.exe -ArgumentList "-d $($c.Distro)" -Wait
        & wsl.exe -d $c.Distro -u root -e true *> $null
        if ($LASTEXITCODE -ne 0) { Fail "Could not start $($c.Distro) in WSL." }
    }
    Ok "Using WSL distribution '$($c.Distro)'"

    Wsl-Root $c.Distro "test -S $WslgSock" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Fail "WSLg sound server ($WslgSock) not found. Is 'guiApplications=false' set in .wslconfig?"
    }
    Ok 'WSLg sound server found (it carries the Windows default mic)'

    $sh = ('command -v socat >/dev/null && exit 0; ' +
        'if command -v apt-get >/dev/null; then apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat; ' +
        'elif command -v dnf >/dev/null; then dnf install -y -q socat; ' +
        'elif command -v zypper >/dev/null; then zypper -q install -y socat; ' +
        'elif command -v apk >/dev/null; then apk add -q socat; ' +
        'else exit 3; fi')
    $r = Invoke-Spin 'Installing socat in WSL' 'wsl.exe' @('-d', $c.Distro, '-u', 'root', '-e', 'sh', '-c', $sh)
    if ($r.Code -ne 0) { Fail "Could not install socat in WSL: $($r.Out)" }
    Ok 'socat is installed in WSL'
}

function Install-SshPart($c) {
    Step "Setting up SSH to $($c.User)@$($c.Server)"
    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
        Warn 'OpenSSH client missing. Installing it (Windows will ask for admin rights).'
        Start-Process powershell.exe -Verb RunAs -Wait -ArgumentList `
            '-NoProfile -Command "Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0"'
        if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) { Fail 'OpenSSH client could not be installed.' }
    }
    New-Item -ItemType Directory -Force (Split-Path $Key) | Out-Null
    if (-not (Test-Path $Key)) {
        # cmd passes "" as a real empty passphrase on every PowerShell version
        cmd.exe /c "ssh-keygen -q -t ed25519 -f `"$Key`" -N `"`" -C pheme@$env:COMPUTERNAME" | Out-Null
        Ok "Created SSH key $Key"
    }
    $c.RemoteUid = $null
    Write-SshConfig $c

    $r = Invoke-Spin 'Connecting to the server' 'ssh.exe' (Ssh-Args 'true')
    if ($r.Code -ne 0) {
        Warn "Enter your SERVER password once to install the key (later connections use the key)."
        $pub = (Get-Content "$Key.pub" -Raw).Trim()
        $cmd = "umask 077; mkdir -p ~/.ssh; grep -qxF '$pub' ~/.ssh/authorized_keys 2>/dev/null || echo '$pub' >> ~/.ssh/authorized_keys"
        Write-Host '    (typing is invisible; press Enter once when done)' -ForegroundColor DarkGray
        Ssh-Run -Opts @('-o', 'ClearAllForwardings=yes', '-o', 'BatchMode=no') -Remote $cmd
        $r = Invoke-Spin 'Checking the key login' 'ssh.exe' (Ssh-Args 'true')
        if ($r.Code -ne 0) { Fail 'Key login still fails. Check the server address, user name and password.' }
    }
    Ok 'Key login works'
}

function Install-ServerPart($c) {
    Step 'Configuring the server (no root needed)'
    $src = Join-Path $App 'server.sh'
    $script = (Get-Content $src -Raw) -replace "`r", ''
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($script))
    $r = Invoke-Spin 'Writing settings on the server' 'ssh.exe' (Ssh-Args "echo $b64 | base64 -d | bash -s -- install")
    $out = $r.Out
    if ($r.Code -ne 0) { Fail "Server setup failed: $out" }
    $missing = ''
    foreach ($line in $out) {
        if ("$line" -match '^PHEME_UID=(\d+)') { $c.RemoteUid = $Matches[1] }
        if ("$line" -match '^PHEME_WARN=(.*)') { Warn $Matches[1] }
        if ("$line" -match '^PHEME_MISSING=(.*)') { $missing = $Matches[1].Trim() }
    }
    if (-not $c.RemoteUid) { Fail "Server setup gave no user id: $out" }
    Ok "Server configured (uid $($c.RemoteUid))"

    if ($missing) {
        Warn "The server is missing: $missing"
        if (Confirm 'Install them with sudo now? (asks for your sudo password on the server)') {
            Ssh-Run -Opts @('-t', '-o', 'ClearAllForwardings=yes') -Remote "sudo apt-get install -y $missing"
        } else {
            Warn "Skipped. Ask an admin to run: sudo apt-get install -y $missing"
        }
    }
    Write-SshConfig $c
}

function Install-BridgePart($c) {
    Step 'Starting the mic bridge in WSL'
    Stop-All $c
    if (Start-Bridge $c) { Ok "Windows reaches the WSL bridge on 127.0.0.1:$($c.Port)"; return }

    # Is socat itself failing (port taken, socket missing)? Run it briefly in the foreground to see its error.
    $running = Wsl-Root $c.Distro "pgrep -af 'socat TCP-LISTE[N]:$($c.Port)'"
    if (-not $running) {
        $err = Wsl-Root $c.Distro "timeout 3 socat TCP-LISTEN:$($c.Port),bind=127.0.0.1,reuseaddr UNIX-CONNECT:$WslgSock 2>&1"
        if (-not "$err".Trim()) { $err = 'no error in the foreground, so starting it in the background failed' }
        Fail "The bridge (socat in WSL) does not start: $err"
    }
    $wslcfg = Join-Path $env:USERPROFILE '.wslconfig'
    if ((Test-Path $wslcfg) -and ((Get-Content $wslcfg -Raw) -match '(?m)^[ \t]*networkingMode[ \t]*=[ \t]*mirrored')) {
        Fail "socat runs in WSL, but Windows cannot reach 127.0.0.1:$($c.Port) even with mirrored networking. A firewall or VPN may block loopback to WSL."
    }
    Warn 'socat runs in WSL, but Windows cannot reach it on localhost. WSL "mirrored" networking fixes this.'
    if (-not (Confirm 'Switch WSL to mirrored networking? (restarts WSL; your .wslconfig is backed up)')) {
        Fail 'Cannot continue without a working bridge.'
    }
    Set-WslMirrored
    & wsl.exe --shutdown
    if (-not (Start-Bridge $c)) { Fail 'Bridge still unreachable after enabling mirrored networking.' }
    Ok 'Bridge works with mirrored networking'
}

function Do-Install {
    Write-Host ''
    Write-Host 'Pheme setup: forwards this PC''s mic and speakers to a Linux server over SSH.' -ForegroundColor White
    Write-Host ''
    $c = Load-Config
    if (-not $c) { $c = [pscustomobject]@{ Server = ''; User = $env:USERNAME; Distro = ''; Port = 24713; RemoteUid = $null; Autostart = $true } }
    $c.Server = Ask 'Server address (name or IP)' $c.Server
    if (-not $c.Server) { Fail 'A server address is required.' }
    $c.User = Ask 'Your user name on the server' $c.User

    New-Item -ItemType Directory -Force $App | Out-Null
    $here = Split-Path -Parent $PSCommandPath
    if ($here -ne $App) {
        Copy-Item (Join-Path $here 'pheme.ps1') $AppScript -Force
        Copy-Item (Join-Path $here 'server.sh') (Join-Path $App 'server.sh') -Force
    }
    Save-Config $c

    Install-WslPart $c;    Save-Config $c
    Install-SshPart $c;    Save-Config $c
    Install-ServerPart $c; Save-Config $c
    Install-BridgePart $c

    Step 'Installing the background tunnel'
    $c.Autostart = Confirm 'Start the mic tunnel automatically when you log in to Windows?'
    Save-Config $c
    Register-Task $c.Autostart
    Install-Shim
    Start-ScheduledTask -TaskName $Task

    Step 'Checking that the server hears this PC'
    $state = ''
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 60) {
        $r = Invoke-Spin 'Waiting for the tunnel to connect' 'ssh.exe' (Ssh-Args '~/.config/pheme/status.sh')
        $state = Get-Marker $r.Out 'TUNNEL'
        if ($state -and $state -ne 'down') { break }
        Start-Sleep 2
    }
    if ($state -and $state -ne 'down' -and $state -notlike 'socket-up*') {
        Ok "Tunnel is up: the server hears this PC ($state)"
        Write-Host ''
        Write-Host 'Done. On the server, open a NEW terminal, start claude and type /voice.' -ForegroundColor Green
        Write-Host 'In a new terminal here: "pheme test" to hear yourself, "pheme status" to check everything.'
    } else {
        Warn "Tunnel not confirmed yet (state: $state). In a minute run: pheme status"
    }
}

# Small launcher so "pheme <command>" works in any new terminal (WindowsApps is on the user PATH)
function Install-Shim {
    $line = '@powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\Pheme\pheme.ps1" %*'
    Set-Content $Shim $line -Encoding ASCII
    if (($env:Path -split ';') -contains (Split-Path $Shim)) { Ok "Command 'pheme' installed (works in new terminals)" }
    else { Warn "Installed $Shim, but that folder is not on PATH; run it by full path" }
}

# Value of a PHEME_<name>=... line in server output, or ''
function Get-Marker($lines, $name) {
    $m = $lines | Select-String "^PHEME_$name=(.*)" | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value.Trim() } else { return '' }
}

# ---------- runtime commands ----------

function Do-Run {
    $c = Load-Config
    if (-not $c) { Write-Log 'no config; run install first'; return }
    $last = ''; $repeats = 0; $delay = 5
    $dir = "/run/user/$($c.RemoteUid)"
    while ($true) {
        if (-not (Test-Bridge $c.Port)) {
            "starting bridge since $(Get-Date -Format s)" | Set-Content $StateFile
            if (-not (Start-Bridge $c)) { Write-Log 'bridge did not start'; Start-Sleep 10; continue }
        }
        # One ssh call per attempt and nothing else that could hang (ConnectTimeout and
        # ServerAlive bound it). Each connection forwards a fresh socket, so a dead session the
        # server has not noticed yet (it keeps its socket ~2 h) cannot block us; pheme.sock links
        # to the newest. cleanup.sh drops sockets of sessions that are gone.
        $sock = "$dir/pheme-$(Get-Date -Format yyyyMMddHHmmss).sock"
        "tunnel attempt since $(Get-Date -Format s)" | Set-Content $StateFile
        $started = Get-Date
        $err = (Ssh-Run -Opts @('-R', "$($sock):127.0.0.1:$($c.Port)") `
            -Remote "~/.config/pheme/cleanup.sh; ln -sfn $sock $dir/pheme.sock && exec sleep infinity" -Capture | Out-String).Trim()
        "last attempt ended $(Get-Date -Format s): $err" | Set-Content $StateFile
        $msg = "tunnel ended: $err"
        # log changes right away, and a reminder every 30 identical failures
        if ($msg -ne $last) { Write-Log $msg; $last = $msg; $repeats = 0 }
        elseif ((++$repeats % 30) -eq 0) { Write-Log "still failing ($repeats retries): $err" }
        # back off while attempts fail fast (VPN down, server throttling); reset after a real session
        if (((Get-Date) - $started).TotalSeconds -gt 60) { $delay = 10 } else { $delay = [Math]::Min(60, $delay * 2) }
        Start-Sleep $delay
    }
}

# One line per check, in the order things depend on each other, with a hint when it fails
function Check($level, $name, $detail, $hint) {
    $tag = @{ ok = '[OK]'; warn = '[!!]'; fail = '[XX]'; info = '[..]' }[$level]
    $color = @{ ok = 'Green'; warn = 'Yellow'; fail = 'Red'; info = 'Gray' }[$level]
    Write-Host ("  {0}  {1,-14} {2}" -f $tag, $name, $detail) -ForegroundColor $color
    if ($hint -and $level -ne 'ok') { Write-Host "        -> $hint" }
}

function Do-Status {
    $c = Load-Config
    if (-not $c) { Warn 'Not installed. Run Install.cmd.'; return }
    Write-Host "Pheme status  $(Get-Date -Format 'yyyy-MM-dd HH:mm')  $($c.User)@$($c.Server)  (port $($c.Port), WSL $($c.Distro))"
    Write-Host ''

    $t = Get-ScheduledTask -TaskName $Task -ErrorAction SilentlyContinue
    if (-not $t) { Check fail 'Task' 'missing' 'run Install.cmd again' }
    elseif ($t.State -eq 'Running') { Check ok 'Task' "running (autostart: $($c.Autostart))" }
    else { Check fail 'Task' "$($t.State) (autostart: $($c.Autostart))" 'pheme on' }

    $running = @(& wsl.exe --list --running --quiet 2>$null | ForEach-Object { "$_".Trim() })
    if ($running -contains $c.Distro) { Check ok 'WSL' "$($c.Distro) running" }
    else { Check warn 'WSL' "$($c.Distro) not running" 'the task starts it; if the task runs, try: pheme off; pheme on' }

    if (Test-Bridge $c.Port) { Check ok 'Bridge' "socat answers on 127.0.0.1:$($c.Port)" }
    else { Check fail 'Bridge' "nothing on 127.0.0.1:$($c.Port)" 'socat in WSL is not running: pheme off; pheme on. Still failing: run Install.cmd again' }

    $ssh = Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" |
        Where-Object { $_.CommandLine -like "*$SshCfg*" -and $_.CommandLine -like '* -R *' } | Select-Object -First 1
    if ($ssh) { Check ok 'Tunnel' ("ssh up for {0:N0} min" -f ((Get-Date) - $ssh.CreationDate).TotalMinutes) }
    else {
        $loop = if (Test-Path $StateFile) { (Get-Content $StateFile -Raw).Trim() } else { 'never ran' }
        $hint = "run loop: $loop"
        if ($loop -match 'since (\S+)$') {
            $mins = [int]((Get-Date) - [datetime]$Matches[1]).TotalMinutes
            if ($mins -ge 2) { $hint = "run loop stuck for $mins min in: $loop. Fix: pheme on" }
        } elseif ($loop -like 'last attempt ended*') { $hint = "waiting to retry (backs off to 60 s). $loop" }
        Check fail 'Tunnel' 'no ssh tunnel process' $hint
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Spin 'Asking the server' 'ssh.exe' (Ssh-Args '~/.config/pheme/status.sh')
    $ms = $sw.ElapsedMilliseconds
    if ($r.Code -ne 0 -or -not (Get-Marker $r.Out 'TUNNEL')) {
        Check fail 'Server' 'unreachable' "VPN down, or SSH key refused. ssh said: $(($r.Out | Select-Object -First 2) -join ' ')"
    } else {
        Check ok 'Server' "reachable ($ms ms)"
        $state = Get-Marker $r.Out 'TUNNEL'
        if ($state -eq 'down') { Check fail 'Server socket' 'no forwarded socket' 'the tunnel is not connected; see the log below' }
        elseif ($state -like 'socket-up*') { Check fail 'Server socket' 'socket up, but no sound server behind it' 'WSLg or the bridge died: pheme off; pheme on' }
        elseif ($state -ne $env:COMPUTERNAME) { Check warn 'Server hears' $state "not this PC ($env:COMPUTERNAME): another PC is connected as you" }
        else { Check ok 'Server hears' "$state (this PC)" }
        $src = Get-Marker $r.Out 'SOURCE'
        if ($src) { Check ok 'Mic' "$src = the Windows default input" }
        if ((Get-Marker $r.Out 'RC') -ne 'ok') { Check fail 'Shell setup' '~/.bashrc has no pheme block' 'run Install.cmd again' }
        else { Check ok 'Shell setup' 'new terminals get PULSE_SERVER' }
        if ((Get-Marker $r.Out 'PACTL') -ne 'ok') { Check fail 'Server tools' 'pactl missing' 'sudo apt-get install pulseaudio-utils' }
    }
    Write-Host ''
    Write-Host '  Notes: terminals and Claude sessions opened before the tunnel came up need to be reopened.'
    Write-Host '         Muffled or silent? Pick the right mic in Windows Settings > System > Sound > Input.'
    if (Test-Path $Log) {
        Write-Host "`n  Last log lines ($Log):"
        Get-Content $Log -Tail 8 | ForEach-Object { "    $_" }
    }
}

function Bar($frac) {
    $n = [int]([Math]::Min(1.0, [Math]::Max(0.0, [double]$frac)) * 30)
    return '[' + ('#' * $n) + ('-' * (30 - $n)) + ']'
}

function Do-Test {
    if (-not (Load-Config)) { Warn 'Not installed. Run Install.cmd.'; return }
    Write-Host 'Mic test: a 3 s countdown, then speak for 5 s. The recording is played back to you.'
    Read-Host 'Press Enter to start' | Out-Null
    $j = Start-Job -ArgumentList $SshCfg, $Alias -ScriptBlock {
        param($cfg, $alias)
        & ssh.exe -F $cfg -o ClearAllForwardings=yes $alias '~/.config/pheme/test.sh' 2>&1 | ForEach-Object { "$_" }
    }
    $phase = 'connect'; $dur = 1; $peak = $null; $err = $null
    $t = [Diagnostics.Stopwatch]::StartNew(); $total = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        foreach ($l in @(Receive-Job $j)) {
            if ("$l" -match '^PHEME_(READY|REC|PLAY)=(\d+)') {
                if ($phase -eq 'REC' -or $phase -eq 'PLAY') { Write-Host '' }   # keep the finished bar
                else { Clear-Spin }
                $phase = $Matches[1]; $dur = [int]$Matches[2]; $t.Restart()
            }
            elseif ("$l" -match '^PHEME_PEAK=(\d+)') { $peak = [int]$Matches[1] }
            elseif ("$l" -match '^PHEME_ERR=(.*)') { $err = $Matches[1] }
            elseif ("$l" -match '^PHEME_DONE') { $phase = 'done' }
        }
        $s = $t.Elapsed.TotalSeconds
        $left = [Math]::Max(0, [Math]::Ceiling($dur - $s))
        switch ($phase) {
            'connect' { Show-Spin 'Connecting to the server' $s }
            'READY'   { Write-Host -NoNewline ("`r    Recording starts in $left ...      ") -ForegroundColor Yellow }
            'REC'     { Write-Host -NoNewline ("`r    REC   {0}  Speak now!  {1}s left " -f (Bar ($s / $dur)), $left) -ForegroundColor Red }
            'PLAY'    { Write-Host -NoNewline ("`r    PLAY  {0}  Playing back...      " -f (Bar ($s / $dur))) -ForegroundColor Cyan }
        }
        if ($j.State -ne 'Running' -and -not $j.HasMoreData) { break }
        if ($total.Elapsed.TotalSeconds -gt 45) { Stop-Job $j; $err = 'timed out'; break }
        Start-Sleep -Milliseconds 100
    }
    Remove-Job $j -Force
    if ($phase -eq 'connect' -or $phase -eq 'READY') { Clear-Spin } else { Write-Host '' }
    Write-Host ''
    if ($err) { Warn "Test failed: $err. Run: pheme status" }
    elseif ($null -eq $peak) { Warn 'No result from the server (connection dropped?). Run: pheme status' }
    elseif ($peak -ge 32000) { Warn "Level: clipping (peak $peak of 32767). Lower the mic level in Windows." }
    elseif ($peak -ge 4000) { Ok "Level: good (peak $peak of 32767)" }
    elseif ($peak -ge 1000) { Warn "Level: quiet (peak $peak of 32767). Speak closer or raise the mic level in Windows." }
    else { Warn "Level: silent (peak $peak of 32767). Wrong Windows input device, or the mic is muted." }
}

function Do-Help {
    $c = Load-Config
    $target = if ($c) { "$($c.User)@$($c.Server)" } else { 'a Linux server (not installed yet: run Install.cmd)' }
    Write-Host "pheme - forward this PC's mic and speakers to $target"
    Write-Host ''
    Write-Host '  pheme status     check every part, with hints for what to fix'
    Write-Host '  pheme test       countdown, record 5 s, play it back, judge the level'
    Write-Host '  pheme on | off   (re)start or stop the tunnel (off = the server cannot hear you)'
    Write-Host '  pheme log        last 30 log lines'
    Write-Host '  pheme install    run setup again (safe; keeps your settings)'
    Write-Host '  pheme uninstall  remove everything, on this PC and on the server'
}

function Do-Uninstall {
    $c = Load-Config
    Say 'Removing Pheme'
    Stop-All $c
    Unregister-ScheduledTask -TaskName $Task -Confirm:$false -ErrorAction SilentlyContinue
    if ($c) {
        $src = Join-Path $App 'server.sh'
        if (Test-Path $src) {
            $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(((Get-Content $src -Raw) -replace "`r", '')))
            $out = Remote "echo $b64 | base64 -d | bash -s -- uninstall"
            if ("$out" -match 'PHEME_UNINSTALLED') { Ok 'Server side removed' } else { Warn "Could not reach the server; its settings stay: $out" }
        }
        Remote "sed -i '\#pheme@$env:COMPUTERNAME#d' ~/.ssh/authorized_keys" | Out-Null   # drop our key
    }
    Remove-Item "$Key", "$Key.pub" -Force -ErrorAction SilentlyContinue
    Remove-Item $Shim -Force -ErrorAction SilentlyContinue
    Remove-Item $App -Recurse -Force -ErrorAction SilentlyContinue
    Ok 'Removed. (WSL, Ubuntu, socat and .wslconfig were left as they are.)'
}

# ---------- main ----------

$Interactive = $Cmd -ne 'run'
if ($Interactive) { Disable-QuickEdit }
try {
    switch ($Cmd) {
        'help'      { Do-Help }
        'install'   { Do-Install }
        'run'       { Do-Run }
        'status'    { Do-Status }
        'test'      { Do-Test }
        'on'        { Stop-All (Load-Config); Start-ScheduledTask -TaskName $Task; Ok 'Tunnel (re)starting'; Start-Sleep 8; Do-Status }
        'off'       { Stop-All (Load-Config); Ok 'Tunnel stopped: the server can no longer hear this PC (until "pheme on", or your next login if autostart is on).' }
        'log'       { if (Test-Path $Log) { Get-Content $Log -Tail 30 } else { Ok 'No log yet (it gets a line each time the tunnel drops)' } }
        'uninstall' { Do-Uninstall }
    }
} catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
if ($Pause -or $Cmd -eq 'install') { Write-Host ''; Read-Host 'Press Enter to close' | Out-Null }
