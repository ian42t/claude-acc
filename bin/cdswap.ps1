<#
.SYNOPSIS
  cdswap - switch the Claude desktop app between saved accounts.

.DESCRIPTION
  The desktop app keeps its sign-in in two places inside its data folder:
    - Network\Cookies             (claude.ai session cookie)
    - config.json keys            oauth:tokenCache, oauth:tokenCacheV2, lastKnownAccountUuid
  cdswap saves those pieces per profile and puts them back when you switch.
  Nothing else in the data folder is touched. Before every change, the current
  pieces are backed up to %USERPROFILE%\.claude-desktop-swap\backups.

  The saved data is encrypted by Windows for your user account (DPAPI), the
  same as the app's own copy, so it only works for this Windows user.

  IMPORTANT: never use "Log out" in the app to leave a saved account. Logging
  out cancels that session on the server and its saved profile stops working.
  Use "cdswap clear" instead to get to the sign-in screen.

.EXAMPLE
  cdswap save work          # save the account the app is signed in as now
  cdswap clear              # sign-in screen, without logging out
  (sign in with the other account in the app)
  cdswap save personal
  cdswap use work           # switch
  cdswap link personal 1    # also run "cswap switch 1" when using "personal"
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)] [string] $Command = 'help',
    [Parameter(Position = 1)] [string] $Name,
    [Parameter(Position = 2)] [string] $Target,
    [switch] $NoRestart,
    [switch] $Force,
    [switch] $Detach,      # run the command in a process of its own that outlives the app
    [switch] $Json,        # 'groups' and 'list' print JSON (for the /acc menu)
    [int]    $Delay = 0    # seconds to wait before starting (used by -Detach)
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$AuthKeys   = @('oauth:tokenCache', 'oauth:tokenCacheV2', 'lastKnownAccountUuid')
$CookieFiles = @('Cookies', 'Cookies-journal')
$Home_      = if ($env:CDSWAP_HOME) { $env:CDSWAP_HOME } else { Join-Path $env:USERPROFILE '.claude-desktop-swap' }
$ProfilesDir = Join-Path $Home_ 'profiles'
$BackupsDir = Join-Path $Home_ 'backups'
$StateFile  = Join-Path $Home_ 'state.json'
$KeepBackups = 5   # each backup holds a copy of the sign-in, so keep few

# ---------------------------------------------------------------- helpers

Add-Type -AssemblyName System.Web.Extensions
function New-Json {
    $s = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $s.MaxJsonLength = [int]::MaxValue
    $s.RecursionLimit = 1000
    return $s
}
function Read-JsonFile([string] $Path) {
    $text = [IO.File]::ReadAllText($Path)
    return (New-Json).DeserializeObject($text)   # Dictionary<string,object>, keeps key order
}
function Write-JsonFile([string] $Path, $Object) {
    $text = (New-Json).Serialize($Object)
    $tmp = "$Path.cdswap-tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding($false)))
    # check that what we wrote parses back before replacing the real file
    $null = Read-JsonFile $tmp
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-DataDir {
    if ($env:CDSWAP_DATA_DIR) { return $env:CDSWAP_DATA_DIR }
    $base = Join-Path $env:LOCALAPPDATA 'Claude-Data'
    if (Test-Path $base) {
        $c = Get-ChildItem $base -Directory -Filter 'claude_*' |
             Where-Object { Test-Path (Join-Path $_.FullName 'config.json') } |
             Sort-Object { (Get-Item (Join-Path $_.FullName 'config.json')).LastWriteTime } -Descending |
             Select-Object -First 1
        if ($c) { return $c.FullName }
    }
    $roaming = Join-Path $env:APPDATA 'Claude'
    if (Test-Path (Join-Path $roaming 'config.json')) { return $roaming }
    throw "Could not find the Claude desktop data folder."
}

function Get-AppProcesses {
    if ($env:CDSWAP_NO_APP) { return }   # test hook: never touch the real app
    Get-Process -Name 'claude' -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch {}
        $p -and ($p -like '*\WindowsApps\Claude_*' -or $p -like '*\AnthropicClaude\*')
    }
}

function Stop-App {
    $procs = @(Get-AppProcesses)
    if (-not $procs) { return $false }
    Write-Host "Closing the Claude desktop app..."
    $sw = [Diagnostics.Stopwatch]::StartNew()
    foreach ($p in $procs) { try { $null = $p.CloseMainWindow() } catch {} }
    # Closing the window usually only hides the app in the tray, so don't wait long for it.
    $deadline = (Get-Date).AddSeconds(2)
    while ((Get-AppProcesses) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    Get-AppProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-AppProcesses) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        Get-AppProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    $script:AppClosed = $true   # from here on, an error still reopens the app (see the trap)
    if (Get-AppProcesses) { throw "The Claude desktop app is still running. Quit it from the tray icon and try again." }
    Start-Sleep -Milliseconds 300   # let file handles go
    Write-Host ("App closed in {0:N1} s." -f $sw.Elapsed.TotalSeconds)
    return $true
}

function Start-App {
    if ($env:CDSWAP_NO_APP) { Write-Host '(test) would start the app'; return }
    $pkg = Get-AppxPackage -Name 'Claude' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pkg) {
        Start-Process "shell:AppsFolder\$($pkg.PackageFamilyName)!Claude"
    } else {
        $exe = Join-Path $env:LOCALAPPDATA 'AnthropicClaude\claude.exe'
        if (Test-Path $exe) { Start-Process $exe } else { Write-Warning "Could not find the app to start it. Open Claude yourself." ; return }
    }
    Write-Host "Started the Claude desktop app."
}

function Assert-Name([string] $n) {
    if (-not $n) { throw "Give a profile name, e.g. 'cdswap $Command work'." }
    if ($n -notmatch '^[A-Za-z0-9._-]+$') { throw "Profile names may only use letters, digits, '.', '_' and '-'." }
}

function Get-State {
    if (Test-Path $StateFile) { return Read-JsonFile $StateFile }
    return @{ active = $null; links = @{} }
}
function Save-State($s) {
    $null = New-Item -ItemType Directory -Force $Home_
    Write-JsonFile $StateFile $s
}

function Get-AccountUuid($cfg) {
    if ($cfg -and $cfg.ContainsKey('lastKnownAccountUuid')) { return [string]$cfg['lastKnownAccountUuid'] }
    return $null
}

# Copy the app's current sign-in pieces into $Dest.
function Export-Auth([string] $DataDir, [string] $Dest) {
    $null = New-Item -ItemType Directory -Force $Dest
    $cfg = Read-JsonFile (Join-Path $DataDir 'config.json')
    $auth = @{}
    foreach ($k in $AuthKeys) { if ($cfg.ContainsKey($k)) { $auth[$k] = $cfg[$k] } }
    Write-JsonFile (Join-Path $Dest 'auth.json') $auth
    foreach ($f in $CookieFiles) {
        $src = Join-Path $DataDir "Network\$f"
        $dst = Join-Path $Dest $f
        if (Test-Path $src) { Copy-Item -LiteralPath $src -Destination $dst -Force }
        elseif (Test-Path $dst) { Remove-Item -LiteralPath $dst -Force }
    }
    return $auth
}

# Put sign-in pieces from $Src into the app (or remove them when $Src is $null).
function Import-Auth([string] $DataDir, [string] $Src) {
    $cfgPath = Join-Path $DataDir 'config.json'
    $cfg = Read-JsonFile $cfgPath
    foreach ($k in $AuthKeys) { if ($cfg.ContainsKey($k)) { $null = $cfg.Remove($k) } }
    if ($Src) {
        $auth = Read-JsonFile (Join-Path $Src 'auth.json')
        foreach ($k in $auth.Keys) { $cfg[$k] = $auth[$k] }
    }
    Write-JsonFile $cfgPath $cfg

    $net = Join-Path $DataDir 'Network'
    $null = New-Item -ItemType Directory -Force $net
    foreach ($f in $CookieFiles) {
        $dst = Join-Path $net $f
        $from = if ($Src) { Join-Path $Src $f } else { $null }
        if ($from -and (Test-Path $from)) { Copy-Item -LiteralPath $from -Destination $dst -Force }
        elseif (Test-Path $dst) { Remove-Item -LiteralPath $dst -Force }
    }
}

function Backup-Current([string] $DataDir, [string] $Reason) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dir = Join-Path $BackupsDir "$stamp-$Reason"
    $null = Export-Auth $DataDir $dir
    Copy-Item -LiteralPath (Join-Path $DataDir 'config.json') -Destination (Join-Path $dir 'config.full.json') -Force
    Get-ChildItem $BackupsDir -Directory | Sort-Object Name -Descending |
        Select-Object -Skip $KeepBackups | Remove-Item -Recurse -Force
    return $dir
}

function Get-Profiles {
    if (-not (Test-Path $ProfilesDir)) { return @() }
    Get-ChildItem $ProfilesDir -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'auth.json') }
}

function Find-ProfileByUuid([string] $uuid) {
    if (-not $uuid) { return $null }
    foreach ($p in Get-Profiles) {
        $a = Read-JsonFile (Join-Path $p.FullName 'auth.json')
        if ($a.ContainsKey('lastKnownAccountUuid') -and [string]$a['lastKnownAccountUuid'] -eq $uuid) { return $p.Name }
    }
    return $null
}

# Each profile is reached by a shortcut: its own one if set, else its cswap link, else its place in the list.
function Get-ProfileKeys($state) {
    $keys = [ordered]@{}
    $i = 0
    foreach ($p in Get-Profiles) {
        $i++
        $k = [string](Get-Sub (Get-Sub $state 'shortcuts') $p.Name)
        if (-not $k) { $k = [string](Get-Sub (Get-Sub $state 'links') $p.Name) }
        if (-not $k) { $k = [string]$i }
        $keys[$p.Name] = $k
    }
    return $keys
}
function Set-Shortcut($state, [string] $profileName, [string] $key) {
    if ($key -notmatch '^[A-Za-z0-9._-]{1,20}$') { throw "Shortcuts may only use letters, digits, '.', '_' and '-' (up to 20)." }
    $keys = Get-ProfileKeys $state
    foreach ($n in @($keys.Keys)) {
        if ($n -ne $profileName -and $keys[$n] -ieq $key) { throw "'$key' is already the shortcut of '$n'." }
    }
    $sc = New-Dict
    $old = Get-Sub $state 'shortcuts'
    if ($old) { foreach ($k in @($old.Keys)) { if ($k -ne $profileName) { $sc[$k] = $old[$k] } } }
    $sc[$profileName] = $key
    $state['shortcuts'] = $sc
}

function Invoke-CliLink($state, [string] $profileName) {
    $links = $state['links']
    if (-not $links -or -not $links.ContainsKey($profileName)) { return }
    $acct = [string]$links[$profileName]
    if ($env:CDSWAP_NO_APP) { Write-Host "(test) would run: cswap switch $acct"; return }
    if (-not (Get-Command cswap -ErrorAction SilentlyContinue)) { Write-Warning "Linked to cswap account '$acct' but cswap is not on PATH."; return }
    Write-Host "Switching Claude Code CLI too: cswap switch $acct"
    # cswap writes notices (like "a newer version is available") to stderr. Under -Detach the
    # output is redirected, and PowerShell 5.1 would then treat any stderr line as a fatal error.
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        & cswap switch $acct 2>&1 | ForEach-Object { Write-Host "  $_" }
        if ($LASTEXITCODE) { Write-Warning "cswap switch $acct exited with code $LASTEXITCODE." }
    } catch { Write-Warning "cswap switch $acct failed: $($_.Exception.Message)" }
    finally { $ErrorActionPreference = $old }
}

# ---------------------------------------------------------------- sidebar layout
# The Code tab keeps its sidebar groups ("projects"), their sessions, the sections
# and their order per account, in claude_desktop_config.json under
# preferences.epitaxyPrefs, keyed "<account>/<org>". On each switch the layout of
# the account being left is copied to the account being entered, so both look the same.

$LayoutKeys = @('dframe-group-scopes', 'dframe-code-sections')

function Get-ScopeKey($prefs, [string] $acct) {
    if (-not $acct) { return $null }
    $best = $null; $bestLen = -1
    foreach ($k in $LayoutKeys) {
        if (-not $prefs.ContainsKey($k)) { continue }
        foreach ($s in @($prefs[$k].Keys)) {
            if ($s -like "$acct/*") {
                $len = (New-Json).Serialize($prefs[$k][$s]).Length
                if ($len -gt $bestLen) { $best = $s; $bestLen = $len }
            }
        }
    }
    if ($best) { return $best }
    $dir = Join-Path $DataDir "claude-code-sessions\$acct"
    if (Test-Path $dir) {
        $o = Get-ChildItem $dir -Directory | Where-Object { $_.Name -match '^[0-9a-f-]{36}$' } |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($o) { return "$acct/$($o.Name)" }
    }
    return $null
}

function Copy-Deep($x) { (New-Json).DeserializeObject((New-Json).Serialize($x)) }
# (New-Object would wrap it in a PSObject, which the JSON writer cannot serialize)
function New-Dict { return ,([System.Collections.Generic.Dictionary[string,object]]::new()) }
function Get-Sub($dict, [string] $key) {
    if ($null -ne $dict -and $dict.ContainsKey($key)) { return $dict[$key] }
    return $null
}
# Filters a list without the PowerShell pipeline, which wraps items in PSObjects
# that the JSON writer cannot serialize.
function Select-List($list, [scriptblock] $keep) {
    $out = New-Object System.Collections.ArrayList
    foreach ($x in @($list)) { if ($null -ne $x -and (& $keep $x)) { $null = $out.Add($x) } }
    return ,$out.ToArray()
}
function Get-SessionsDir([string] $scope) {
    Join-Path $DataDir ('claude-code-sessions\' + ($scope -replace '/', '\'))
}
function Test-Link([string] $dir) {
    [bool]((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
}

# Undoes the old share-sessions: every linked <account>\<org> sessions folder becomes
# a real folder again, with its own files back from the backup taken when it was linked.
function Remove-SessionLinks {
    $root = Join-Path $DataDir 'claude-code-sessions'
    if (-not (Test-Path $root)) { return }
    foreach ($acct in Get-ChildItem -LiteralPath $root -Directory) {
        foreach ($org in Get-ChildItem -LiteralPath $acct.FullName -Directory -Force) {
            if (-not (Test-Link $org.FullName)) { continue }
            cmd.exe /d /c rmdir "$($org.FullName)"   # removes the link only, never the files it points to
            $bak = Get-ChildItem $BackupsDir -Directory -Filter 'sessions-*' -ErrorAction SilentlyContinue |
                   Sort-Object Name -Descending |
                   ForEach-Object { Join-Path $_.FullName "$($acct.Name)\$($org.Name)" } |
                   Where-Object { Test-Path $_ } | Select-Object -First 1
            if ($bak) { Move-Item -LiteralPath $bak -Destination $org.FullName }
            else { $null = New-Item -ItemType Directory $org.FullName }
            Write-Host "Unlinked the shared sessions folder of $($acct.Name.Substring(0,8)) (the app refuses linked folders)."
        }
    }
}

# Which sidebar groups are shared, and with whom: group name -> profile name, or '*' for every profile.
function Get-Share($state) {
    $share = Get-Sub $state 'share'
    if ($null -eq $share) {
        $share = New-Dict
        foreach ($g in @(Get-Sub $state 'sharedGroups')) { if ($g) { $share[[string]$g] = '*' } }   # older state files
    }
    return ,$share
}
function Get-ShareTarget($share, [string] $group) {
    foreach ($k in @($share.Keys)) { if ($k -ieq $group) { return [string]$share[$k] } }
    return $null
}

# Copies shared sidebar groups, and their sessions, from the account being left to the one being entered.
#  - a group shared with '*' goes to every profile, both ways
#  - a group shared with one profile goes only there, and leaves the other profiles: its session
#    files are moved to ~\.claude-desktop-swap\moved, never deleted
#  - a group that is not shared stays in the account it is in
# A session the entering account deleted (deleted_<id> marker) is never brought back.
function Sync-Accounts([string] $leaveAcct, [string] $enterAcct, [string] $enterName, $state, [string] $backupDir) {
    $share = Get-Share $state
    if (-not $share.Count) { return }   # sharing not set up
    $shared = @($share.Keys)
    $path = Join-Path $DataDir 'claude_desktop_config.json'
    if (-not $leaveAcct -or -not $enterAcct -or $leaveAcct -eq $enterAcct -or -not (Test-Path $path)) { return }
    $cfg = Read-JsonFile $path
    $prefs = Get-Sub (Get-Sub $cfg 'preferences') 'epitaxyPrefs'
    if ($null -eq $prefs) { return }
    $Ls = Get-ScopeKey $prefs $leaveAcct
    $Es = Get-ScopeKey $prefs $enterAcct
    if (-not $Ls -or -not $Es -or $Ls -eq $Es) { return }
    if ($backupDir) { Copy-Item -LiteralPath $path -Destination (Join-Path $backupDir 'claude_desktop_config.json') -Force }

    $GKey = 'dframe-group-scopes'; $CKey = 'dframe-code-sections'
    if (-not $prefs.ContainsKey($GKey)) { $prefs[$GKey] = New-Dict }
    if (-not $prefs.ContainsKey($CKey)) { $prefs[$CKey] = New-Dict }
    $Lg = Get-Sub $prefs[$GKey] $Ls
    if (-not $prefs[$GKey].ContainsKey($Es)) { $prefs[$GKey][$Es] = New-Dict }
    $Eg = $prefs[$GKey][$Es]
    if (-not $Eg.ContainsKey('groups'))      { $Eg['groups'] = @() }
    if (-not $Eg.ContainsKey('assignments')) { $Eg['assignments'] = New-Dict }
    if (-not $Eg.ContainsKey('order'))       { $Eg['order'] = New-Dict }

    # which groups travel
    $lgroups = Select-List (Get-Sub $Lg 'groups') { $true }
    $move = Select-List $lgroups {
        param($g)
        $t = Get-ShareTarget $share ([string]$g['name'])
        $t -eq '*' -or ($t -and $t -ieq $enterName)
    }
    $ids = @($move | ForEach-Object { [string]$_['id'] })

    # group definitions
    $eGroups = New-Object System.Collections.ArrayList
    foreach ($g in @($Eg['groups'])) { if ($g) { $null = $eGroups.Add($g) } }
    foreach ($g in $move) {
        $at = -1
        for ($i = 0; $i -lt $eGroups.Count; $i++) { if ([string]$eGroups[$i]['id'] -eq [string]$g['id']) { $at = $i } }
        if ($at -ge 0) { $eGroups[$at] = Copy-Deep $g } else { $null = $eGroups.Add((Copy-Deep $g)) }
    }
    $Eg['groups'] = $eGroups.ToArray()

    # sessions: which session files travel
    $Lassign = Get-Sub $Lg 'assignments'
    $Ldir = Get-SessionsDir $Ls; $Edir = Get-SessionsDir $Es
    $null = New-Item -ItemType Directory -Force $Edir
    $names = @()
    if ($Lassign) {
        foreach ($k in @($Lassign.Keys)) {
            if ($ids -contains [string]$Lassign[$k] -and $k -like 'code:local_*') { $names += ($k.Substring(5) + '.json') }
        }
    }
    $copiedFiles = 0
    foreach ($n in $names) {
        $src = Join-Path $Ldir $n
        if (-not (Test-Path -LiteralPath $src)) { continue }
        $id = $n -replace '^local_', '' -replace '\.json$', ''
        if (Test-Path -LiteralPath (Join-Path $Edir "deleted_$id")) { continue }   # deleted there: keep it deleted
        $dst = Join-Path $Edir $n
        if (-not (Test-Path -LiteralPath $dst) -or (Get-Item -LiteralPath $dst).LastWriteTime -lt (Get-Item -LiteralPath $src).LastWriteTime) {
            Copy-Item -LiteralPath $src -Destination $dst -Force
            $copiedFiles++
        }
    }

    # which group each session is in, and the order inside each group
    if ($Lassign) {
        foreach ($k in @($Lassign.Keys)) { if ($ids -contains [string]$Lassign[$k]) { $Eg['assignments'][$k] = $Lassign[$k] } }
    }
    $Lorder = Get-Sub $Lg 'order'
    if ($Lorder) { foreach ($id in $ids) { if ($Lorder.ContainsKey($id)) { $Eg['order'][$id] = Copy-Deep $Lorder[$id] } } }

    # the groups' sections in the sidebar
    $Lc = Get-Sub $prefs[$CKey] $Ls
    $lsecs = Select-List (Get-Sub $Lc 'sections') { $true }
    if ($lsecs) {
        if (-not $prefs[$CKey].ContainsKey($Es)) {
            $copy = Copy-Deep $Lc
            $copy['sections'] = Select-List $copy['sections'] { param($s) [string]$s['kind'] -ne 'manual' -or $ids -contains [string]$s['id'] }
            $prefs[$CKey][$Es] = $copy
        } else {
            $Ec = $prefs[$CKey][$Es]
            $esecs = New-Object System.Collections.ArrayList
            foreach ($s in @(Get-Sub $Ec 'sections')) { if ($s) { $null = $esecs.Add($s) } }
            $max = 0; foreach ($s in $esecs) { if ([int]$s['order'] -gt $max) { $max = [int]$s['order'] } }
            foreach ($s in $lsecs) {
                if ([string]$s['kind'] -ne 'manual' -or $ids -notcontains [string]$s['id']) { continue }
                $at = -1
                for ($i = 0; $i -lt $esecs.Count; $i++) { if ([string]$esecs[$i]['id'] -eq [string]$s['id']) { $at = $i } }
                $new = Copy-Deep $s
                if ($at -ge 0) { $new['order'] = $esecs[$at]['order']; $esecs[$at] = $new }
                else { $max++; $new['order'] = $max; $null = $esecs.Add($new) }
            }
            $Ec['sections'] = $esecs.ToArray()
        }
    }

    # a group shared with one profile only lives there: take it out of the account being left
    $onlyIds = @(foreach ($g in $move) { if ((Get-ShareTarget $share ([string]$g['name'])) -ne '*') { [string]$g['id'] } })
    $movedFiles = 0
    if ($onlyIds.Count -and $Lg) {
        $keys = @()
        if ($Lassign) { $keys = @(foreach ($k in @($Lassign.Keys)) { if ($onlyIds -contains [string]$Lassign[$k]) { $k } }) }
        # only if every session file of those groups got to the account entered (or was deleted there)
        $missing = @(foreach ($k in $keys) {
            if ($k -notlike 'code:local_*') { continue }
            $n = $k.Substring(5) + '.json'; $id = $k.Substring(11)
            if ((Test-Path -LiteralPath (Join-Path $Ldir $n)) -and
                -not (Test-Path -LiteralPath (Join-Path $Edir $n)) -and
                -not (Test-Path -LiteralPath (Join-Path $Edir "deleted_$id"))) { $n }
        })
        if ($missing.Count) {
            Write-Warning "Kept the groups in the account left too: $($missing.Count) session file(s) were not copied."
        } else {
            $keep = Join-Path $Home_ ('moved\' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '\' + ($Ls -replace '/', '\'))
            foreach ($k in $keys) {
                $null = $Lassign.Remove($k)
                if ($k -notlike 'code:local_*') { continue }
                $src = Join-Path $Ldir ($k.Substring(5) + '.json')
                if (Test-Path -LiteralPath $src) {
                    $null = New-Item -ItemType Directory -Force $keep
                    Move-Item -LiteralPath $src -Destination $keep -Force
                    $movedFiles++
                }
            }
            $Lg['groups'] = Select-List (Get-Sub $Lg 'groups') { param($g) $onlyIds -notcontains [string]$g['id'] }
            $o = Get-Sub $Lg 'order'
            if ($o) { foreach ($id in $onlyIds) { if ($o.ContainsKey($id)) { $null = $o.Remove($id) } } }
            if ($Lc -and $Lc.ContainsKey('sections')) {
                $Lc['sections'] = Select-List $Lc['sections'] { param($s) $onlyIds -notcontains [string]$s['id'] }
            }
            Write-Host "Took $($onlyIds.Count) group(s) out of the account left ($movedFiles session file(s) kept in $keep)."
        }
    }

    # one time: the old full layout copy left every group in the other accounts; keep only the shared ones there
    $migrated = $false
    $full = [string](Get-Sub $state 'fullProfile')
    if ($full -and -not (Get-Sub $state 'groupsMigrated')) {
        $fullAuth = Join-Path $ProfilesDir "$full\auth.json"
        $fullAcct = if (Test-Path $fullAuth) { [string](Get-Sub (Read-JsonFile $fullAuth) 'lastKnownAccountUuid') } else { $null }
        $fullScope = Get-ScopeKey $prefs $fullAcct
        $notShared = Select-List (Get-Sub (Get-Sub $prefs[$GKey] $fullScope) 'groups') { param($g) $shared -notcontains [string]$g['name'] }
        $fullIds = @(foreach ($g in $notShared) { [string]$g['id'] })
        foreach ($p in Get-Profiles) {
            if ($p.Name -eq $full) { continue }
            $acct = [string](Get-Sub (Read-JsonFile (Join-Path $p.FullName 'auth.json')) 'lastKnownAccountUuid')
            $scope = Get-ScopeKey $prefs $acct
            if (-not $scope -or $scope -eq $fullScope) { continue }
            $sg = Get-Sub $prefs[$GKey] $scope
            if ($sg) {
                $sg['groups'] = Select-List (Get-Sub $sg 'groups') { param($g) $fullIds -notcontains [string]$g['id'] }
                $a = Get-Sub $sg 'assignments'
                if ($a) { foreach ($k in @($a.Keys)) { if ($fullIds -contains [string]$a[$k]) { $null = $a.Remove($k) } } }
                $o = Get-Sub $sg 'order'
                if ($o) { foreach ($k in @($o.Keys)) { if ($fullIds -contains $k) { $null = $o.Remove($k) } } }
            }
            $sc = Get-Sub $prefs[$CKey] $scope
            if ($sc -and $sc.ContainsKey('sections')) {
                $sc['sections'] = Select-List $sc['sections'] { param($s) $fullIds -notcontains [string]$s['id'] }
            }
            Write-Host "Kept only the shared groups ($($shared -join ', ')) in profile '$($p.Name)'."
        }
        $migrated = $true
    }

    Write-JsonFile $path $cfg
    if ($migrated) { $state['groupsMigrated'] = $true }
    Write-Host "Synced into '$enterName': $($ids.Count) shared group(s), $copiedFiles session file(s) copied."
}

# ---------------------------------------------------------------- commands

$script:AppClosed = $false
trap {
    Write-Host "cdswap: $($_.Exception.Message)" -ForegroundColor Red
    # never leave the app closed because something failed after closing it
    if ($script:AppClosed -and -not $NoRestart) {
        try { Start-App } catch { Write-Host "Could not reopen the app: $($_.Exception.Message)" }
    }
    exit 1
}

if ($Detach) {
    # Started from inside the Claude app, a child process would die with the app.
    # A process created through WMI belongs to no job of the app's, so it survives.
    foreach ($v in @($Command, $Name, $Target)) {
        if ($v -and $v -notmatch '^[A-Za-z0-9._-]+$') { throw "Invalid argument '$v'." }
    }
    $null = New-Item -ItemType Directory -Force $Home_
    $log = Join-Path $Home_ 'last-run.log'
    $argText = (@($Command, $Name, $Target) | Where-Object { $_ }) -join ' '
    if ($NoRestart) { $argText += ' -NoRestart' }
    if ($Force)     { $argText += ' -Force' }
    $wait = if ($Delay -gt 0) { $Delay } else { 1 }   # lets /acc print its answer first
    $inner = "& '$PSCommandPath' $argText -Delay $wait *> '$log'"
    $line = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command `"$inner`""
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $line }
    if ($r.ReturnValue -ne 0) { throw "Could not start the background process (WMI code $($r.ReturnValue))." }
    Write-Host "Started in the background: cdswap $argText (log: $log)"
    exit 0
}
if ($Delay -gt 0) {
    Write-Host ("[{0}] cdswap {1} {2} {3}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Command, $Name, $Target)
    Start-Sleep -Seconds $Delay
}

$DataDir = Get-DataDir

switch ($Command.ToLower()) {

    'save' {
        Assert-Name $Name
        $dest = Join-Path $ProfilesDir $Name
        if ((Test-Path $dest) -and -not $Force) {
            Write-Host "Profile '$Name' exists; overwriting it with the current sign-in."
        }
        $cfg = Read-JsonFile (Join-Path $DataDir 'config.json')
        if (-not (Get-AccountUuid $cfg)) { throw "The app does not look signed in right now. Sign in first, then save." }
        $other = Find-ProfileByUuid (Get-AccountUuid $cfg)
        if ($other -and $other -ne $Name -and -not $Force) {
            throw ("The app is signed in to the same account that is saved as '$other', so there is nothing new to save. " +
                   "Run 'cdswap clear' and, when the browser opens to sign in, pick the OTHER Google account " +
                   "(or 'Use another account'), then save again.")
        }
        $state = Get-State
        $isNew = -not (Test-Path (Join-Path $dest 'auth.json'))
        $before = Get-ProfileKeys $state
        if ($Target -and $Target -notmatch '^[A-Za-z0-9._-]{1,20}$') { throw "Shortcuts may only use letters, digits, '.', '_' and '-' (up to 20)." }
        foreach ($n in @($before.Keys)) {
            if ($n -ne $Name -and $Target -and $before[$n] -ieq $Target) { throw "'$Target' is already the shortcut of '$n'." }
        }
        $wasRunning = Stop-App   # cookies are only consistent on disk once the app is closed
        $auth = Export-Auth $DataDir $dest
        $state['active'] = $Name
        if ($isNew) {
            # a new profile shifts the places in the list: keep every other profile's shortcut as it was
            $sc = New-Dict
            $old = Get-Sub $state 'shortcuts'
            if ($old) { foreach ($k in @($old.Keys)) { $sc[$k] = $old[$k] } }
            foreach ($n in @($before.Keys)) { if (-not $sc.ContainsKey($n)) { $sc[$n] = $before[$n] } }
            $key = $Target
            if (-not $key) {
                $used = @($before.Values)
                $i = 1; while ($used -contains [string]$i) { $i++ }
                $key = [string]$i
            }
            $sc[$Name] = $key
            $state['shortcuts'] = $sc
        } elseif ($Target) { Set-Shortcut $state $Name $Target }   # cdswap save <name> <shortcut>
        Save-State $state
        Write-Host "Saved the current sign-in as '$Name'."
        if ($wasRunning -and -not $NoRestart) { Start-App }
    }

    'use' {
        Assert-Name $Name
        $src = Join-Path $ProfilesDir $Name
        if (-not (Test-Path (Join-Path $src 'auth.json'))) { throw "No profile named '$Name'. See 'cdswap list'." }
        $state = Get-State
        $null = Stop-App
        $cur = Get-AccountUuid (Read-JsonFile (Join-Path $DataDir 'config.json'))
        # keep the profile we are leaving up to date (cookies get refreshed over time)
        $leaving = Find-ProfileByUuid $cur
        if ($leaving -and $leaving -ne $Name) {
            $null = Export-Auth $DataDir (Join-Path $ProfilesDir $leaving)
            Write-Host "Updated saved profile '$leaving'."
        } elseif ($cur -and -not $leaving) {
            Write-Warning "The current account is not saved as a profile. It is kept in the backup only."
        }
        $b = Backup-Current $DataDir "before-use-$Name"
        $toAuth = Read-JsonFile (Join-Path $src 'auth.json')
        $toUuid = if ($toAuth.ContainsKey('lastKnownAccountUuid')) { [string]$toAuth['lastKnownAccountUuid'] } else { $null }
        try { Remove-SessionLinks } catch { Write-Warning "Could not undo the linked sessions folder: $($_.Exception.Message)" }
        try { Sync-Accounts $cur $toUuid $Name $state $b }
        catch { Write-Warning "Could not sync sessions and groups: $($_.Exception.Message)" }
        Import-Auth $DataDir $src
        $state['active'] = $Name; Save-State $state
        Write-Host "Switched the desktop app to '$Name'. (Backup: $b)"
        Invoke-CliLink $state $Name
        if (-not $NoRestart) { Start-App }
    }

    'clear' {
        $state = Get-State
        $null = Stop-App
        $cur = Get-AccountUuid (Read-JsonFile (Join-Path $DataDir 'config.json'))
        $leaving = Find-ProfileByUuid $cur
        if ($leaving) {
            $null = Export-Auth $DataDir (Join-Path $ProfilesDir $leaving)
            Write-Host "Updated saved profile '$leaving'."
        } elseif ($cur -and -not $Force) {
            throw "The current account is not saved. Run 'cdswap save <name>' first, or add -Force to clear it anyway (it stays in the backup)."
        }
        $b = Backup-Current $DataDir 'before-clear'
        Import-Auth $DataDir $null
        $state['active'] = $null; Save-State $state
        Write-Host "Cleared the sign-in without logging out. (Backup: $b)"
        Write-Host "Sign in with the other account in the app, then run: cdswap save <name>"
        if (-not $NoRestart) { Start-App }
    }

    'list' {
        $cur = Get-AccountUuid (Read-JsonFile (Join-Path $DataDir 'config.json'))
        $state = Get-State
        $profiles = @(Get-Profiles)
        if ($Json) {
            $keys = Get-ProfileKeys $state
            $items = New-Object System.Collections.ArrayList
            foreach ($p in $profiles) {
                $a = Read-JsonFile (Join-Path $p.FullName 'auth.json')
                $null = $items.Add(@{ name = $p.Name; key = $keys[$p.Name]; active = ([bool]$cur -and [string](Get-Sub $a 'lastKnownAccountUuid') -eq $cur) })
            }
            $out = @{ signedIn = [bool]$cur; current = (Find-ProfileByUuid $cur); profiles = $items.ToArray() }
            Write-Output ([regex]::Replace((New-Json).Serialize($out), '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value }))
            break
        }
        if (-not $profiles) { Write-Host "No saved profiles. Run 'cdswap save <name>' while signed in." ; break }
        foreach ($p in $profiles) {
            $a = Read-JsonFile (Join-Path $p.FullName 'auth.json')
            $uuid = if ($a.ContainsKey('lastKnownAccountUuid')) { [string]$a['lastKnownAccountUuid'] } else { '' }
            $mark = if ($uuid -and $uuid -eq $cur) { '*' } else { ' ' }
            $link = if ($state['links'] -and $state['links'].ContainsKey($p.Name)) { "  -> cswap $($state['links'][$p.Name])" } else { '' }
            $saved = (Get-Item (Join-Path $p.FullName 'auth.json')).LastWriteTime.ToString('yyyy-MM-dd HH:mm')
            Write-Host (" {0} {1,-16} saved {2}{3}" -f $mark, $p.Name, $saved, $link)
        }
        Write-Host "(* = signed in now)"
    }

    'status' {
        $cur = Get-AccountUuid (Read-JsonFile (Join-Path $DataDir 'config.json'))
        $running = [bool](Get-AppProcesses)
        $p = Find-ProfileByUuid $cur
        Write-Host "Data folder : $DataDir"
        Write-Host "App running : $running"
        if (-not $cur)   { Write-Host "Signed in   : no" }
        elseif ($p)      { Write-Host "Signed in   : profile '$p'" }
        else             { Write-Host "Signed in   : an account that is not saved yet (run 'cdswap save <name>')" }
    }

    'link' {
        Assert-Name $Name
        if (-not (Test-Path (Join-Path $ProfilesDir $Name))) { throw "No profile named '$Name'." }
        $state = Get-State
        if (-not $state['links']) { $state['links'] = @{} }
        if ($Target) { $state['links'][$Name] = $Target; Write-Host "'cdswap use $Name' will also run 'cswap switch $Target'." }
        else { $null = $state['links'].Remove($Name); Write-Host "Removed the cswap link for '$Name'." }
        Save-State $state
    }

    'shortcut' {
        # cdswap shortcut <name> <key>   -> 'cdswap use <key>' and '/acc <key>' switch to <name>
        # cdswap shortcut <name>         -> back to the default (cswap link, or place in the list)
        Assert-Name $Name
        if (-not (Test-Path (Join-Path $ProfilesDir "$Name\auth.json"))) { throw "No profile named '$Name'." }
        $state = Get-State
        if ($Target) { Set-Shortcut $state $Name $Target }
        else {
            $sc = Get-Sub $state 'shortcuts'
            if ($sc -and $sc.ContainsKey($Name)) { $null = $sc.Remove($Name) }
        }
        Save-State $state
        Write-Host ("'{0}' now has the shortcut '{1}'." -f $Name, (Get-ProfileKeys $state)[$Name])
    }

    'remove' {
        Assert-Name $Name
        $dir = Join-Path $ProfilesDir $Name
        if (-not (Test-Path $dir)) { throw "No profile named '$Name'." }
        Remove-Item -LiteralPath $dir -Recurse -Force
        $state = Get-State
        if ($state['links'] -and $state['links'].ContainsKey($Name)) { $null = $state['links'].Remove($Name) }
        if ($state['active'] -eq $Name) { $state['active'] = $null }
        Save-State $state
        Write-Host "Removed profile '$Name'. (The app's current sign-in was not changed.)"
    }

    'restore' {
        # put back a backup: cdswap restore            -> lists backups
        #                    cdswap restore <folder>   -> restores that one
        if (-not $Name) {
            if (Test-Path $BackupsDir) { Get-ChildItem $BackupsDir -Directory | Sort-Object Name -Descending | ForEach-Object { Write-Host "  $($_.Name)" } }
            Write-Host "Run: cdswap restore <name>"
            break
        }
        $src = Join-Path $BackupsDir $Name
        if (-not (Test-Path (Join-Path $src 'auth.json'))) { throw "No backup named '$Name'." }
        $null = Stop-App
        $null = Backup-Current $DataDir 'before-restore'
        Import-Auth $DataDir $src
        Write-Host "Restored sign-in from backup '$Name'."
        if (-not $NoRestart) { Start-App }
    }

    'apply' {
        # Applies the sharing settings to the account the app is in now, without switching:
        # brings in what the other profiles share with it, then reopens the app.
        $state = Get-State
        if (-not (Get-Share $state).Count) { throw "No group is shared. Run 'cdswap share-group <group> [profile]' first." }
        $cur = Get-AccountUuid (Read-JsonFile (Join-Path $DataDir 'config.json'))
        $curName = Find-ProfileByUuid $cur
        if (-not $curName) { throw "The app is not signed in to a saved profile." }
        $wasRunning = Stop-App
        $b = Backup-Current $DataDir 'before-apply'
        try { Remove-SessionLinks } catch { Write-Warning "Could not undo the linked sessions folder: $($_.Exception.Message)" }
        foreach ($p in Get-Profiles) {
            if ($p.Name -eq $curName) { continue }
            $other = [string](Get-Sub (Read-JsonFile (Join-Path $p.FullName 'auth.json')) 'lastKnownAccountUuid')
            try { Sync-Accounts $other $cur $curName $state $b }
            catch { Write-Warning "Could not sync from '$($p.Name)': $($_.Exception.Message)" }
        }
        Save-State $state
        Write-Host "Applied the sharing settings to '$curName'."
        if ($wasRunning -and -not $NoRestart) { Start-App }
    }

    'unshare-sessions' {
        $wasRunning = Stop-App
        Remove-SessionLinks
        if ($wasRunning -and -not $NoRestart) { Start-App }
    }

    'groups' {
        $share = Get-Share (Get-State)
        if ($Json) {
            $cfgPath = Join-Path $DataDir 'claude_desktop_config.json'
            $cur = Get-AccountUuid (Read-JsonFile (Join-Path $DataDir 'config.json'))
            $names = New-Object System.Collections.ArrayList
            if ($cur -and (Test-Path $cfgPath)) {
                $prefs = Get-Sub (Get-Sub (Read-JsonFile $cfgPath) 'preferences') 'epitaxyPrefs'
                $scope = Get-ScopeKey $prefs $cur
                foreach ($g in @(Get-Sub (Get-Sub (Get-Sub $prefs 'dframe-group-scopes') $scope) 'groups')) {
                    if ($g -and -not $names.Contains([string]$g['name'])) { $null = $names.Add([string]$g['name']) }
                }
            }
            $out = @{ profile = (Find-ProfileByUuid $cur); groups = $names.ToArray(); share = $share }
            # ASCII only, so names with accents survive the console's code page
            $text = [regex]::Replace((New-Json).Serialize($out), '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
            Write-Output $text
            break
        }
        if (-not $share.Count) { Write-Host "No group is shared. Each account keeps its own sidebar." }
        foreach ($k in @($share.Keys)) {
            $t = [string]$share[$k]
            Write-Host ("  {0,-20} {1}" -f $k, $(if ($t -eq '*') { 'all accounts (both ways)' } else { "only '$t' (moves there)" }))
        }
        $cfgPath = Join-Path $DataDir 'claude_desktop_config.json'
        $cur = Get-AccountUuid (Read-JsonFile (Join-Path $DataDir 'config.json'))
        if ($cur -and (Test-Path $cfgPath)) {
            $prefs = Get-Sub (Get-Sub (Read-JsonFile $cfgPath) 'preferences') 'epitaxyPrefs'
            $scope = Get-ScopeKey $prefs $cur
            $names = @(@(Get-Sub (Get-Sub (Get-Sub $prefs 'dframe-group-scopes') $scope) 'groups') | Where-Object { $_ } | ForEach-Object { [string]$_['name'] })
            Write-Host ("Groups in the current account: {0}" -f $(if ($names) { $names -join ', ' } else { '(none)' }))
        }
        Write-Host "Changes apply on the next 'cdswap use' or 'cdswap apply'."
    }

    { $_ -in 'share-group', 'unshare-group' } {
        if (-not $Name) { throw "Give a group name, e.g. 'cdswap $Command my-group'." }
        if ($Name -notmatch '^[A-Za-z0-9._-]+$') { throw "Group names may only use letters, digits, '.', '_' and '-'." }
        $to = if ($Target) { $Target } else { '*' }
        if ($to -ne '*' -and -not (Test-Path (Join-Path $ProfilesDir "$to\auth.json"))) { throw "No profile named '$to'." }
        $state = Get-State
        $old = Get-Share $state
        $share = New-Dict
        foreach ($k in @($old.Keys)) { if ($k -ine $Name) { $share[$k] = $old[$k] } }
        if ($Command -eq 'share-group') { $share[$Name] = $to }
        $state['share'] = $share
        if ($state.ContainsKey('sharedGroups')) { $null = $state.Remove('sharedGroups') }
        Save-State $state
        if ($Command -eq 'share-group') {
            if ($to -eq '*') { Write-Host "'$Name' is shared with every account, both ways." }
            else { Write-Host "'$Name' goes only to '$to', and leaves the other accounts (their copies are kept in ~\.claude-desktop-swap\moved)." }
        } else { Write-Host "'$Name' is no longer shared. Each account keeps what it has." }
    }

    'install' {
        $bin = Join-Path $env:USERPROFILE '.local\bin'
        $null = New-Item -ItemType Directory -Force $bin
        $dst = Join-Path $bin 'cdswap.ps1'
        if ($PSCommandPath -ne $dst) { Copy-Item -LiteralPath $PSCommandPath -Destination $dst -Force }
        $cmd = "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0cdswap.ps1`" %*`r`n"
        [IO.File]::WriteAllText((Join-Path $bin 'cdswap.cmd'), $cmd, (New-Object Text.ASCIIEncoding))
        Write-Host "Installed to $bin (cdswap.ps1 + cdswap.cmd)."
        $onPath = ($env:Path -split ';') | Where-Object { $_.TrimEnd('\') -ieq $bin }
        if (-not $onPath) { Write-Warning "$bin is not on PATH in this shell. Add it, or run '$dst' directly." }
    }

    default {
        Write-Host @"
cdswap - switch the Claude desktop app between accounts

  cdswap status                 which account the app is signed in as
  cdswap list                   saved profiles (* = signed in now)
  cdswap save <name>            save the current sign-in as <name>
  cdswap clear                  go to the sign-in screen WITHOUT logging out
  cdswap use <name>             switch the app to <name> (closes and reopens it)
  cdswap save <name> <key>      save it and give it a shortcut for /acc
  cdswap shortcut <name> [key]  set (or reset) the shortcut /acc uses for <name>
  cdswap link <name> <acct>     also run 'cswap switch <acct>' on 'use <name>'
  cdswap link <name>            remove that link
  cdswap remove <name>          delete a saved profile
  cdswap restore [backup]       list backups / put one back
  cdswap share-group <group>    share this sidebar group (and its sessions) with every account
  cdswap share-group <group> <name>
                                this group goes only to <name> and leaves the other accounts
  cdswap unshare-group <group>  stop sharing that group
  cdswap groups                 show what is shared
  cdswap apply                  apply the sharing to the current account now (reopens the app)
  cdswap unshare-sessions       undo the old linked sessions folder
  cdswap install                copy to ~\.local\bin with a cdswap.cmd shim

Options: -NoRestart (don't reopen the app), -Force,
         -Detach (run in a background process that survives the app closing)

First-time setup:
  1. cdswap save work           (while signed in as your first account)
  2. cdswap clear               (never use the app's Log out for saved accounts)
  3. sign in with the other account in the app
  4. cdswap save personal
Then: cdswap use work / cdswap use personal

Switching closes the app, which ends any running Code sessions in it.
Run it from a normal terminal, not from inside the app.
"@
    }
}
