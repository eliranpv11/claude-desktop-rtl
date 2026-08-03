<#
.SYNOPSIS
    Claude Desktop RTL patcher for Windows (merged best-of-breed).
.DESCRIPTION
    Injects the pure RTL engine payload into Claude Desktop's renderer bundles
    and keeps the app launching:
      * Injection via a dedicated Node injector (windows/inject.mjs) that spares
        the main-process entry and preserves unpacked native modules.
      * Integrity handled by turning the Electron ASAR-integrity FUSE off
        (encoding-agnostic and verifiable) rather than a fragile byte-scan.
      * On installs guarded by cowork-svc, a certificate swap + re-sign so the
        service still trusts claude.exe.
      * Validated, atomic backups (Copy-FileSafe) and AUTOMATIC rollback on any
        failure, so a half-patch can never brick the app.

    Read-only modes (-Status, -Verify, -Preflight) never modify anything.
.NOTES
    ASCII-only on purpose: PowerShell 5.1 mis-decodes non-ASCII .ps1 bytes under
    some system codepages. All user-facing Hebrew lives in the injected payload.
#>
param(
    [switch]$Install,
    [switch]$Restore,
    [switch]$Status,
    [switch]$Verify,
    [switch]$Preflight,
    [switch]$Watch,
    [switch]$Unwatch,
    [switch]$CleanCerts,
    [switch]$Auto,
    [switch]$Repatch
)

$ErrorActionPreference = 'Stop'

# Repo root = parent of this script's folder (windows/). Used to locate the
# prebuilt payload and the injector.
$script:RepoRoot   = Split-Path -Parent $PSScriptRoot
$script:PayloadJs  = Join-Path $script:RepoRoot 'dist\payload.js'
$script:InjectMjs  = Join-Path $PSScriptRoot 'inject.mjs'
$script:StateDir   = Join-Path $env:ProgramData 'ClaudeRtl'
$script:StateFile  = Join-Path $script:StateDir 'state.json'
$script:AppHome    = Join-Path $script:StateDir 'app'    # stable copy of the runtime for the watcher
$script:WatchLog   = Join-Path $script:StateDir 'watcher.log'
$script:TaskName   = 'ClaudeRtlWatcher'
$script:Marker     = 'claude-rtl-payload'
$script:BakSuffix  = '.crtl-bak'

# --------------------------------------------------------------------------
# Logging
# --------------------------------------------------------------------------
function Write-Log($m)  { Write-Host "  [*] $m" -ForegroundColor Cyan }
function Write-Ok($m)   { Write-Host "  [+] $m" -ForegroundColor Green }
function Write-Warn2($m){ Write-Host "  [!] $m" -ForegroundColor Yellow }
function Write-Err($m)  { Write-Host "  [x] $m" -ForegroundColor Red }
function Write-Step($m) { Write-Host "`n> $m" -ForegroundColor Magenta }

# --------------------------------------------------------------------------
# Admin / elevation
# --------------------------------------------------------------------------
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Elevate {
    param([string[]]$PassArgs)
    if (-not $PSCommandPath) {
        throw "Cannot self-elevate an in-memory script. Clone the repo and run windows\patch.ps1 directly."
    }
    Write-Warn2 "Administrator rights required. Re-launching elevated..."
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$PSCommandPath`"") + $PassArgs
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList
    Exit
}

# --------------------------------------------------------------------------
# Install discovery: MSIX (Store) vs Squirrel (claude.ai .exe)
# --------------------------------------------------------------------------
function Find-ClaudeInstall {
    # MSIX / Microsoft Store. Sort by real version descending so that during an
    # update (when the old and new packages can momentarily coexist) we always
    # target the NEWEST install -- the watcher must patch what will actually run.
    $pkg = Get-AppxPackage | Where-Object { $_.Name -eq 'Claude' -or $_.Name -like '*AnthropicClaude*' } |
        Where-Object { $_.InstallLocation -like '*WindowsApps*' } |
        Sort-Object { try { [version]$_.Version } catch { [version]'0.0.0.0' } } -Descending |
        Select-Object -First 1
    if ($pkg) {
        $appDir = Join-Path $pkg.InstallLocation 'app'
        if (-not (Test-Path $appDir)) { $appDir = $pkg.InstallLocation }
        $res = Join-Path $appDir 'resources'
        return [pscustomobject]@{
            Model      = 'MSIX'
            Root       = $pkg.InstallLocation
            AppDir     = $appDir
            Asar       = Join-Path $res 'app.asar'
            Exe        = Join-Path $appDir 'claude.exe'
            CoworkSvc  = Join-Path $res 'cowork-svc.exe'
            Version    = $pkg.Version
            Package    = $pkg
        }
    }

    # Squirrel (claude.ai installer) -- newest app-* folder wins.
    $base = Join-Path $env:LOCALAPPDATA 'AnthropicClaude'
    if (Test-Path $base) {
        $appDir = Get-ChildItem -Path $base -Directory -Filter 'app-*' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -First 1
        if ($appDir) {
            $res = Join-Path $appDir.FullName 'resources'
            $ver = if ($appDir.Name -match 'app-(.+)$') { $matches[1] } else { $null }
            return [pscustomobject]@{
                Model      = 'Squirrel'
                Root       = $base
                AppDir     = $appDir.FullName
                Asar       = Join-Path $res 'app.asar'
                Exe        = Join-Path $appDir.FullName 'claude.exe'
                CoworkSvc  = Join-Path $res 'cowork-svc.exe'
                Version    = $ver
                Package    = $null
            }
        }
    }
    return $null
}

# --------------------------------------------------------------------------
# Discover a STAGED (downloaded, not-yet-activated) MSIX update.
#
# MSIX "deferred registration": when Claude updates while running, Windows writes
# the ENTIRE new version to a fresh WindowsApps\Claude_<newver>_..\ folder and DEFERS
# activation until Claude next restarts -- often HOURS later (verified: ~3h gap on
# this machine). During that window the new folder is complete and UNLOCKED (the old
# version is what runs), so we can pre-patch it with zero disruption; the user then
# restarts straight into an already-RTL build -- no kill, no icon, no click.
#
# Get-AppxPackage (per-user) reports only the ACTIVE version during this window, so
# we discover the staged folder two ways and take the highest version strictly newer
# than the active one. Returns a Claude-install-like object (Staged=$true) or $null.
# --------------------------------------------------------------------------
function Find-StagedClaudeUpdate([object]$Active) {
    if (-not $Active -or $Active.Model -ne 'MSIX') { return $null }
    $activeVer = try { [version]$Active.Version } catch { [version]'0.0.0.0' }
    $family = if ($Active.Package) { $Active.Package.PackageFamilyName } else { 'Claude_pzs8sxrjxfjjc' }
    $publisherId = ($family -split '_')[-1]

    $cands = @()   # each: @{ Ver=[version]; Path=<install root> }

    # Method 1: Get-AppxPackage -AllUsers (elevated) can surface STAGED packages that
    # the plain per-user view hides during the deferred-registration window.
    try {
        Get-AppxPackage -AllUsers -Name 'Claude' -ErrorAction Stop | ForEach-Object {
            $v = try { [version]$_.Version } catch { $null }
            if ($v -and $_.InstallLocation -and (Test-Path $_.InstallLocation)) { $cands += @{ Ver = $v; Path = $_.InstallLocation } }
        }
    } catch { Write-WatchLog "staged-scan: AllUsers method unavailable ($(($_.Exception.Message -replace '\s+',' ').Trim()))." }

    # Method 2: scan WindowsApps folders directly (ground truth: the folder is what
    # will actually activate). Needs elevation to LIST the protected directory.
    try {
        $wa = Join-Path $env:ProgramFiles 'WindowsApps'
        Get-ChildItem -LiteralPath $wa -Directory -Filter "Claude_*__$publisherId" -ErrorAction Stop | ForEach-Object {
            if ($_.Name -match '^Claude_([0-9][0-9.]*)_') {
                $v = try { [version]$matches[1] } catch { $null }
                if ($v) { $cands += @{ Ver = $v; Path = $_.FullName } }
            }
        }
    } catch { Write-WatchLog "staged-scan: WindowsApps listing unavailable ($(($_.Exception.Message -replace '\s+',' ').Trim()))." }

    # Method 3 (most robust): read the AppX deployment log for a recently STAGED
    # Claude package. The log is readable WITHOUT elevation, and it hands us the
    # exact folder name -- so even when we cannot LIST WindowsApps we can access that
    # one known child path directly (Test-Path a specific child works unprivileged;
    # only listing the parent is blocked). This is what makes detection reliable.
    try {
        $seen = @{}
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-AppXDeploymentServer/Operational'; StartTime = (Get-Date).AddDays(-3) } -ErrorAction Stop |
            ForEach-Object {
                foreach ($mm in [regex]::Matches($_.Message, "Claude_([0-9][0-9.]+)_[a-z0-9]+__$publisherId")) {
                    $full = $mm.Value
                    if (-not $seen.ContainsKey($full)) {
                        $seen[$full] = $true
                        $v = try { [version]$mm.Groups[1].Value } catch { $null }
                        $path = Join-Path (Join-Path $env:ProgramFiles 'WindowsApps') $full
                        if ($v -and (Test-Path $path)) { $cands += @{ Ver = $v; Path = $path } }
                    }
                }
            }
    } catch { Write-WatchLog "staged-scan: AppX log method unavailable ($(($_.Exception.Message -replace '\s+',' ').Trim()))." }

    # Highest candidate strictly newer than the ACTIVE version = the staged update.
    $top = $cands | Where-Object { $_.Ver -gt $activeVer } | Sort-Object { $_.Ver } -Descending | Select-Object -First 1
    if (-not $top) { return $null }

    $appDir = Join-Path $top.Path 'app'
    if (-not (Test-Path $appDir)) { $appDir = $top.Path }
    $asar = Join-Path $appDir 'resources\app.asar'
    if (-not (Test-Path $asar)) { Write-WatchLog "staged-scan: v$($top.Ver) found but app.asar missing (incomplete stage); skipping this tick."; return $null }
    return [pscustomobject]@{
        Model     = 'MSIX'
        Root      = $top.Path
        AppDir    = $appDir
        Asar      = $asar
        Exe       = Join-Path $appDir 'claude.exe'
        CoworkSvc = Join-Path $appDir 'resources\cowork-svc.exe'
        Version   = "$($top.Ver)"
        Package   = $null      # not yet registered; the -Staged path never launches it
        Staged    = $true
    }
}

# --------------------------------------------------------------------------
# File integrity helpers (the safety harness)
# --------------------------------------------------------------------------
function Compute-AsarHash([string]$Path) {
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $br = New-Object System.IO.BinaryReader($fs)
        $fs.Seek(12, 'Begin') | Out-Null
        $jsonSize = $br.ReadUInt32()
        if ($jsonSize -le 0 -or $jsonSize -gt 10485760) { throw "abnormal ASAR header size $jsonSize" }
        $jsonBytes = $br.ReadBytes([int]$jsonSize)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $h = $sha.ComputeHash($jsonBytes)
        return ([BitConverter]::ToString($h)).Replace('-', '').ToLower()
    } finally { $fs.Close() }
}

function Test-FileValid([string]$Path, [string]$Type) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $len = (Get-Item -LiteralPath $Path).Length
        if ($len -lt 16) { return $false }
        switch ($Type) {
            'asar' { $null = Compute-AsarHash $Path; return $true }
            'pe' {
                if ($len -lt 1048576) { return $false }
                $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
                try { return ($fs.ReadByte() -eq 0x4D -and $fs.ReadByte() -eq 0x5A) }
                finally { $fs.Close() }
            }
            default { return ($len -gt 0) }
        }
    } catch { return $false }
}

function Copy-FileSafe([string]$Source, [string]$Dest, [string]$ValidateAs) {
    if (-not (Test-Path -LiteralPath $Source)) { throw "Copy-FileSafe: source missing: $Source" }
    if ($ValidateAs -and -not (Test-FileValid $Source $ValidateAs)) {
        throw "Refusing to copy a corrupt source ($ValidateAs): $Source"
    }
    $tmp = "$Dest.tmp"
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    try {
        Copy-Item -LiteralPath $Source -Destination $tmp -Force -ErrorAction Stop
    } catch {
        # Byte-level fallback for locked binaries.
        [System.IO.File]::WriteAllBytes($tmp, [System.IO.File]::ReadAllBytes($Source))
    }
    $sl = (Get-Item -LiteralPath $Source).Length
    $tl = (Get-Item -LiteralPath $tmp).Length
    if ($sl -ne $tl) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw "Copy-FileSafe: size mismatch for $Dest" }
    if ($ValidateAs -and -not (Test-FileValid $tmp $ValidateAs)) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Copy-FileSafe: copy failed integrity ($ValidateAs) for $Dest"
    }
    Move-Item -LiteralPath $tmp -Destination $Dest -Force
}

function Wait-FileUnlock([string]$Path, [int]$Timeout = 15) {
    if (-not (Test-Path $Path)) { return }
    for ($i = 0; $i -lt $Timeout; $i++) {
        try { $fs = [System.IO.File]::Open($Path, 'Open', 'ReadWrite', 'None'); $fs.Close(); return }
        catch { Start-Sleep -Seconds 1 }
    }
    throw "File still locked after ${Timeout}s: $Path"
}

# Fast native byte search (ISO-8859-1 round-trip -> String.IndexOf).
function Find-Bytes([byte[]]$Hay, [byte[]]$Needle, [int]$Start = 0) {
    if (-not $Needle -or $Needle.Length -eq 0 -or -not $Hay -or $Hay.Length -lt $Needle.Length) { return -1 }
    $enc = [System.Text.Encoding]::GetEncoding(28591)
    return $enc.GetString($Hay).IndexOf($enc.GetString($Needle), [Math]::Max(0, $Start), [System.StringComparison]::Ordinal)
}

# --------------------------------------------------------------------------
# Service / process control
# --------------------------------------------------------------------------
function Get-CoworkService {
    return Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
        Where-Object { $_.PathName -match 'cowork-svc' } | Select-Object -First 1
}

# Kill the Desktop claude.exe / cowork-svc for THIS install only. Never touches a
# Claude Code editor (its exe lives under \claude-code\). Safe to call repeatedly.
function Stop-ClaudeProcs([object]$Claude) {
    $dir = if ($Claude -and $Claude.AppDir) { $Claude.AppDir } else { $null }
    foreach ($proc in (Get-Process -Name 'claude', 'cowork-svc' -ErrorAction SilentlyContinue)) {
        $path = $null; try { $path = $proc.Path } catch {}
        # Hard exclusion: the Claude Code CLI/editor is never a target.
        if ($path -and $path -match '\\claude-code\\') { continue }
        $belongs = $false
        if ($dir -and $path) { $belongs = $path.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase) }
        if (-not $belongs -and $path) { $belongs = ($path -match 'WindowsApps\\Claude_|AnthropicClaude\\app-') }
        # cowork-svc without a readable path is the guarded service -- safe to stop mid-patch.
        if (-not $belongs -and $proc.Name -eq 'cowork-svc' -and -not $path) { $belongs = $true }
        if ($belongs) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    }
}

# -NoStop: quiet mode used by the auto-watcher. It stops ONLY the guarded
# background service (needed to re-sign claude.exe) and NEVER force-kills the
# Claude UI. We only ever reach the quiet re-patch when the UI is already closed
# (files unlocked), so there is nothing visible to disturb -- no interruption.
function Stop-ClaudeStack([object]$Claude, [switch]$NoStop, [switch]$Staged) {
    # Pre-patching a STAGED update: its files are not the ones running (the OLD
    # version is), so we touch NOTHING -- not the UI, not the cowork service.
    if ($Staged) { return }
    if (-not $NoStop) { Write-Step 'Halting Claude and cowork-svc...' }
    $svc = Get-CoworkService
    if ($svc) {
        Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue
        for ($i = 0; $i -lt 10; $i++) {
            if ((Get-Service -Name $svc.Name -ErrorAction SilentlyContinue).Status -eq 'Stopped') { break }
            Start-Sleep -Seconds 1
        }
    }
    if ($NoStop) { return }   # never kill the UI in quiet mode
    Stop-ClaudeProcs $Claude
    Start-Sleep -Seconds 2
    Write-Ok 'Stopped.'
}

function Start-ClaudeStack([object]$Claude, [switch]$NoStop, [switch]$Staged) {
    # Staged pre-patch never started anything, so there is nothing to restart and
    # nothing to launch -- the user's running (old) Claude must stay untouched.
    if ($Staged) { return }
    if (-not $NoStop) { Write-Step 'Restarting cowork-svc and launching Claude...' }
    $svc = Get-CoworkService
    if ($svc) {
        try { Start-Service -Name $svc.Name -ErrorAction Stop; if (-not $NoStop) { Write-Ok "Service $($svc.Name) started." } }
        catch { if (-not $NoStop) { Write-Warn2 "Could not start $($svc.Name): $($_.Exception.Message)" } }
    }
    if ($NoStop) { return }   # leave the UI closed, as the user left it (no forced launch)
    try {
        if ($Claude.Model -eq 'MSIX' -and $Claude.Package) {
            Start-Process "shell:AppsFolder\$($Claude.Package.PackageFamilyName)!Claude" -ErrorAction Stop
        } elseif (Test-Path $Claude.Exe) {
            Start-Process -FilePath $Claude.Exe -ErrorAction Stop
        }
        Write-Ok 'Claude launched.'
    } catch { Write-Warn2 "Launch Claude manually. ($($_.Exception.Message))" }
}

# Non-destructive lock test: try an exclusive READ open (open+close, writes nothing).
# READ is ACL-allowed on WindowsApps even before takeown, so a failure here is a
# GENUINE sharing violation (another process -- the running Claude, or an in-progress
# activation -- holds the file), NOT an ACL artifact. This is the fix for the bug
# that made every staged pre-patch bail: the old test opened for ReadWrite, which a
# fresh staged folder's ACL denies BEFORE Grant-Write, so an unlocked-but-not-yet-
# owned staged folder was misreported as "locked (activating)". An UnauthorizedAccess
# (pure ACL) is therefore NOT a lock -- Grant-Write resolves it. The app.asar is the
# reliable signal: a running Claude holds it; a running claude.exe does NOT keep a
# conflicting handle (the loader closes it after mapping the image), so callers key on
# the asar, never the exe, to decide "is this version running?".
function Test-AsarLocked([string]$Path) {
    if (-not (Test-Path $Path)) { return $false }
    try { $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'None'); $fs.Close(); return $false }
    catch [System.UnauthorizedAccessException] { return $false }   # ACL only; takeown fixes it
    catch { return $true }                                          # sharing violation = held by a process
}

function Grant-Write([string]$Path) {
    cmd.exe /c "takeown /F `"$Path`" /R /D Y >nul 2>&1"
    cmd.exe /c "icacls `"$Path`" /grant `"*S-1-5-32-544:(OI)(CI)F`" /T /Q >nul 2>&1"
}

# --------------------------------------------------------------------------
# Node tooling (bundled node if present, else npx)
# --------------------------------------------------------------------------
function Test-NodeTooling {
    try { $null = & cmd.exe /c 'node --version 2>&1'; if ($LASTEXITCODE -ne 0) { return $false } }
    catch { return $false }
    return $true
}
function Invoke-Asar([string[]]$AsarArgs) {
    $cmd = 'npx --yes @electron/asar ' + ($AsarArgs -join ' ')
    cmd.exe /c $cmd
    return $LASTEXITCODE
}
function Invoke-Fuses([string[]]$FuseArgs) {
    $cmd = 'npx --yes @electron/fuses ' + ($FuseArgs -join ' ')
    # Capture output so a failure surfaces its real reason (lock vs. missing
    # sentinel vs. network) instead of a bare non-zero exit code.
    $out = & cmd.exe /c "$cmd 2>&1"
    $script:LastFuseOutput = ($out | Out-String).Trim()
    return $LASTEXITCODE
}

# --------------------------------------------------------------------------
# State
# --------------------------------------------------------------------------
function Save-State([object]$Claude) {
    if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
    @{
        model   = $Claude.Model
        version = "$($Claude.Version)"
        appDir  = $Claude.AppDir
        at      = (Get-Date).ToUniversalTime().ToString('o')
    } | ConvertTo-Json | Set-Content -Path $script:StateFile -Encoding ASCII
}

# --------------------------------------------------------------------------
# Backups / restore (validated, all-or-nothing)
# --------------------------------------------------------------------------
function Get-BackupTargets([object]$Claude) {
    $t = @(
        @{ Orig = $Claude.Asar; Bak = "$($Claude.Asar)$script:BakSuffix"; Type = 'asar' },
        @{ Orig = $Claude.Exe;  Bak = "$($Claude.Exe)$script:BakSuffix";  Type = 'pe' }
    )
    if (Test-Path $Claude.CoworkSvc) {
        $t += @{ Orig = $Claude.CoworkSvc; Bak = "$($Claude.CoworkSvc)$script:BakSuffix"; Type = 'pe' }
    }
    return $t
}

function Backup-Originals([object]$Claude) {
    Write-Step 'Creating validated backups...'
    foreach ($p in Get-BackupTargets $Claude) {
        if (-not (Test-Path $p.Orig)) { continue }
        Wait-FileUnlock $p.Orig
        if (-not (Test-Path $p.Bak)) {
            Copy-FileSafe $p.Orig $p.Bak $p.Type
            Write-Ok "backed up $(Split-Path $p.Orig -Leaf)"
        } else {
            Write-Log "backup already exists for $(Split-Path $p.Orig -Leaf)"
        }
    }
}

function Restore-FromBackups([object]$Claude, [switch]$Rollback) {
    $targets = Get-BackupTargets $Claude
    # Pre-flight: every existing backup must be valid, or we refuse (all-or-nothing).
    $bad = @()
    foreach ($p in $targets) {
        if ((Test-Path $p.Bak) -and -not (Test-FileValid $p.Bak $p.Type)) { $bad += (Split-Path $p.Bak -Leaf) }
    }
    if ($bad.Count -gt 0) {
        Write-Err "Corrupt backup(s): $($bad -join ', '). Refusing to restore (would make things worse)."
        Write-Warn2 "Reinstall Claude to recover."
        return $false
    }
    # Snapshot current state so a botched restore is itself reversible.
    $snaps = @()
    foreach ($p in $targets) {
        if (Test-Path $p.Orig) {
            $snap = "$($p.Orig).pre-rollback"
            try { Copy-Item -LiteralPath $p.Orig -Destination $snap -Force -ErrorAction Stop; $snaps += $snap } catch {}
        }
    }
    $restored = $false
    foreach ($p in $targets) {
        if (Test-Path $p.Bak) {
            try { Wait-FileUnlock $p.Orig; Copy-Item -LiteralPath $p.Bak -Destination $p.Orig -Force -ErrorAction Stop; $restored = $true; Write-Ok "restored $(Split-Path $p.Orig -Leaf)" }
            catch { Write-Warn2 "failed to restore $(Split-Path $p.Orig -Leaf): $($_.Exception.Message)" }
        }
    }
    foreach ($s in $snaps) { if (Test-Path $s) { Remove-Item -LiteralPath $s -Force -ErrorAction SilentlyContinue } }
    return $restored
}

# --------------------------------------------------------------------------
# Certificate dance (only where cowork-svc verifies claude.exe)
# --------------------------------------------------------------------------
function New-FittingCert([int]$HoleSize, [string]$Subject) {
    # Try progressively smaller keys until the DER fits the fixed hole.
    $attempts = @(
        @{ Algo = 'RSA';  Len = 2048 },
        @{ Algo = 'ECDSA_nistP256'; Len = $null },
        @{ Algo = 'RSA';  Len = 1024 }
    )
    foreach ($a in $attempts) {
        $params = @{
            Subject           = $Subject
            Type              = 'CodeSigningCert'
            CertStoreLocation = 'Cert:\LocalMachine\My'
            FriendlyName      = 'Claude_RTL_SelfSigned'
            KeyExportPolicy   = 'NonExportable'
        }
        if ($a.Algo -eq 'RSA') { $params.KeyAlgorithm = 'RSA'; $params.KeyLength = $a.Len }
        else { $params.KeyAlgorithm = 'ECDSA_nistP256' }
        $cert = New-SelfSignedCertificate @params
        if ($cert.RawData.Length -le $HoleSize) {
            Write-Ok "cert fits: $($a.Algo)$(if($a.Len){"-$($a.Len)"}) = $($cert.RawData.Length) / $HoleSize bytes"
            return $cert
        }
        Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Thumbprint -eq $cert.Thumbprint } | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    throw "No self-signed cert small enough for the $HoleSize-byte hole."
}

function Invoke-CertDance([object]$Claude, [switch]$NoStop, [switch]$Staged) {
    if (-not (Test-Path $Claude.CoworkSvc)) { Write-Log 'No cowork-svc.exe; skipping cert dance.'; return }
    Write-Step 'Certificate swap + re-sign (cowork-svc guarded)...'

    # Work from the pristine backup so re-runs always find the original Anthropic cert.
    $svcSource = if (Test-Path "$($Claude.CoworkSvc)$script:BakSuffix") { "$($Claude.CoworkSvc)$script:BakSuffix" } else { $Claude.CoworkSvc }
    $svcBytes  = [System.IO.File]::ReadAllBytes($svcSource)
    $anchor    = [System.Text.Encoding]::ASCII.GetBytes('Anthropic, PBC')

    $start = -1; $holeSize = 0; $offset = 0
    while ($true) {
        $ap = Find-Bytes $svcBytes $anchor $offset
        if ($ap -eq -1) { break }
        $limit = [Math]::Max(0, $ap - 2000)
        for ($i = $ap; $i -ge $limit; $i--) {
            if ($svcBytes[$i] -eq 0x30 -and $svcBytes[$i + 1] -eq 0x82) {
                $sz = 4 + (([int]$svcBytes[$i + 2] -shl 8) -bor [int]$svcBytes[$i + 3])
                if ($sz -gt 500 -and $sz -lt 4000 -and $i -lt $ap -and ($i + $sz) -gt $ap) { $start = $i; $holeSize = $sz; break }
            }
        }
        if ($start -ne -1) { break }
        $offset = $ap + 1
    }
    if ($start -eq -1) { throw 'Anthropic certificate not located in cowork-svc.exe.' }
    Write-Log ("cert hole at 0x{0:x} size {1}" -f $start, $holeSize)

    # Clone original signer subject (cosmetic stealth) if available.
    $subject = 'CN=Anthropic PBC, O=Anthropic PBC'
    try {
        $exeSource = if (Test-Path "$($Claude.Exe)$script:BakSuffix") { "$($Claude.Exe)$script:BakSuffix" } else { $Claude.Exe }
        $sig = Get-AuthenticodeSignature -FilePath $exeSource
        if ($sig -and $sig.SignerCertificate) { $subject = $sig.SignerCertificate.Subject }
    } catch {}

    # Purge any PRIOR Claude RTL certs (and their private keys) BEFORE minting the
    # new one, so re-installs/updates never pile up fake "Anthropic, PBC" certs in
    # the trust store. Must run before New-FittingCert (the new cert shares the
    # FriendlyName, so cleaning after would delete the one we are about to use).
    # EXCEPTION -- staged pre-patch: the OLD version is still RUNNING and may be
    # relying on its own RTL cert; purging it now would break its Cowork mid-session.
    # We keep both certs during the (hours-long) window; the watcher purges the stale
    # one once the new version activates (Remove-StaleCerts), converging back to one.
    if (-not $Staged) { Remove-RtlCerts }
    $cert = New-FittingCert -HoleSize $holeSize -Subject $subject
    # Add a PUBLIC-ONLY copy to Trusted Root -- NEVER the key-bearing cert. Adding
    # the private-key cert makes LocalMachine\Root persist its own copy of the key,
    # which then survives the My-store key wipe (leaving a usable "Anthropic, PBC"
    # signing key trusted machine-wide). The re-sign below still uses the key from
    # the My-store cert; the chain validates against this trusted public copy.
    $pub = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 (, $cert.RawData)
    try { $pub.FriendlyName = 'Claude_RTL_SelfSigned' } catch {}
    $root = New-Object System.Security.Cryptography.X509Certificates.X509Store('Root', 'LocalMachine')
    $root.Open('ReadWrite'); $root.Add($pub); $root.Close()
    Write-Ok 'Public cert added to Trusted Root (no private key in the store; prior certs purged).'

    # Re-sign claude.exe (its bytes changed from inject + fuse-off).
    Wait-FileUnlock $Claude.Exe
    Invoke-ReSign $Claude.Exe $cert -NoStop:($NoStop -or $Staged)

    # Swap cert bytes in cowork-svc.exe (zero-padded to preserve size), re-sign.
    $newCert = $cert.RawData
    $padded  = New-Object byte[] $holeSize
    [Array]::Copy($newCert, 0, $padded, 0, $newCert.Length)
    [Array]::Copy($padded, 0, $svcBytes, $start, $holeSize)
    Wait-FileUnlock $Claude.CoworkSvc
    [System.IO.File]::WriteAllBytes($Claude.CoworkSvc, $svcBytes)
    Invoke-ReSign $Claude.CoworkSvc $cert -NoStop:($NoStop -or $Staged)
    Write-Ok 'cowork-svc.exe cert replaced and re-signed.'

    # Wipe the private key; keep the public cert in Root for verification.
    Remove-CertPrivateKey $cert.Thumbprint
}

function Invoke-ReSign([string]$Path, $Cert, [switch]$NoStop) {
    for ($i = 1; $i -le 6; $i++) {
        try {
            # A respawned claude.exe can re-lock the binary between phases. In
            # interactive mode we clear it; in QUIET mode we NEVER force-kill --
            # we just wait, and if it stays locked the attempt fails and the
            # watcher retries later (once Claude is closed again).
            if (-not $NoStop) { Stop-ClaudeProcs $null }
            Wait-FileUnlock $Path 8
            $r = Set-AuthenticodeSignature -FilePath $Path -Certificate $Cert -HashAlgorithm SHA256 -ErrorAction Stop
            if ($r.Status -eq 'Valid') { if (-not $NoStop) { Write-Ok "re-signed $(Split-Path $Path -Leaf)" }; return }
        } catch { Start-Sleep -Seconds 2 }
    }
    throw "Failed to re-sign $(Split-Path $Path -Leaf) after 6 attempts."
}

function Remove-CertPrivateKey([string]$Thumb) {
    try {
        $my = New-Object System.Security.Cryptography.X509Certificates.X509Store('My', 'LocalMachine')
        $my.Open('ReadWrite')
        $found = $my.Certificates | Where-Object { $_.Thumbprint -eq $Thumb }
        if ($found) {
            if ($found.HasPrivateKey) {
                try {
                    $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($found)
                    if ($rsa -is [System.Security.Cryptography.RSACng]) { $rsa.Key.Delete() }
                    else {
                        $ecdsa = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($found)
                        if ($ecdsa -is [System.Security.Cryptography.ECDsaCng]) { $ecdsa.Key.Delete() }
                    }
                } catch {}
            }
            $my.Remove($found)
        }
        $my.Close()
        Write-Ok 'Private signing key wiped (public cert retained in Root).'
    } catch { Write-Warn2 "Could not wipe private key: $($_.Exception.Message)" }
}

# Remove EVERY Claude RTL self-signed cert from both stores, and delete the
# private-key container too (Remove-Item alone orphans the CNG key on disk). Also
# catches certs that lost our FriendlyName by matching a self-signed cert whose
# subject clones Anthropic's -- safe, because the REAL Anthropic code-signing
# cert is CA-issued (Issuer != Subject) and never lands in these machine stores.
function Remove-RtlCerts([string]$KeepThumbprint) {
    $count = 0
    foreach ($store in @('My', 'Root')) {
        Get-ChildItem "Cert:\LocalMachine\$store" -ErrorAction SilentlyContinue |
            Where-Object {
                ($_.FriendlyName -eq 'Claude_RTL_SelfSigned' -or
                 ($_.Issuer -eq $_.Subject -and $_.Subject -match 'Anthropic')) -and
                ($KeepThumbprint -eq '' -or $_.Thumbprint -ne $KeepThumbprint)
            } |
            ForEach-Object {
                if ($_.HasPrivateKey) {
                    try {
                        $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($_)
                        if ($rsa -is [System.Security.Cryptography.RSACng]) { $rsa.Key.Delete() }
                        else {
                            $ec = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($_)
                            if ($ec -is [System.Security.Cryptography.ECDsaCng]) { $ec.Key.Delete() }
                        }
                    } catch {}
                }
                Remove-Item $_.PSPath -Force -ErrorAction SilentlyContinue
                $count++
            }
    }
    if ($count -gt 0) { Write-Log "Removed $count prior Claude RTL certificate(s) (+ private keys)." }
}

# --------------------------------------------------------------------------
# Preflight (read-only)
# --------------------------------------------------------------------------
function Invoke-Preflight {
    Write-Step 'Preflight (read-only)...'
    $ok = $true
    $claude = Find-ClaudeInstall
    if (-not $claude) { Write-Err 'Claude Desktop not found (MSIX or claude.ai install).'; return $false }
    Write-Ok "Found $($claude.Model) install v$($claude.Version) at $($claude.AppDir)"
    if (-not (Test-Path $claude.Asar)) { Write-Err "app.asar missing: $($claude.Asar)"; $ok = $false }
    if (-not (Test-Path $script:PayloadJs)) { Write-Err "payload missing: $script:PayloadJs (run: npm run build)"; $ok = $false } else { Write-Ok 'payload present' }
    if (-not (Test-Path $script:InjectMjs)) { Write-Err "injector missing: $script:InjectMjs"; $ok = $false } else { Write-Ok 'injector present' }
    if (-not (Test-NodeTooling)) { Write-Err 'Node.js not found in PATH (needed for asar/fuses).'; $ok = $false } else { Write-Ok 'node present' }
    if ($claude.Model -eq 'MSIX' -and -not (Test-Admin)) { Write-Warn2 'MSIX install: administrator rights will be required for -Install.' }
    $running = Get-Process -Name claude -ErrorAction SilentlyContinue
    if ($running) { Write-Warn2 'Claude is running; it will be closed during install.' }
    if ($ok) { Write-Ok 'Preflight passed.' } else { Write-Err 'Preflight failed; resolve the items above.' }
    return $ok
}

# --------------------------------------------------------------------------
# Status / Verify (read-only)
# --------------------------------------------------------------------------
function Test-AsarPatched([string]$Asar) {
    if (-not (Test-Path $Asar)) { return $false }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Asar)
        return (Find-Bytes $bytes ([System.Text.Encoding]::ASCII.GetBytes($script:Marker)) 0) -ge 0
    } catch { return $false }
}

# Is claude.exe signed by OUR patch certificate (as opposed to pristine, or broken)?
#
# This single predicate distinguishes all three states, because the ORIGINAL Anthropic
# signature is CA-issued (Issuer = DigiCert, != Subject) while ours is self-signed
# (Issuer = Subject, cloned subject + public copy in LocalMachine\Root):
#   * Valid + Issuer=Subject  -> we patched and re-signed it     (the exe half landed)
#   * Valid + Issuer!=Subject -> pristine, CA-signed             (the exe half is ABSENT)
#   * HashMismatch/NotSigned  -> modified but never re-signed    (the exe half BROKE)
# Status='Valid' alone is exactly the WinVerifyTrust verdict cowork-svc computes, and the
# issuer test adds the "is this OUR signature" half for free -- no extra file I/O.
#
# -Cached is for the 5-minute watcher tick ONLY. Get-AuthenticodeSignature hashes the
# ENTIRE ~222MB claude.exe (measured: ~6.2s), so verifying it every tick would burn ~2%
# of a core forever. The exe only changes when we patch it or an update swaps in a new
# folder, so the watcher memoizes the verdict against (path, length, LastWriteTimeUtc)
# and re-hashes only when one of those moves. Read-only modes NEVER pass -Cached: they
# do the real check and write nothing, preserving the "-Status/-Verify never modify
# anything" contract.
function Test-RtlSignature([string]$Exe, [switch]$Cached) {
    if (-not (Test-Path $Exe)) { return $false }
    $measure = {
        try {
            $sig = Get-AuthenticodeSignature -FilePath $Exe
            if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) { return $false }
            return ($sig.SignerCertificate.Issuer -eq $sig.SignerCertificate.Subject)
        } catch { return $false }
    }
    if (-not $Cached) { return (& $measure) }

    $key = try { $fi = Get-Item -LiteralPath $Exe; '{0}|{1}|{2}' -f $Exe, $fi.Length, $fi.LastWriteTimeUtc.Ticks } catch { $null }
    if (-not $key) { return (& $measure) }
    $cacheFile = Join-Path $script:StateDir 'sig-cache.json'
    try {
        if (Test-Path $cacheFile) {
            $c = Get-Content $cacheFile -Raw | ConvertFrom-Json
            if ($c -and $c.key -eq $key) { return [bool]$c.valid }
        }
    } catch {}
    $valid = & $measure
    try {
        if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
        @{ key = $key; valid = [bool]$valid } | ConvertTo-Json | Set-Content -Path $cacheFile -Encoding ASCII
    } catch {}
    return $valid
}

# WHY this exists: the asar marker alone is NOT proof the install is HEALTHY. A patch has
# two byte-level halves that must BOTH land -- (1) the RTL payload injected into app.asar,
# and (2) claude.exe fuse-flipped AND re-signed so cowork-svc still trusts it. A failed
# quiet/staged re-patch can strand EITHER half, and the rollback cannot always undo it if a
# reopened Claude re-locks the files. Both stranded states are silent killers:
#   * asar patched + exe modified-but-unsigned -> cowork-svc rejects the client via
#     WinVerifyTrust ("client executable is not signed"), the Cowork VM never starts
#     ("RPC pipe closed"), and every VM-hosted scheduled task stops firing.
#   * asar patched + exe PRISTINE (rollback restored the exe but not the asar) -> the
#     ASAR-integrity fuse is back ON over a modified asar, so Claude will not launch AT ALL.
# The old marker-only check reported BOTH as "patched, nothing to do", making them
# permanent. Health therefore means: asar patched AND, where a verifier exists, claude.exe
# carries OUR signature. Installs with no cowork-svc never get the cert dance at all (a
# fuse-only HashMismatch there is expected), so the marker suffices for them.
function Test-PatchHealthy([object]$Claude, [switch]$Cached) {
    if (-not (Test-AsarPatched $Claude.Asar)) { return $false }
    if (-not ($Claude.CoworkSvc) -or -not (Test-Path $Claude.CoworkSvc)) { return $true }
    return (Test-RtlSignature $Claude.Exe -Cached:$Cached)
}

function Get-Status {
    $claude = Find-ClaudeInstall
    if (-not $claude) { Write-Err 'Claude not found.'; return }
    Write-Host "`nClaude Desktop RTL - status" -ForegroundColor Cyan
    Write-Host ("  install model : {0}" -f $claude.Model)
    Write-Host ("  version       : {0}" -f $claude.Version)
    Write-Host ("  app dir       : {0}" -f $claude.AppDir)
    Write-Host ("  payload built : {0}" -f (Test-Path $script:PayloadJs))
    Write-Host ("  asar patched  : {0}" -f (Test-AsarPatched $claude.Asar))
    if (Test-Path $claude.CoworkSvc) {
        Write-Host ("  claude.exe sig: {0}" -f (Get-ExeSigDisplay $claude.Exe))
    }
    Write-Host ("  healthy       : {0} (asar payload + the matching claude.exe signature)" -f (Test-PatchHealthy $claude))
    Write-Host ("  backup asar   : {0}" -f (Test-Path "$($claude.Asar)$script:BakSuffix"))
    $watch = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    Write-Host ("  auto re-patch : {0}" -f ([bool]$watch))
    Write-Host ("  RTL certs     : {0} (should be 1 when patched, 0 when restored)" -f (Get-RtlCertCount))
}

# Human-readable claude.exe signature verdict, naming the ACTUAL failure mode rather than
# a bare status code -- the three states are diagnosed very differently by a user.
function Get-ExeSigDisplay([string]$Exe) {
    try {
        $sig = Get-AuthenticodeSignature -FilePath $Exe
        if ($sig.Status -ne 'Valid') {
            return ("{0} (modified but never re-signed; the Cowork VM will refuse it -> run -Repatch)" -f $sig.Status)
        }
        if ($sig.SignerCertificate -and $sig.SignerCertificate.Issuer -eq $sig.SignerCertificate.Subject) {
            return 'Valid (signed by the RTL certificate)'
        }
        return 'Valid (PRISTINE, CA-signed; the claude.exe half of the patch is absent)'
    } catch { return 'unknown' }
}

# Count our self-signed certs across both machine stores (accumulation check).
function Get-RtlCertCount {
    $n = 0
    foreach ($store in @('My', 'Root')) {
        $n += (Get-ChildItem "Cert:\LocalMachine\$store" -ErrorAction SilentlyContinue |
            Where-Object {
                $_.FriendlyName -eq 'Claude_RTL_SelfSigned' -or
                ($_.Issuer -eq $_.Subject -and $_.Subject -match 'Anthropic')
            } | Measure-Object).Count
    }
    return $n
}

function Test-Verify {
    $claude = Find-ClaudeInstall
    if (-not $claude) { Write-Err 'Claude not found.'; return $false }
    Write-Step 'Verify (read-only)...'
    $asarOk = Test-AsarPatched $claude.Asar
    Write-Host ("  asar payload marker : {0}" -f $asarOk)
    if (Test-Path $claude.CoworkSvc) {
        Write-Host ("  claude.exe signature: {0}" -f (Get-ExeSigDisplay $claude.Exe))
        $rootHas = (Get-ChildItem 'Cert:\LocalMachine\Root' -ErrorAction SilentlyContinue |
            Where-Object { $_.FriendlyName -eq 'Claude_RTL_SelfSigned' } | Measure-Object).Count -gt 0
        Write-Host ("  rtl cert in Root    : {0}" -f $rootHas)
    }
    $healthy = Test-PatchHealthy $claude
    Write-Host ("  healthy             : {0}" -f $healthy)
    return $healthy
}

# --------------------------------------------------------------------------
# Watcher (scheduled task, re-invokes THIS local script -Auto)
# --------------------------------------------------------------------------
function Write-WatchLog($m) {
    # Lightweight append-only log so the (headless) watcher is debuggable.
    try {
        if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
        if ((Test-Path $script:WatchLog) -and (Get-Item $script:WatchLog).Length -gt 512KB) {
            Move-Item $script:WatchLog "$script:WatchLog.old" -Force -ErrorAction SilentlyContinue
        }
        "$((Get-Date).ToString('o'))  $m" | Out-File -Append -FilePath $script:WatchLog -Encoding UTF8
    } catch {}
}

# Copy src -> dst unless they are the SAME file (which happens when the patcher
# is run from the already-staged copy). Copy-Item onto itself throws under
# ErrorActionPreference=Stop, so guard every copy, not just patch.ps1.
function Copy-IfDifferent([string]$Src, [string]$Dst) {
    if (-not (Test-Path $Src)) { throw "missing source for staging: $Src" }
    $srcFull = (Resolve-Path $Src).Path
    $dstFull = if (Test-Path $Dst) { (Resolve-Path $Dst).Path } else { $Dst }
    if ($srcFull -ieq $dstFull) { return }  # same file: nothing to do
    Copy-Item $Src $Dst -Force
}

# Stage the patcher + injector + payload into a STABLE location so the watcher
# never depends on the temp clone that install.ps1 extracts (Windows cleans TEMP,
# which silently broke the old watcher). Also writes a VBScript launcher that
# starts the -Auto tick with a HIDDEN window from creation (SW_HIDE), which is
# the only reliable way to stop the 5-minute tick from flashing a console window
# -- 'powershell.exe -WindowStyle Hidden' still blinks a window before the style
# applies. Returns the launcher .vbs path.
function Copy-Runtime {
    if (-not (Test-Path $script:PayloadJs)) { throw "payload not built at $script:PayloadJs" }
    $dstWindows = Join-Path $script:AppHome 'windows'
    $dstDist    = Join-Path $script:AppHome 'dist'
    New-Item -ItemType Directory -Force -Path $dstWindows, $dstDist | Out-Null
    $stagedPatch = Join-Path $dstWindows 'patch.ps1'
    Copy-IfDifferent (Join-Path $PSScriptRoot 'patch.ps1') $stagedPatch
    Copy-IfDifferent $script:InjectMjs (Join-Path $dstWindows 'inject.mjs')
    Copy-IfDifferent $script:PayloadJs (Join-Path $dstDist 'payload.js')

    # Hidden launcher: WScript.Shell.Run with intWindowStyle=0 => SW_HIDE at
    # creation (no flash). Child cmd/node calls inherit this hidden console, so a
    # real re-patch is silent too. bWaitOnReturn=False so the task action returns.
    $vbsPath = Join-Path $dstWindows 'run-hidden.vbs'
    $vbsLine = 'CreateObject("WScript.Shell").Run "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File ""' + $stagedPatch + '"" -Auto", 0, False'
    Set-Content -Path $vbsPath -Value $vbsLine -Encoding ASCII
    return $vbsPath
}

# The real interactively-logged-on user, which is who the watcher task must run
# as (MSIX packages are per-user, so Get-AppxPackage only sees Claude in THAT
# user's context). Do NOT use GetCurrent(): when a standard user elevates with a
# separate admin account, GetCurrent() is the admin, and a task registered for
# the admin with LogonType Interactive would never fire in the real session.
function Get-InteractiveUser {
    try {
        $u = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName
        if ($u) { return $u }
    } catch {}
    return [Security.Principal.WindowsIdentity]::GetCurrent().Name
}

function Install-Watcher {
    Write-Step 'Installing auto re-patch watcher...'
    # 1) Stage a durable copy of the runtime + the hidden VBS launcher.
    $vbs = Copy-Runtime
    Write-Ok "Runtime staged at $script:AppHome"

    # 2) Triggers so an update is caught the instant it stages AND as backstops:
    #    - EVENT (primary): AppXDeploymentServer/Operational 658 fires the moment
    #      Windows stages a new version while the app is running ("deferred
    #      registration"); 400 (Add/Register finished) backstops it. The MSIX
    #      stage->activate gap has no OS timeout and can be a few SECONDS, so a
    #      5-min poll is guaranteed to miss the fast path -- this reacts in ~1-2s.
    #    - AtLogOn: covers updates applied while signed out / across reboots.
    #    - 5-minute repetition: self-healing backstop for any missed event.
    $t1 = New-ScheduledTaskTrigger -AtLogOn
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
            -RepetitionInterval (New-TimeSpan -Minutes 5) `
            -RepetitionDuration (New-TimeSpan -Days 3650)

    # New-ScheduledTaskTrigger has no event-trigger option, so build one via CIM.
    # EventID-only XPath is the practical selector (XPath cannot match the rendered
    # "Claude" message text); 658 is rare and the idempotent -Auto tick self-confirms
    # it is Claude, so a spurious fire from another app's update is a harmless no-op.
    $evtTrigger = $null
    try {
        $subXml = '<QueryList><Query Id="0" Path="Microsoft-Windows-AppXDeploymentServer/Operational"><Select Path="Microsoft-Windows-AppXDeploymentServer/Operational">*[System[(EventID=658 or EventID=400)]]</Select></Query></QueryList>'
        $cls = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskEventTrigger' -ErrorAction Stop
        $evtTrigger = New-CimInstance -CimClass $cls -ClientOnly
        $evtTrigger.Enabled = $true
        $evtTrigger.Subscription = $subXml
    } catch { Write-Warn2 "Event trigger unavailable ($(($_.Exception.Message -replace '\s+',' ').Trim())); using logon + 5-min poll only." }
    $triggers = if ($evtTrigger) { @($t1, $t2, $evtTrigger) } else { @($t1, $t2) }

    # Run the hidden VBS launcher (via wscript) instead of powershell directly, so
    # the recurring tick never flashes a console window. wscript has no window and
    # launches PowerShell already hidden (SW_HIDE) -- no blink even for a moment.
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "`"$vbs`""
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
    $principal = New-ScheduledTaskPrincipal -UserId (Get-InteractiveUser) `
        -RunLevel Highest -LogonType Interactive

    Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $triggers `
        -Settings $settings -Principal $principal `
        -Description 'Re-applies Claude RTL automatically after a Claude update.' -Force | Out-Null

    # 3) Kick it once now so a staged update is pre-patched immediately, not in 5 min.
    Start-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    $trigDesc = if ($evtTrigger) { 'on the AppX stage event + at logon + every 5 min' } else { 'at logon + every 5 min' }
    Write-Ok "Watcher '$script:TaskName' installed (silent; fires $trigDesc)."
}

function Uninstall-Watcher {
    $t = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    if ($t) { Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false; Write-Ok 'Watcher removed.' }
    else { Write-Log 'No watcher installed.' }
    Clear-Toast
    if (Test-Path $script:AppHome) { Remove-Item $script:AppHome -Recurse -Force -ErrorAction SilentlyContinue }
}

# Failure memory so a version that CANNOT be patched (offline npx, persistent
# file lock, fuse won't flip, cert dance throws) does not make the 5-minute tick
# kill+relaunch Claude forever. We cap attempts per version and then back off.
$script:FailFile     = Join-Path $script:StateDir 'watch-fail.json'
$script:MaxAttempts  = 3     # kill/relaunch at most this many times per broken version
$script:CooldownHrs  = 6     # after the cap, retry only this often (until version changes)

function Get-Fail {
    if (-not (Test-Path $script:FailFile)) { return $null }
    try { return (Get-Content $script:FailFile -Raw | ConvertFrom-Json) } catch { return $null }
}

# Hours since a Set-Fail stamp. Set-Fail writes UTC round-trip ('o', trailing 'Z'), but a
# bare [datetime] cast CONVERTS that to LOCAL time (Kind=Local) -- subtracting it from a UTC
# 'now' then skews the result by the machine's UTC offset (measured here: -3h, silently
# stretching the 6h cooldown to 9h). RoundtripKind preserves Kind=Utc so both sides are UTC.
function Get-FailAgeHours($Fail) {
    try {
        $t = [datetime]::Parse($Fail.at, [Globalization.CultureInfo]::InvariantCulture,
                               [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        return ((Get-Date).ToUniversalTime() - $t).TotalHours
    } catch { return 999 }
}
function Set-Fail([string]$Version) {
    $prev = Get-Fail
    $count = if ($prev -and $prev.version -eq $Version) { [int]$prev.count + 1 } else { 1 }
    @{ version = $Version; count = $count; at = (Get-Date).ToUniversalTime().ToString('o') } |
        ConvertTo-Json | Set-Content -Path $script:FailFile -Encoding ASCII
}
function Clear-Fail {
    if (Test-Path $script:FailFile) { Remove-Item $script:FailFile -Force -ErrorAction SilentlyContinue }
}

# --------------------------------------------------------------------------
# Post-update notification (the safety net, no desktop icon).
# The PRIMARY path re-applies RTL by pre-patching the STAGED update before it
# activates (see Find-StagedClaudeUpdate + Invoke-AutoPatch) -- silent, no kill,
# no icon, no click. This toast is only the FALLBACK: if we ever miss the staging
# window and Claude ends up running an unpatched version, we tell the user (once
# per version) that RTL will re-apply next time Claude is closed and reopened.
# --------------------------------------------------------------------------
$script:NoWatcherPrompt = $false
$script:ToastFile  = Join-Path $script:StateDir 'toast-version.txt'

function Clear-Toast {
    if (Test-Path $script:ToastFile) { Remove-Item $script:ToastFile -Force -ErrorAction SilentlyContinue }
}

# Best-effort Windows toast. Sent under Claude's own registered AUMID so it reads
# as a Claude notification; falls back to the always-registered PowerShell AUMID
# so it still shows on any box, and never throws if the WinRT stack is missing --
# the Desktop shortcut is the reliable channel, the toast is just the "now" cue.
function Show-RtlToast([string]$Version) {
    try {
        $aumid = $null
        $app = Get-AppxPackage | Where-Object { $_.Name -eq 'Claude' -or $_.Name -like '*AnthropicClaude*' } |
            Select-Object -First 1
        if ($app) {
            try {
                $mf = Get-AppxPackageManifest $app
                $id = @($mf.Package.Applications.Application)[0].Id
                if ($id) { $aumid = "$($app.PackageFamilyName)!$id" }
            } catch {}
        }
        if (-not $aumid) { $aumid = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe' }

        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void][Windows.UI.Notifications.ToastNotification, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $tmpl  = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $texts = $tmpl.GetElementsByTagName('text')
        $texts.Item(0).AppendChild($tmpl.CreateTextNode('Hebrew RTL will re-apply')) | Out-Null
        $texts.Item(1).AppendChild($tmpl.CreateTextNode("Claude v$Version reset the Hebrew RTL patch. It re-applies automatically the next time Claude is fully closed and reopened.")) | Out-Null
        $toast = [Windows.UI.Notifications.ToastNotification]::new($tmpl)
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid).Show($toast)
        Write-WatchLog "toast: notified user RTL missing (v$Version)."
    } catch {
        Write-WatchLog "toast unavailable: $($_.Exception.Message)"
    }
}

# NON-INTERRUPTIVE auto re-patch for the scheduled watcher tick. Cardinal rule
# (matching the mature reference watchers): NEVER force-kill a running Claude.
# Order of preference, best UX first:
#
#   A) A STAGED update is waiting. MSIX "deferred registration" downloads the WHOLE
#      new version to its own WindowsApps\Claude_<newver>\ folder but defers
#      activation until Claude next restarts -- often hours away. We PRE-PATCH that
#      staged folder while the old version keeps running, so when the user applies
#      the update Claude boots straight into an already-RTL build: no kill, no icon,
#      no click, no extra restart. This is the marquee path.
#   B) The ACTIVE version is already patched -> nothing to do. Also prune any stale
#      RTL cert left over from a just-activated pre-patch (converge back to one cert).
#   C) Active is unpatched but Claude is RUNNING it (staging window missed, or the
#      build was wiped): never force-kill. Notify once (no icon) that RTL re-applies
#      on the next close, and wait.
#   D) Active is unpatched and Claude is CLOSED -> quiet in-place re-patch.
function Invoke-AutoPatch {
    $active = Find-ClaudeInstall
    if (-not $active) { Write-WatchLog 'auto: Claude not found'; return }
    $ver = "$($active.Version)"

    # A) Pre-patch a STAGED update before the user activates it (the marquee path).
    $staged = Find-StagedClaudeUpdate $active
    if ($staged) {
        $sver = "$($staged.Version)"
        if (Test-PatchHealthy $staged -Cached) {
            Write-WatchLog "auto: staged update v$sver already pre-patched; waiting for you to apply it."
            return
        }
        # Key on the app.asar only: a running Claude holds it, but a fresh staged
        # folder does NOT (verified). The exe is not a reliable signal (a running
        # claude.exe keeps no conflicting handle). A lock here means activation is
        # genuinely in progress -- handle it as the active version next tick.
        if (Test-AsarLocked $staged.Asar) {
            Write-WatchLog "auto: staged v$sver app.asar is held (activation in progress); will handle it as the active version next tick."
            return
        }
        # Settle guard: never touch a folder MSIX may still be WRITING (mid-download,
        # ~5 min). The staged folder then sits for hours, so losing one 5-min tick is
        # free. Require the asar to have been stable for >2 min before patching.
        try {
            $asarAge = ((Get-Date) - (Get-Item $staged.Asar).LastWriteTime).TotalSeconds
            if ($asarAge -lt 120) { Write-WatchLog "auto: staged v$sver still settling (asar last written $([int]$asarAge)s ago); waiting a tick."; return }
        } catch {}
        $fs = Get-Fail
        if ($fs -and $fs.version -eq $sver -and [int]$fs.count -ge $script:MaxAttempts) {
            $sinceHrs = Get-FailAgeHours $fs
            if ($sinceHrs -lt $script:CooldownHrs) { Write-WatchLog "auto: staged v$sver in back-off; skipping."; return }
        }
        Write-WatchLog "auto: STAGED update v$sver detected (active is v$ver) -> pre-patching it now; the running v$ver stays untouched..."
        try {
            Install-Patch $staged -Staged
            Clear-Fail
            Write-WatchLog "auto: staged pre-patch v$sver OK; RTL is ready for the instant you apply the update."
        } catch {
            if ($_.Exception.Message -like '*another patch is in progress*') { Write-WatchLog 'auto: staged pre-patch deferred (another patch is running).' }
            else { Set-Fail $sver; Write-WatchLog "auto: staged pre-patch v$sver failed: $($_.Exception.Message)" }
        }
        return
    }

    # B) Active fully patched AND healthy? Nothing to do. Converge the cert store back
    #    to ONE cert (a just-activated pre-patch can leave the old version's cert behind).
    if (Test-PatchHealthy $active -Cached) {
        Clear-Fail; Clear-Toast
        try {
            if ((Get-RtlCertCount) -gt 1) {
                $keep = (Get-AuthenticodeSignature $active.Exe).SignerCertificate.Thumbprint
                if ($keep) { Remove-RtlCerts $keep; Write-WatchLog 'auto: pruned stale RTL cert(s) after activation; kept the active signer.' }
            }
        } catch {}
        return
    }

    # B2) HALF-PATCH: the asar marker is present but claude.exe is NOT validly signed
    #     (a prior quiet/staged re-patch failed in Phase 3 and a reopened Claude blocked
    #     the rollback). cowork-svc rejects the unsigned claude.exe, the Cowork VM never
    #     starts, and every VM-hosted scheduled task silently stops. The OLD check saw
    #     the marker and returned "done", so this state was invisible and PERMANENT.
    #     Treat it exactly like "unpatched": never force-kill a running Claude (notify +
    #     heal on next close), but when Claude is closed, re-run the full patch so
    #     claude.exe is re-signed and the cert dance is restored -> Cowork works again.
    if (Test-AsarPatched $active.Asar) {
        if (Test-AsarLocked $active.Asar) {
            $toasted = ''
            if (Test-Path $script:ToastFile) { try { $toasted = (Get-Content $script:ToastFile -Raw).Trim() } catch {} }
            if ($toasted -ne $ver) { Show-RtlToast $ver; Set-Content -Path $script:ToastFile -Value $ver -Encoding ASCII }
            Write-WatchLog "auto: v$ver HALF-PATCHED (asar OK but claude.exe signature invalid -> Cowork VM refused) + Claude running -> notified; re-syncs on next close. No forced restart."
            return
        }
        $fail = Get-Fail
        if ($fail -and $fail.version -eq $ver -and [int]$fail.count -ge $script:MaxAttempts) {
            $sinceHrs = Get-FailAgeHours $fail
            if ($sinceHrs -lt $script:CooldownHrs) { Write-WatchLog "auto: v$ver half-patch repair in back-off; skipping."; return }
        }
        Write-WatchLog "auto: v$ver HALF-PATCHED + Claude closed -> repairing (re-sign claude.exe + restore cert dance)..."
        try {
            Install-Patch $active -NoStop
            Clear-Fail; Clear-Toast
            Write-WatchLog "auto: half-patch repaired (v$ver); claude.exe re-signed, Cowork VM will accept it again."
        } catch {
            if ($_.Exception.Message -like '*another patch is in progress*') { Write-WatchLog 'auto: half-patch repair deferred (another patch operation is running).' }
            else { Set-Fail $ver; Write-WatchLog "auto: half-patch repair failed: $($_.Exception.Message)" }
        }
        return
    }

    # C) Active unpatched but Claude is RUNNING it -> never force-kill. Notify once
    #    (no icon); RTL re-applies quietly the next time Claude is closed (case D).
    if (Test-AsarLocked $active.Asar) {
        $toasted = ''
        if (Test-Path $script:ToastFile) { try { $toasted = (Get-Content $script:ToastFile -Raw).Trim() } catch {} }
        if ($toasted -ne $ver) {
            Show-RtlToast $ver
            Set-Content -Path $script:ToastFile -Value $ver -Encoding ASCII
        }
        Write-WatchLog "auto: v$ver RTL missing + Claude running (staging window missed) -> notified; RTL re-applies on next close. No forced restart."
        return
    }

    # Back-off on a genuinely unpatchable active version.
    $fail = Get-Fail
    if ($fail -and $fail.version -eq $ver -and [int]$fail.count -ge $script:MaxAttempts) {
        $sinceHrs = Get-FailAgeHours $fail
        if ($sinceHrs -lt $script:CooldownHrs) { return }
    }

    # D) Active unpatched AND Claude closed -> quiet in-place re-patch.
    Write-WatchLog "auto: v$ver RTL missing + Claude closed -> quiet re-patch..."
    try {
        Install-Patch $active -NoStop
        Clear-Fail; Clear-Toast
        Write-WatchLog "auto: quiet re-patch OK (v$ver); RTL applies on next Claude launch."
    } catch {
        if ($_.Exception.Message -like '*another patch is in progress*') { Write-WatchLog 'auto: deferred (another patch operation is running).' }
        else { Set-Fail $ver; Write-WatchLog "auto: quiet re-patch failed: $($_.Exception.Message)" }
    }
}

# --------------------------------------------------------------------------
# Install (atomic, rollback on any failure)
# --------------------------------------------------------------------------
function Install-Patch([object]$Claude, [switch]$NoStop, [switch]$Staged) {
    # $Staged: pre-patch a downloaded-but-not-activated update folder (the OLD
    # version keeps running). It behaves like the quiet watcher path -- $quiet
    # gates every "interactive only" branch -- but additionally touches NO running
    # process/service (Stop/Start-ClaudeStack + cert-dance get -Staged) and does
    # NOT purge the running version's cert.
    $quiet = $NoStop -or $Staged
    if (-not $quiet) { Write-Host "`n=== Installing Claude RTL ($($Claude.Model)) ===" -ForegroundColor Cyan }
    if ($Staged) { Write-WatchLog "staged: pre-patching v$($Claude.Version) at $($Claude.AppDir) (old version keeps running)." }
    if (-not (Test-Path $script:PayloadJs)) { throw "payload not built: $script:PayloadJs (run npm run build first)" }
    if (-not (Test-NodeTooling)) { throw 'Node.js is required (asar/fuses).' }

    # Cross-process lock: exactly ONE patch operation at a time. Without this, a
    # scheduled watcher tick and a manual install race -- an interactive install
    # briefly closes Claude, which wakes the watcher, and the two step on each
    # other (one runs Restore-FromBackups/unpatch while the other patches),
    # leaving the asar UNPATCHED even though both report success. The watcher
    # yields immediately; an interactive install waits for the other to finish.
    $mtx = New-Object System.Threading.Mutex($false, 'Global\ClaudeRtlPatchLock')
    $owned = $false
    try { $owned = $mtx.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) {
        if ($quiet) { $mtx.Dispose(); throw 'another patch is in progress; deferring quiet re-patch.' }
        Write-Warn2 'Another patch is already running; waiting for it to finish...'
        try { $owned = $mtx.WaitOne(180000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { $mtx.Dispose(); throw 'timed out waiting for the other patch to finish.' }
    }
    try {
    # Under the lock, another run may have just applied RTL -- do not undo it. Gate on
    # real HEALTH, not the asar marker alone: a half-patch (marker present but claude.exe
    # not validly signed) must fall through and be repaired, not mistaken for "done".
    if ($quiet -and (Test-PatchHealthy $Claude -Cached)) { return }
    # Pause the watcher task so a scheduled tick cannot collide with this install.
    # (Staged runs FROM the watcher, so it must not disable its own task.)
    if (-not $quiet) { Disable-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue | Out-Null }

    Stop-ClaudeStack $Claude -NoStop:$NoStop -Staged:$Staged
    if ($Claude.Model -eq 'MSIX') { if (-not $quiet) { Write-Step 'Taking ownership...' }; Grant-Write $Claude.AppDir }

    Backup-Originals $Claude
    # Always start from clean originals so re-runs patch pristine files.
    Restore-FromBackups $Claude | Out-Null

    $work = Join-Path $env:TEMP 'claude_rtl_extract'
    try {
        Write-Step 'Phase 1: inject payload into app.asar'
        if (Test-Path $work) { Remove-Item $work -Recurse -Force }
        if ((Invoke-Asar @('extract', "`"$($Claude.Asar)`"", "`"$work`"")) -ne 0) { throw 'asar extract failed' }

        $r = & cmd.exe /c "node `"$script:InjectMjs`" `"$work`" `"$script:PayloadJs`" 2>&1"
        Write-Log ($r -join "`n")
        if ($LASTEXITCODE -ne 0) { throw "inject.mjs failed (exit $LASTEXITCODE)" }

        $newAsar = "$($Claude.Asar).new"
        if ((Invoke-Asar @('pack', "`"$work`"", "`"$newAsar`"", '--unpack', '"{**/*.node,**/*.dll}"')) -ne 0) { throw 'asar pack failed' }
        if (-not (Test-FileValid $newAsar 'asar')) { Remove-Item $newAsar -Force -ErrorAction SilentlyContinue; throw 'repacked asar failed integrity check' }
        Move-Item $newAsar $Claude.Asar -Force
        Write-Ok 'app.asar patched.'

        if (-not $quiet) { Write-Step 'Phase 2: disable ASAR-integrity fuse on claude.exe' }
        # Phase 1 (extract/inject/pack) is slow; a claude.exe can respawn and
        # re-lock the binary mid-way. In interactive mode we re-kill THIS install's
        # processes and wait for the handle to release. In QUIET/STAGED mode we
        # NEVER kill: if the app.asar becomes held (the user opened Claude during the
        # patch, or -- for staged -- the update activated) we abort and let the next
        # tick retry. A staged folder's asar is not held, so the patch proceeds.
        $fuseOk = $false
        for ($i = 1; $i -le 8; $i++) {
            if (-not $quiet) {
                Stop-ClaudeProcs $Claude
                try { Wait-FileUnlock $Claude.Exe 10 }
                catch { Write-Warn2 "claude.exe still locked (attempt $i); retrying..."; Start-Sleep -Seconds 2; continue }
            } elseif (Test-AsarLocked $Claude.Asar) {
                throw 'app.asar became held mid-patch (Claude was opened, or the staged update activated); aborting so a partial patch never ships -- will retry when it is next unlocked.'
            }
            if ((Invoke-Fuses @('write', '--app', "`"$($Claude.Exe)`"", 'EnableEmbeddedAsarIntegrityValidation=off')) -eq 0) { $fuseOk = $true; break }
            if (-not $quiet) { Write-Warn2 "fuse write attempt $i failed; retrying..." }
            Start-Sleep -Seconds 2
        }
        if (-not $fuseOk) {
            if ($script:LastFuseOutput) { Write-Err "fuses output: $script:LastFuseOutput" }
            throw 'fuse write failed (claude.exe kept relocking, or @electron/fuses could not flip it)'
        }
        Write-Ok 'ASAR-integrity fuse disabled.'

        if (-not $quiet) { Write-Step 'Phase 3: certificate sync' }
        Invoke-CertDance $Claude -NoStop:$NoStop -Staged:$Staged

        Save-State $Claude
        Start-ClaudeStack $Claude -NoStop:$NoStop -Staged:$Staged
        if (-not $quiet) { Write-Host "`n=== RTL INSTALLED SUCCESSFULLY ===`n" -ForegroundColor Green }
        if ($Staged) { Write-WatchLog "staged: pre-patch of v$($Claude.Version) COMPLETE; RTL will be live the instant Claude restarts into it (no kill, no click)." }

        if (-not $Auto -and -not $quiet -and -not $script:NoWatcherPrompt) {
            $ans = Read-Host 'Enable auto re-patch after Claude updates? (Y/n)'
            if ($ans -ne 'n' -and $ans -ne 'N') { Install-Watcher }
        }
    } catch {
        $reason = $_.Exception.Message
        if (-not $quiet) { Write-Err "Install failed: $reason"; Write-Warn2 'Rolling back to originals...' }
        elseif (-not $Staged) { Write-WatchLog "auto: patch FAILED before completion ($reason); rolling back to pristine." }
        if ($Staged) { Write-WatchLog "staged: pre-patch FAILED ($reason); rolling the staged folder back to pristine so it still launches cleanly." }
        Restore-FromBackups $Claude -Rollback | Out-Null
        # A quiet rollback can itself be blocked: if a reopened Claude re-locked the
        # files, Restore-FromBackups skips the locked target and leaves claude.exe
        # HALF-MODIFIED (fuse flipped, signature broken) -- a persistent half-patch, the
        # exact trap this whole fix removes. The exe is ALREADY broken here, so
        # completing the rollback is strictly safer than leaving it: stop ONLY this
        # install's claude.exe (Stop-ClaudeProcs excludes the Claude Code CLI and other
        # installs) and restore once more, so the live files return to a valid state and
        # the next tick sees a clean slate. Non-staged only: a staged rollback never
        # touches the running (old) version.
        # A quiet rollback can itself be blocked: if a reopened Claude re-locked the files,
        # Restore-FromBackups skips the locked target and the app is left in a stranded
        # state. We deliberately do NOT force-kill the running Claude to finish the job --
        # "never force-close a running Claude" is this watcher's cardinal rule, and doing
        # so would destroy the user's live session to fix a file they are not using yet.
        # It is no longer necessary either: Test-PatchHealthy now recognises BOTH stranded
        # states (unsigned exe, and pristine-exe-over-patched-asar), so the very next quiet
        # tick after Claude is closed repairs it automatically. Record it loudly instead --
        # a silent stranded state is what made the original bug permanent.
        if ($quiet -and -not $Staged -and -not (Test-PatchHealthy $Claude) -and (Test-AsarPatched $Claude.Asar)) {
            Write-WatchLog 'auto: WARNING rollback was blocked (a reopened Claude re-locked the files); the app is left stranded. NOT force-closing Claude -- the next tick after Claude is closed repairs it automatically.'
        }
        if ($Staged) {
            # NEVER purge the RUNNING (old) version's cert -- it is still in use. Keep
            # that thumbprint; purge only our orphaned staged mint (its key IS wiped).
            $keep = ''
            try { $a = Find-ClaudeInstall; if ($a -and (Test-Path $a.Exe)) { $keep = (Get-AuthenticodeSignature $a.Exe).SignerCertificate.Thumbprint } } catch {}
            Remove-RtlCerts $keep
        } else {
            Remove-RtlCerts
        }
        Start-ClaudeStack $Claude -NoStop:$NoStop -Staged:$Staged
        throw "Installation failed and was rolled back. See messages above."
    } finally {
        if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    } finally {
        if (-not $quiet) { Enable-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue | Out-Null }
        try { $mtx.ReleaseMutex() } catch {}
        $mtx.Dispose()
    }
}

function Restore-Patch([object]$Claude) {
    Write-Host "`n=== Restoring Claude to original ===" -ForegroundColor Cyan
    Stop-ClaudeStack $Claude
    if ($Claude.Model -eq 'MSIX') { Grant-Write $Claude.AppDir }
    $ok = Restore-FromBackups $Claude
    Remove-RtlCerts
    Start-ClaudeStack $Claude
    if ($ok) { Write-Ok 'Restore complete.' } else { Write-Warn2 'Nothing restored (no backups?).' }
}

# --------------------------------------------------------------------------
# Menu
# --------------------------------------------------------------------------
function Show-Menu {
    Write-Host "`n=================================================" -ForegroundColor Cyan
    Write-Host "        Claude Desktop RTL - Windows" -ForegroundColor Cyan
    Write-Host "=================================================" -ForegroundColor Cyan
    Write-Host '  1. Install RTL'
    Write-Host '  2. Restore original'
    Write-Host '  3. Status'
    Write-Host '  4. Verify'
    Write-Host '  5. Preflight (read-only)'
    Write-Host '  6. Enable auto re-patch'
    Write-Host '  7. Disable auto re-patch'
    Write-Host '  8. Exit'
    $c = Read-Host "`nChoice"
    switch ($c) {
        '1' {
            Write-Host ''
            Write-Warn2 'Heads up: installing will CLOSE Claude Desktop (and its'
            Write-Warn2 'cowork-svc service) while it patches, then relaunch it.'
            Write-Warn2 'Save anything open in Claude first.'
            $ok = Read-Host 'Do you understand and want to continue? (Y/n)'
            if ($ok -match '^(n|no)$') { Write-Host 'Cancelled.'; Show-Menu; return }
            Invoke-Action -DoInstall
        }
        '2' {
            Write-Host ''
            Write-Warn2 'Restoring will CLOSE Claude Desktop, revert every patched'
            Write-Warn2 'file from backup, and remove the RTL certificate.'
            $ok = Read-Host 'Continue? (Y/n)'
            if ($ok -match '^(n|no)$') { Write-Host 'Cancelled.'; Show-Menu; return }
            Invoke-Action -DoRestore
        }
        '3' { Get-Status; Show-Menu }
        '4' { Test-Verify | Out-Null; Show-Menu }
        '5' { Invoke-Preflight | Out-Null; Show-Menu }
        '6' { Install-Watcher; Show-Menu }
        '7' { Uninstall-Watcher; Show-Menu }
        '8' { return }
        default { Show-Menu }
    }
}

# --------------------------------------------------------------------------
# Dispatch
# --------------------------------------------------------------------------
function Invoke-Action {
    param([switch]$DoInstall, [switch]$DoRestore)
    $claude = Find-ClaudeInstall
    if (-not $claude) { Write-Err 'Claude Desktop not found.'; return }
    # MSIX writes into WindowsApps -> needs admin. Elevate carrying the same intent.
    if ($claude.Model -eq 'MSIX' -and -not (Test-Admin)) {
        $flag = if ($DoInstall) { @('-Install') } else { @('-Restore') }
        Invoke-Elevate -PassArgs $flag
    }
    try {
        if ($DoInstall) { Install-Patch $claude } else { Restore-Patch $claude }
    } catch { Write-Err $_.Exception.Message }
}

if ($CleanCerts) {
    if (-not (Test-Admin)) { Invoke-Elevate -PassArgs @('-CleanCerts') }
    Write-Step 'Purging accumulated Claude RTL certificates...'
    # If Claude is currently patched, KEEP the cert that actually signs claude.exe
    # (removing it would break cowork-svc's verification); purge only the leftovers.
    $keep = ''
    $c = Find-ClaudeInstall
    if ($c -and (Test-Path $c.Exe)) {
        try { $keep = (Get-AuthenticodeSignature $c.Exe).SignerCertificate.Thumbprint } catch {}
    }
    $before = Get-RtlCertCount
    Remove-RtlCerts $keep
    $kept = if ($keep) { ' (kept the active signing cert)' } else { '' }
    Write-Ok "Done. RTL certs: $before -> $(Get-RtlCertCount)$kept."
    return
}
if ($Preflight) { Invoke-Preflight | Out-Null; return }
if ($Status)    { Get-Status; return }
if ($Verify)    { Test-Verify | Out-Null; return }
if ($Unwatch)   { Uninstall-Watcher; return }
if ($Watch)     { Install-Watcher; return }
if ($Auto)      { Invoke-AutoPatch; return }   # headless watcher tick: gated, silent
if ($Repatch) {
    # User clicked the "Restore Hebrew RTL" shortcut after applying a Claude update.
    # This is the ONE place a restart is user-initiated -> full patch (not -NoStop).
    $claude = Find-ClaudeInstall
    if (-not $claude) { Write-Err 'Claude Desktop not found.'; return }
    if ($claude.Model -eq 'MSIX' -and -not (Test-Admin)) { Invoke-Elevate -PassArgs @('-Repatch') }
    $script:NoWatcherPrompt = $true
    Write-Host "`n=== Restoring Hebrew RTL after a Claude update ===`n" -ForegroundColor Cyan
    try { Install-Patch $claude; Install-Watcher } catch { Write-Err $_.Exception.Message }
    return
}
if ($Restore)   { Invoke-Action -DoRestore; return }
if ($Install)   { Invoke-Action -DoInstall; return }

Show-Menu
