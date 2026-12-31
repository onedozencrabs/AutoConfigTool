# AutoConfigTool.ps1
# Self-contained GUI Task Launcher with live system-state scanning.
#
# HOW TO ADD A TASK:
#   1. Add Scan_{id}, Apply_{id}, and Revert_{id} functions below.
#   2. Add an entry to Get-TaskList (optional=$true leaves it out of
#      "Check Recommended"). AutoConfigTool.ini next to the script can make
#      any task recommended, optional or disabled; see TASK DEFAULTS CONFIG FILE.
#
# NO POLICY KEYS (rule kept since the bug fix below):
#   Tasks must change settings the same way the user could in Settings or
#   the app itself. Writing Group Policy / MDM values (anything under
#   SOFTWARE\Policies, or HKCU\...\CurrentVersion\Policies\Explorer) makes
#   Windows show "Some of these settings are managed by your organization".
#   Browser policies (uBlock, background mode, notifications) are the one
#   deliberate exception.
#
# BUG FIX -- "managed by your organization" (December 2026):
#   Earlier versions of this tool wrote Windows policy values for Telemetry,
#   Widgets, Cross-Device Resume (taskbar search) and Notepad. Those tasks
#   now use normal settings, and the LEGACY POLICY CLEANUP section removes
#   the old values on every launch so machines set up with an older version
#   get corrected just by running this one. KEEP THAT SECTION and its list
#   even if a related task is later changed, renamed or deleted: the cleanup
#   is for machines that ran old versions, not for the current tasks. If a
#   task ever stops writing some other value, add the old value to that list
#   too instead of just deleting the code that wrote it.
#
# CHECKBOX MEANING (set automatically by startup scan):
#   Checked   = setting IS currently active / software IS installed
#   Unchecked = setting is NOT active / software NOT installed
#
# APPLY CHANGES compares checkbox to last scan:
#   Unchecked -> user checks   -> Apply_{id}   (enable / install)
#   Checked   -> user unchecks -> Revert_{id}  (disable / uninstall)
#                                 (Install tab uninstalls ask first: Yes/No/Cancel)
#   No delta                   -> skip
#   REMOVE TAB is different: checked = "remove this app". Scan only shows
#   whether each app is found; checked + found -> uninstall (asks first).
#   See the APP REMOVAL section.
#
# SCAN  : return "applied" | "not-applied" | "error"
# APPLY / REVERT : Write-Host for output, return "success" | "error"
#
# ELEVATION MODEL:
#   The whole script relaunches itself elevated (UAC) on startup. This is
#   required for HKLM writes and for winget to install machine-wide software.
#   HOWEVER, when the process is elevated, "HKCU:" no longer reliably means
#   "the interactive user's hive" -- it means the hive of whatever token the
#   elevated process is running under, which can differ from the logged-in
#   user's shell depending on how the tool was launched (scheduled task,
#   RMM/deployment tool, "Run as different user", etc). So every HKCU: read
#   and write is transparently routed through a de-elevated helper process
#   that runs as the actual interactive user (same trick already used for
#   winget's de-elevated fallback below). See Get-RegValue / Set-RegValue /
#   Remove-RegValue.
#
# COMMAND LINE:
#   With switches (AutoConfigTool.ps1 /Install:All, /AllTabs, /? for help)
#   the tool runs the picked tabs without opening the window, printing to the
#   console and the log. See the COMMAND LINE (SILENT) MODE section.
#
# UPDATES:
#   On launch (and from the Check for Updates button) the tool compares itself
#   with AutoConfigTool.ps1 on the main branch of the public GitHub repo and
#   offers to replace itself and restart. See the SELF-UPDATE section. Anything
#   merged to main reaches every PC the next time the tool is opened.

# ── Self-elevation ─────────────────────────────────────────────────────────────
# Relaunch as administrator if not already elevated. Required so that:
#   - HKLM: registry tasks succeed
#   - winget can install/uninstall machine-wide software
# User-scope (HKCU:) tasks are then run de-elevated as the interactive user
# (see Get-RegValue/Set-RegValue/Remove-RegValue) so they still land in the
# correct hive.
$Script:CurrentPrincipal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
$Script:IsElevated = $Script:CurrentPrincipal.IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $Script:IsElevated) {
    $scriptPath = $PSCommandPath
    if (-not $scriptPath) { $scriptPath = $MyInvocation.MyCommand.Definition }

    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$scriptPath`"")
    # Command line mode: keep the new window open so its output can be read
    if ($args -and $args.Count -gt 0) { $argList = @("-NoExit") + $argList }
    if ($args -and $args.Count -gt 0) { $argList += $args }

    $psi = @{
        FilePath     = "powershell.exe"
        ArgumentList = $argList
        Verb         = "RunAs"
        WorkingDirectory = (Split-Path -Parent $scriptPath)
    }
    try {
        Start-Process @psi -ErrorAction Stop
    } catch {
        # User cancelled the UAC prompt, or elevation otherwise failed.
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            "AutoConfigTool needs to run as Administrator (for HKLM changes and " +
            "software installs via winget). Elevation was cancelled or failed.`n`n" +
            "$($_.Exception.Message)",
            "Administrator Required", "OK", "Error") | Out-Null
    }
    exit
}

# ── Interactive-user context (for de-elevated HKCU access) ────────────────────
# Captures who is actually logged into the console session so HKCU: reads and
# writes always target that user's hive, regardless of which account the
# elevated process token belongs to.
function Get-InteractiveUserName {
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        if ($cs.UserName) { return ($cs.UserName -split "\\")[-1] }
    } catch {}
    try {
        # Fallback: explorer.exe always runs as the interactive user
        $procOwner = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop |
                     Select-Object -First 1
        if ($procOwner) {
            $ownerInfo = Invoke-CimMethod -InputObject $procOwner -MethodName GetOwner
            if ($ownerInfo.User) { return $ownerInfo.User }
        }
    } catch {}
    return $env:USERNAME
}
$Script:InteractiveUser = Get-InteractiveUserName

# ── DPI awareness ─────────────────────────────────────────────────────────────
Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
public class DpiHelper {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
"@
[DpiHelper]::SetProcessDPIAware() | Out-Null

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

# =============================================================================
# HELPERS
# =============================================================================
function Test-IsHkcuPath {
    param([string]$Path)
    return $Path -match '^HKCU:'
}

# =============================================================================
# HKCU BATCHING (one de-elevated process per Scan / per Apply-Revert pass)
# =============================================================================
# No background agent, nothing persists between clicks or between app runs.
# Instead, every HKCU:-targeting Get-RegValue/Set-RegValue/Remove-RegValue
# call made during a batch window is queued in memory. At the end of the
# window, ALL of them are combined into a single PowerShell script and
# executed ONCE via a single one-shot Scheduled Task running as the
# interactive user, and the task is deleted immediately afterward. This
# collapses "one flash per HKCU read/write" (dozens per scan) down to at
# most one flash per Scan click and one flash per Apply/Revert click.
#
# HOW IT WORKS (no changes needed to individual Scan_*/Apply_*/Revert_*
# functions):
#   1. Start-HkcuBatch turns on "recording" mode.
#   2. Task functions run as normal (a first, throwaway pass) and call
#      Get-RegValue/Set-RegValue/Remove-RegValue on HKCU: paths. In
#      recording mode these do NOT spawn anything -- they just log the
#      requested operation to a queue and return a placeholder (reads
#      return $null, writes return $true).
#   3. Stop-HkcuBatch takes everything queued, builds one script, runs it
#      once de-elevated, and stores every result in a lookup table.
#   4. The SAME task functions are re-run for real (Invoke-Scan and
#      Invoke-Change already run once per task in a loop, so we just run
#      that loop twice: once to record, once to execute for real). On the
#      second pass, Get-RegValue/Set-RegValue/Remove-RegValue serve/apply
#      from the resolved lookup table instead of touching the queue again.
#
# Apply/Revert use a second, simpler mode ("write-defer"): reads still
# execute immediately (some Apply_*/Revert_* functions read one HKCU value
# to decide how to set a different one, so reads can't be deferred), but
# writes/removes are queued and flushed as a single batch after the whole
# Apply/Revert loop finishes. This is safe because no task function in this
# script reads back a value it just wrote within the same call.
$Script:HkcuBatchMode    = "off"      # off | scan-record | scan-resolved | write-defer
$Script:HkcuBatchQueue   = @()        # list of request descriptors (recording phase)
$Script:HkcuBatchResults = @{}        # requestKey -> result string (resolved phase)
$Script:HkcuCurrentTaskId = $null     # which task's Apply_/Revert_ is currently running (write-defer mode)

function New-HkcuRequestKey {
    param([string]$Op, [string]$Path, [string]$Name, [string]$Value, [string]$Type)
    # Stable key so the same logical request made on both passes matches up.
    return "$Op|$Path|$Name|$Value|$Type"
}

# Starts the two-pass scan batch (used by Invoke-ScanAll).
function Start-HkcuBatch {
    $Script:HkcuBatchMode    = "scan-record"
    $Script:HkcuBatchQueue   = @()
    $Script:HkcuBatchResults = @{}
}

# Starts the write-deferred batch (used by the Apply button). Reads execute
# immediately; only writes/removes are queued for a single flush later.
function Start-HkcuWriteDefer {
    $Script:HkcuBatchMode    = "write-defer"
    $Script:HkcuBatchQueue   = @()
    $Script:HkcuBatchResults = @{}
}

# Runs every queued HKCU operation in ONE de-elevated process, then switches
# scan mode to "scan-resolved" so the second (real) scan pass reads answers
# from memory. In write-defer mode this just flushes the queued writes.
function Stop-HkcuBatch {
    param(
        [System.Windows.Forms.RichTextBox]$OutputBox = $null,
        [System.Windows.Forms.Label]$StatusLabel     = $null,
        [string]$ProgressVerb = "Reading"
    )
    $wasWriteDefer = ($Script:HkcuBatchMode -eq "write-defer")

    if ($Script:HkcuBatchQueue.Count -eq 0) {
        if (-not $wasWriteDefer) { $Script:HkcuBatchMode = "scan-resolved" }
        return
    }

    $lines = @()
    foreach ($req in $Script:HkcuBatchQueue) {
        $key     = $req.Key
        $keyEsc  = $key -replace "'", "''"
        $pathEsc = $req.Path -replace "'", "''"
        $nameEsc = $req.Name -replace "'", "''"

        switch ($req.Op) {
            "GET" {
                $lines += @"
try {
    `$v = Get-ItemPropertyValue -Path '$pathEsc' -Name '$nameEsc' -ErrorAction Stop
    Write-Output "KEY:$keyEsc|||VALUE:`$v"
} catch {
    Write-Output "KEY:$keyEsc|||NULL"
}
"@
            }
            "SET" {
                $valEsc  = "$($req.Value)" -replace "'", "''"
                $typeEsc = $req.Type -replace "'", "''"
                $lines += @"
try {
    if (-not (Test-Path '$pathEsc')) { New-Item -Path '$pathEsc' -Force | Out-Null }
    Set-ItemProperty -Path '$pathEsc' -Name '$nameEsc' -Value '$valEsc' -Type '$typeEsc' -Force -ErrorAction Stop
    Write-Output "KEY:$keyEsc|||OK"
} catch {
    Write-Output "KEY:$keyEsc|||FAIL: `$(`$_.Exception.Message)"
}
"@
            }
            "REMOVE" {
                $lines += @"
try {
    if (Test-Path '$pathEsc') { Remove-ItemProperty -Path '$pathEsc' -Name '$nameEsc' -Force -ErrorAction SilentlyContinue }
    Write-Output "KEY:$keyEsc|||OK"
} catch {
    Write-Output "KEY:$keyEsc|||FAIL: `$(`$_.Exception.Message)"
}
"@
            }
        }
    }

    $combinedSnippet = $lines -join "`r`n"
    $opCount = $Script:HkcuBatchQueue.Count

    if ($StatusLabel) {
        $StatusLabel.Text      = "$ProgressVerb $opCount user-scope setting(s)..."
        $StatusLabel.ForeColor = $clrWarn
        [System.Windows.Forms.Application]::DoEvents()
    }
    if ($OutputBox) {
        $OutputBox.SelectionColor = $clrSubtext
        $OutputBox.AppendText("$ProgressVerb $opCount user-scope (HKCU) setting(s) as the signed-in user, this can take a few seconds...`r`n")
        [System.Windows.Forms.Application]::DoEvents()
    }

    $onTick = {
        param($elapsed)
        if ($StatusLabel) {
            $StatusLabel.Text = "$ProgressVerb $opCount user-scope setting(s)... ($elapsed`s, still working)"
        }
        [System.Windows.Forms.Application]::DoEvents()
    }.GetNewClosure()

    $raw = Invoke-AsInteractiveUserOneShot -Snippet $combinedSnippet -TimeoutSeconds 60 -OnTick $onTick

    if ($OutputBox) {
        $OutputBox.SelectionColor = if ($null -eq $raw) { $clrDanger } else { $clrSubtext }
        $OutputBox.AppendText($(if ($null -eq $raw) { "User-scope settings step failed or timed out.`r`n" } else { "User-scope settings applied.`r`n" }))
        $OutputBox.SelectionColor = $clrText
        [System.Windows.Forms.Application]::DoEvents()
    }

    $Script:HkcuBatchResults = @{}
    if ($null -ne $raw) {
        foreach ($line in ($raw -split "`r?`n")) {
            if ($line -notmatch '^KEY:(.*?)\|\|\|(.*)$') { continue }
            $Script:HkcuBatchResults[$Matches[1]] = $Matches[2]
        }
        foreach ($req in $Script:HkcuBatchQueue) {
            if ($req.Op -eq "GET") { continue }
            if (-not $Script:HkcuBatchResults.ContainsKey($req.Key)) { continue }
            $r = $Script:HkcuBatchResults[$req.Key]
            if ($r -match '^OK') { continue }
            $msg = "HKCU $($req.Op) failed: $($req.Path)\$($req.Name) : $r"
            if ($OutputBox) {
                $OutputBox.SelectionColor = $clrDanger
                $OutputBox.AppendText("$msg`r`n")
                $OutputBox.SelectionColor = $clrText
            }
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log $msg "ERROR" }
        }
    }

    if (-not $wasWriteDefer) { $Script:HkcuBatchMode = "scan-resolved" }
}

function Reset-HkcuBatch {
    $Script:HkcuBatchMode     = "off"
    $Script:HkcuBatchQueue    = @()
    $Script:HkcuBatchResults  = @{}
    $Script:HkcuCurrentTaskId = $null
}

# After Stop-HkcuBatch flushes a write-defer batch, returns the set of task
# IDs that had at least one HKCU write/remove fail, so the caller can correct
# any "success" it already reported before the real result was known.
function Get-HkcuFailedTaskIds {
    $failed = @{}
    foreach ($req in $Script:HkcuBatchQueue) {
        if (-not $req.TaskId) { continue }
        if (-not $Script:HkcuBatchResults.ContainsKey($req.Key)) { continue }
        $r = $Script:HkcuBatchResults[$req.Key]
        if ($r -notmatch '^OK') { $failed[$req.TaskId] = $true }
    }
    return $failed.Keys
}

# ── De-elevated task plumbing (shared by the HKCU batch and winget-as-user) ──
# Helper files used to live in the elevated process's %TEMP%. That broke on
# some PCs: when the elevated token belongs to a different account than the
# signed-in user (e.g. a standard user typing admin credentials at the UAC
# prompt) that folder is the admin's private Temp, and security software
# often deletes a random .vbs dropped in %TEMP% before wscript gets to it.
# Either way wscript popped up "can't find script file ...AutoConfigTool_HKCU_*.vbs".
# So: one work folder under ProgramData that the signed-in user is explicitly
# allowed to use, a task registered to run AS that user (not as whoever is
# elevated), and a direct-PowerShell fallback if the .vbs has vanished anyway.
$Script:UserTaskDir = $null
function Get-UserTaskDir {
    if ($Script:UserTaskDir -and (Test-Path -LiteralPath $Script:UserTaskDir)) { return $Script:UserTaskDir }
    $dir = Join-Path $env:ProgramData "AutoConfigTool\UserTasks"
    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
        $sid = Get-InteractiveUserSid
        if ($sid) { $null = icacls $dir /grant "*$($sid):(OI)(CI)M" /Q 2>&1 }
        $Script:UserTaskDir = $dir
    } catch {
        $Script:UserTaskDir = $env:TEMP   # last resort: old behaviour
    }
    return $Script:UserTaskDir
}

# Registers and starts a one-shot task that runs $Execute $Argument as the
# signed-in user, non-elevated, even on battery. Returns $true if it started.
function Start-InteractiveUserTask {
    param([string]$TaskName, [string]$Execute, [string]$Argument)
    try {
        $account = $null
        $sid = Get-InteractiveUserSid
        if ($sid) {
            try { $account = ([System.Security.Principal.SecurityIdentifier]$sid).Translate([System.Security.Principal.NTAccount]).Value } catch {}
        }
        if (-not $account) { $account = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName }
        if (-not $account) { throw "no signed-in user found" }

        $action    = New-ScheduledTaskAction -Execute $Execute -Argument $Argument
        $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Hidden `
                        -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        return $true
    } catch {
        # Fallback: the old schtasks route (runs as the elevated account).
        $tr = if ($Argument) { "`"$Execute`" $Argument" } else { "`"$Execute`"" }
        $null = schtasks /Create /TN $TaskName /TR $tr /SC ONCE /ST 00:00 /RL LIMITED /F 2>&1
        if ($LASTEXITCODE -ne 0) { return $false }
        $null = schtasks /Run /TN $TaskName 2>&1
        return ($LASTEXITCODE -eq 0)
    }
}
function Remove-InteractiveUserTask {
    param([string]$TaskName)
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop }
    catch { $null = schtasks /Delete /TN $TaskName /F 2>&1 }
}

# Runs a combined multi-request PowerShell snippet ONCE via a single one-shot
# Scheduled Task (/RL LIMITED) as the interactive user, then deletes the task
# immediately. Nothing is left running or scheduled afterward.
function Invoke-AsInteractiveUserOneShot {
    param(
        [string]$Snippet,
        [int]$TimeoutSeconds = 60,
        [scriptblock]$OnTick = $null   # optional: called every ~200ms while waiting, receives elapsed seconds
    )

    $tag      = [System.IO.Path]::GetRandomFileName() -replace '\.', ''
    $taskName = "AutoConfigTool_HKCU_$tag"
    $workDir    = Get-UserTaskDir
    $scriptFile = "$workDir\$taskName.ps1"
    $vbsFile    = "$workDir\$taskName.vbs"
    $outFile    = "$workDir\$taskName.out.txt"
    $doneFile   = "$outFile.done"

    $wrapper = @"
`$__result = try {
$Snippet
} catch {
    "ERROR: `$(`$_.Exception.Message)"
}
`$__result | Out-File -FilePath '$outFile' -Encoding utf8
Set-Content -Path '$doneFile' -Value 'done' -Encoding ASCII
"@
    [System.IO.File]::WriteAllText($scriptFile, $wrapper, [System.Text.Encoding]::UTF8)

    # -WindowStyle Hidden on powershell.exe is unreliable: Windows creates
    # the console before the process finishes starting, so it can still
    # flash briefly -- this is a documented PowerShell limitation, not
    # something fixable by tweaking flags further, and it's worse on
    # builds where Windows Terminal is the default console host. The one
    # launch mechanism that reliably never creates a console window is
    # WScript.Shell.Run with window style 0, via a tiny VBScript wrapper.
    $vbsEsc = $scriptFile -replace "'", "''"
    $vbsContent = @"
Set objShell = CreateObject("WScript.Shell")
objShell.Run "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""$scriptFile""", 0, True
"@
    [System.IO.File]::WriteAllText($vbsFile, $vbsContent, [System.Text.Encoding]::ASCII)

    try {
        # If the .vbs is already gone (security software removed it) or
        # wscript isn't there, launch PowerShell directly instead: a console
        # may flash briefly, but the settings still get applied.
        $wscript = Join-Path $env:SystemRoot "System32\wscript.exe"
        Start-Sleep -Milliseconds 150
        if ((Test-Path -LiteralPath $vbsFile) -and (Test-Path -LiteralPath $wscript)) {
            $started = Start-InteractiveUserTask -TaskName $taskName -Execute $wscript -Argument "//B //NoLogo `"$vbsFile`""
        } else {
            Write-Host "Note: the hidden-window helper (.vbs) was blocked on this PC; using PowerShell directly."
            $started = Start-InteractiveUserTask -TaskName $taskName -Execute "powershell.exe" `
                -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptFile`""
        }
        if (-not $started) {
            Write-Host "ERROR: Could not start the de-elevated user-context task."
            return $null
        }

        $startTime = Get-Date
        $deadline  = $startTime.AddSeconds($TimeoutSeconds)
        while (-not (Test-Path $doneFile) -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 200
            if ($OnTick) {
                $elapsed = [math]::Round(((Get-Date) - $startTime).TotalSeconds, 1)
                & $OnTick $elapsed
            }
        }

        if (-not (Test-Path $doneFile)) {
            Write-Host "ERROR: Timed out running de-elevated user-context batch."
            return $null
        }

        if (Test-Path $outFile) { return Get-Content $outFile -Raw }
        return ""
    } catch {
        Write-Host "ERROR launching de-elevated user-context batch: $($_.Exception.Message)"
        return $null
    } finally {
        # Always torn down immediately -- no task, script, or process is
        # left behind once this returns.
        Remove-InteractiveUserTask -TaskName $taskName
        Remove-Item $scriptFile, $vbsFile, $outFile, $doneFile -Force -ErrorAction SilentlyContinue
    }
}

# Restarts explorer.exe as the interactive user so taskbar/policy changes
# become visible immediately instead of requiring a full logoff. This is a
# standalone one-shot call (not part of the HKCU batch) since it's rare and
# only used by a couple of tasks.
function Restart-ExplorerForInteractiveUser {
    $snippet = @"
try {
    Get-Process -Name explorer -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Milliseconds 500
    Start-Process explorer.exe
    "OK"
} catch {
    "FAIL: `$(`$_.Exception.Message)"
}
"@
    if ($Script:IsElevated) {
        $null = Invoke-AsInteractiveUserOneShot -Snippet $snippet -TimeoutSeconds 15
    } else {
        Get-Process -Name explorer -ErrorAction SilentlyContinue | Stop-Process -Force
        Start-Sleep -Milliseconds 500
        Start-Process explorer.exe
    }
}

# FAST HKCU READS: the signed-in user's hive is already loaded under
# HKEY_USERS\<their SID>, and an elevated process can read it directly. So
# HKCU reads go straight there -- no scheduled task, no extra process, no
# waiting -- and only HKCU writes still go through the de-elevated batch
# (so new keys keep the user as owner). If the SID or its hive can't be
# found, reads fall back to the batched de-elevated path below.
$Script:HkuRoot        = $null
$Script:HkuRootChecked = $false
function Get-InteractiveHkuRoot {
    if ($Script:HkuRootChecked) { return $Script:HkuRoot }
    $Script:HkuRootChecked = $true
    try {
        $sid = Get-InteractiveUserSid
        if ($sid -and (Test-Path "Registry::HKEY_USERS\$sid")) { $Script:HkuRoot = "Registry::HKEY_USERS\$sid" }
    } catch {}
    return $Script:HkuRoot
}
function Test-HkcuDirectRead {
    return ($Script:IsElevated -and [bool](Get-InteractiveHkuRoot))
}

function Get-RegValue {
    param([string]$Path, [string]$Name)

    if ($Script:IsElevated -and (Test-IsHkcuPath $Path)) {
        $hkuRoot = Get-InteractiveHkuRoot
        if ($hkuRoot) {
            $direct = $hkuRoot + ($Path -replace '^HKCU:', '')
            try { return Get-ItemPropertyValue -Path $direct -Name $Name -ErrorAction Stop }
            catch { return $null }
        }
        $key = New-HkcuRequestKey -Op "GET" -Path $Path -Name $Name -Value "" -Type ""

        if ($Script:HkcuBatchMode -eq "scan-record") {
            $Script:HkcuBatchQueue += [PSCustomObject]@{ Op="GET"; Path=$Path; Name=$Name; Value=""; Type=""; Key=$key }
            return $null   # placeholder; real value comes from the resolved pass
        }
        if ($Script:HkcuBatchMode -eq "scan-resolved" -and $Script:HkcuBatchResults.ContainsKey($key)) {
            $r = $Script:HkcuBatchResults[$key]
            if ($r -eq "NULL" -or $r -notmatch '^VALUE:') { return $null }
            return $r.Substring(6)
        }

        # Not inside a batch window (e.g. called ad hoc) -- fall back to a
        # single one-shot call so the function still works correctly.
        $esc = $Path -replace "'", "''"
        $nameEsc = $Name -replace "'", "''"
        $snippet = @"
try {
    `$v = Get-ItemPropertyValue -Path '$esc' -Name '$nameEsc' -ErrorAction Stop
    Write-Output "VALUE:`$v"
} catch {
    Write-Output "NULL"
}
"@
        $raw = Invoke-AsInteractiveUserOneShot -Snippet $snippet
        if ($null -eq $raw) { return $null }
        $line = ($raw -split "`r?`n" | Where-Object { $_ -match '^(VALUE:|NULL)' } | Select-Object -First 1)
        if (-not $line -or $line -eq "NULL") { return $null }
        return $line.Substring(6)
    }

    try { return Get-ItemPropertyValue -Path $Path -Name $Name -ErrorAction Stop }
    catch { return $null }
}

function Set-RegValue {
    param([string]$Path, [string]$Name, $Value, [string]$Type = "DWord")

    if ($Script:IsElevated -and (Test-IsHkcuPath $Path)) {
        $key = New-HkcuRequestKey -Op "SET" -Path $Path -Name $Name -Value "$Value" -Type $Type

        if ($Script:HkcuBatchMode -eq "scan-record" -or $Script:HkcuBatchMode -eq "write-defer") {
            $Script:HkcuBatchQueue += [PSCustomObject]@{ Op="SET"; Path=$Path; Name=$Name; Value=$Value; Type=$Type; Key=$key; TaskId=$Script:HkcuCurrentTaskId }
            return $true   # placeholder; real result confirmed when the batch flushes
        }
        if ($Script:HkcuBatchMode -eq "scan-resolved" -and $Script:HkcuBatchResults.ContainsKey($key)) {
            $r = $Script:HkcuBatchResults[$key]
            if ($r -match '^OK') { return $true }
            Write-Host "ERROR setting $Path\$Name : $r"
            return $false
        }

        # Not inside a batch window -- fall back to a single one-shot call.
        $esc     = $Path -replace "'", "''"
        $nameEsc = $Name -replace "'", "''"
        $valEsc  = "$Value" -replace "'", "''"
        $typeEsc = $Type -replace "'", "''"
        $snippet = @"
try {
    if (-not (Test-Path '$esc')) { New-Item -Path '$esc' -Force | Out-Null }
    Set-ItemProperty -Path '$esc' -Name '$nameEsc' -Value '$valEsc' -Type '$typeEsc' -Force -ErrorAction Stop
    Write-Output "OK"
} catch {
    Write-Output "FAIL: `$(`$_.Exception.Message)"
}
"@
        $raw = Invoke-AsInteractiveUserOneShot -Snippet $snippet
        if ($null -eq $raw) {
            Write-Host "ERROR setting $Path\$Name : de-elevated user-context call failed"
            return $false
        }
        if ($raw -match '^OK') { return $true }
        Write-Host "ERROR setting $Path\$Name : $raw"
        return $false
    }

    try {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
        Set-ItemProperty -Path $Path -Name $Name -Value $Value -Type $Type -Force -ErrorAction Stop
        return $true
    } catch { Write-Host "ERROR setting $Path\$Name : $($_.Exception.Message)"; return $false }
}

function Remove-RegValue {
    param([string]$Path, [string]$Name)

    if ($Script:IsElevated -and (Test-IsHkcuPath $Path)) {
        $key = New-HkcuRequestKey -Op "REMOVE" -Path $Path -Name $Name -Value "" -Type ""

        if ($Script:HkcuBatchMode -eq "scan-record" -or $Script:HkcuBatchMode -eq "write-defer") {
            $Script:HkcuBatchQueue += [PSCustomObject]@{ Op="REMOVE"; Path=$Path; Name=$Name; Value=""; Type=""; Key=$key; TaskId=$Script:HkcuCurrentTaskId }
            return $true
        }
        if ($Script:HkcuBatchMode -eq "scan-resolved" -and $Script:HkcuBatchResults.ContainsKey($key)) {
            $r = $Script:HkcuBatchResults[$key]
            if ($r -match '^OK') { return $true }
            Write-Host "ERROR removing $Path\$Name : $r"
            return $false
        }

        $esc     = $Path -replace "'", "''"
        $nameEsc = $Name -replace "'", "''"
        $snippet = @"
try {
    if (Test-Path '$esc') { Remove-ItemProperty -Path '$esc' -Name '$nameEsc' -Force -ErrorAction SilentlyContinue }
    Write-Output "OK"
} catch {
    Write-Output "FAIL: `$(`$_.Exception.Message)"
}
"@
        $raw = Invoke-AsInteractiveUserOneShot -Snippet $snippet
        if ($null -eq $raw) {
            Write-Host "ERROR removing $Path\$Name : de-elevated user-context call failed"
            return $false
        }
        if ($raw -match '^OK') { return $true }
        Write-Host "ERROR removing $Path\$Name : $raw"
        return $false
    }

    try {
        if (Test-Path $Path) { Remove-ItemProperty -Path $Path -Name $Name -Force -ErrorAction SilentlyContinue }
        return $true
    } catch { Write-Host "ERROR removing $Path\$Name : $($_.Exception.Message)"; return $false }
}

# ── OS Version Detection ───────────────────────────────────────────────────────
# Detects Windows major version and build number once at startup.
# $Script:OsMajor : 10 or 11
# $Script:OsBuild : numeric build (e.g. 19045 for 22H2, 26100 for 24H2)
# $Script:Is_Win11 : $true when running on Windows 11
function Get-OsVersion {
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $build = [int]($os.BuildNumber)
        # Windows 11 starts at build 22000
        $is11  = $build -ge 22000
        $major = if ($is11) { 11 } else { 10 }
        return [PSCustomObject]@{ Major = $major; Build = $build; Is11 = $is11 }
    } catch {
        # Fallback: read from registry
        $build = [int](Get-RegValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" "CurrentBuildNumber")
        $is11  = $build -ge 22000
        return [PSCustomObject]@{ Major = if ($is11) { 11 } else { 10 }; Build = $build; Is11 = $is11 }
    }
}
$Script:OsInfo  = Get-OsVersion
$Script:Is_Win11 = $Script:OsInfo.Is11
$Script:OsBuild  = $Script:OsInfo.Build

function Get-WingetPath {
    # The diagnostic confirmed winget lives at:
    # C:\Users\<user>\AppData\Local\Microsoft\WindowsApps\winget.exe
    # where.exe finds it but Test-Path on its output can fail due to trailing
    # whitespace/newlines. We now sanitise every candidate aggressively.
    #
    # Finding the file is not enough. Those winget.exe files are only aliases
    # that point into C:\Program Files\WindowsApps, and an alias can outlive the
    # App Installer version it points to (common in old profiles). Launching it
    # then fails, for every app, with an error such as "The system cannot find
    # the path specified". So each candidate must really run before it is used,
    # and the next one is tried when it doesn't.
    #
    # Keep returning ONE string: `return` inside ForEach-Object doesn't exit the
    # function, and an Object[] breaks Start-Process -FilePath.
    if ($Script:WingetPath -and (Test-Path -LiteralPath $Script:WingetPath -PathType Leaf)) { return $Script:WingetPath }
    $Script:WingetPath    = $null
    $Script:WingetRejects = @()
    $tried = @{}

    foreach ($source in @("user","package","profiles","where")) {
        foreach ($c in @(Get-WingetCandidates $source)) {
            $c = "$c".Trim()
            if (-not $c -or $tried.ContainsKey($c)) { continue }
            $tried[$c] = $true
            if (-not (Test-Path -LiteralPath $c -PathType Leaf)) { continue }
            $problem = Get-WingetLaunchProblem $c
            if (-not $problem) { $Script:WingetPath = $c; return $c }
            $Script:WingetRejects += "$c ($problem)"
            Write-Host "Skipping a winget that doesn't run: $c ($problem)"
        }
    }
    return $null
}

$Script:WingetPath         = $null   # the winget.exe that passed the launch check
$Script:WingetRejects      = @()     # ones that exist but don't run, with the reason
$Script:WingetRepairFailed = $false  # App Installer was reinstalled and winget still doesn't run

# Places to look for winget.exe, by source, cheapest and most likely first.
function Get-WingetCandidates {
    param([string]$Source)
    $alias = "AppData\Local\Microsoft\WindowsApps\winget.exe"
    switch ($Source) {
        "user" {
            # Signed-in user, then the account this tool is elevated as
            "$(Get-InteractiveProfilePath)\$alias"
            "$env:USERPROFILE\$alias"
        }
        "package" {
            # The real winget.exe inside App Installer, newest version first
            $pkgs = @(try { Get-AppxPackage -AllUsers -Name "Microsoft.DesktopAppInstaller" -ErrorAction Stop } catch {})
            foreach ($pkg in @($pkgs | Where-Object { $_.InstallLocation } | Sort-Object { [version]$_.Version } -Descending)) {
                "$($pkg.InstallLocation)\winget.exe"
            }
        }
        "profiles" {
            foreach ($dir in @(Get-ChildItem "$env:SystemDrive\Users" -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -notin @("Public","Default","Default User","All Users") })) {
                "$($dir.FullName)\$alias"
            }
        }
        "where" { try { & where.exe winget 2>$null } catch {} }
    }
}

# Runs "winget --version". Returns $null when it works, otherwise the reason.
# Doesn't use Start-Process or temp files, so a bad %TEMP% can't fail this.
function Get-WingetLaunchProblem {
    param([string]$Path)
    $p = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $Path
        $psi.Arguments              = "--version"
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true
        $psi.RedirectStandardOutput = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        # Slow is not broken: it did start, so let the real command decide.
        if (-not $p.WaitForExit(20000)) { try { $p.Kill() } catch {}; return $null }
        if ($p.ExitCode -ne 0) { return "exit code $($p.ExitCode)" }
        return $null
    } catch {
        $ex = $_.Exception
        while ($ex.InnerException) { $ex = $ex.InnerException }
        return $ex.Message
    } finally {
        if ($p) { $p.Dispose() }
    }
}

# winget's output goes to files in %TEMP%, and winget itself needs %TEMP% too.
# The folder can be missing: cleanup tools remove it, and in Remote Desktop
# sessions it can be a numbered subfolder (Temp\2) that goes when Temp is emptied,
# including by our own Delete Temp Files task. Recreate it, or use a folder
# under ProgramData for this process when that isn't possible.
function Repair-TempPath {
    foreach ($dir in @($env:TEMP, (Join-Path $env:ProgramData "AutoConfigTool\Temp"))) {
        if (-not $dir) { continue }
        try {
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
                [System.IO.Directory]::CreateDirectory($dir) | Out-Null
                Write-Host "Created missing temp folder $dir"
            }
            $probe = Join-Path $dir "act_$([System.IO.Path]::GetRandomFileName())"
            [System.IO.File]::WriteAllText($probe, "")
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            if ($env:TEMP -ne $dir) { Write-Host "Using temp folder $dir"; $env:TEMP = $dir }
            $env:TMP = $dir
            return
        } catch { Write-Host "Temp folder $dir can't be used: $($_.Exception.Message)" }
    }
}

function Install-Winget {
    param([System.Windows.Forms.RichTextBox]$OutputBox)

    function Emit {
        param([string]$Line, [System.Drawing.Color]$Color)
        if ($OutputBox) {
            $OutputBox.SelectionColor = $Color
            $OutputBox.AppendText($Line + "`r`n")
            $OutputBox.SelectionStart = $OutputBox.TextLength
            $OutputBox.ScrollToCaret()
            # No DoEvents inside event callbacks - call only from main thread here
            [System.Windows.Forms.Application]::DoEvents()
        }
        Write-Host $Line
    }

    if ($Script:WingetRejects.Count -gt 0) {
        Emit "winget is on this PC but doesn't run:" ([System.Drawing.Color]::Gold)
        foreach ($r in $Script:WingetRejects) { Emit "  $r" ([System.Drawing.Color]::Gold) }
        Emit "Reinstalling App Installer from GitHub to repair it..." ([System.Drawing.Color]::Gold)
    } else {
        Emit "winget not found. Downloading App Installer from GitHub..." ([System.Drawing.Color]::Gold)
    }

    $tempDir = "$env:TEMP\winget_bootstrap"
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        Emit "Fetching latest release info from GitHub..." ([System.Drawing.Color]::Gray)
        [System.Windows.Forms.Application]::DoEvents()

        $release = Invoke-RestMethod `
            -Uri "https://api.github.com/repos/microsoft/winget-cli/releases/latest" `
            -ErrorAction Stop

        $bundle = $release.assets |
                  Where-Object { $_.name -match "\.msixbundle$" } |
                  Select-Object -First 1
        if (-not $bundle) {
            Emit "ERROR: No msixbundle found in latest release." ([System.Drawing.Color]::Salmon)
            return $false
        }

        # Simple synchronous download - avoids recursive DoEvents stack overflow
        function Download-File {
            param([string]$Url, [string]$Dest, [string]$Label)
            Emit "Downloading $Label (this may take a moment)..." ([System.Drawing.Color]::Gray)
            [System.Windows.Forms.Application]::DoEvents()
            $wc = New-Object System.Net.WebClient
            try {
                $wc.DownloadFile($Url, $Dest)
                Emit "  $Label`: done." ([System.Drawing.Color]::Gray)
            } finally {
                $wc.Dispose()
            }
        }

        $bundlePath = "$tempDir\$($bundle.name)"
        Download-File $bundle.browser_download_url $bundlePath $bundle.name

        $deps = @(
            @{ url="https://aka.ms/Microsoft.VCLibs.x64.14.00.Desktop.appx";                                                                  name="VCLibs.x64" },
            @{ url="https://github.com/microsoft/microsoft-ui-xaml/releases/download/v2.8.6/Microsoft.UI.Xaml.2.8.x64.appx"; name="Microsoft.UI.Xaml.2.8" }
        )
        $depPaths = @()
        foreach ($dep in $deps) {
            $dest = "$tempDir\$($dep.name).appx"
            try {
                Download-File $dep.url $dest $dep.name
                $depPaths += $dest
            } catch {
                Emit "WARNING: Could not download $($dep.name) - continuing." ([System.Drawing.Color]::Gold)
            }
        }

        Emit "Installing dependencies..." ([System.Drawing.Color]::Gold)
        [System.Windows.Forms.Application]::DoEvents()
        foreach ($dep in $depPaths) {
            if (Test-Path $dep) {
                Emit "  Installing: $(Split-Path $dep -Leaf)" ([System.Drawing.Color]::Gray)
                [System.Windows.Forms.Application]::DoEvents()
                Add-AppxPackage -Path $dep -ErrorAction SilentlyContinue
            }
        }

        Emit "Installing App Installer bundle..." ([System.Drawing.Color]::Gold)
        [System.Windows.Forms.Application]::DoEvents()
        try {
            Add-AppxPackage -Path $bundlePath -ForceApplicationShutdown -ErrorAction Stop
            Emit "App Installer installed successfully." ([System.Drawing.Color]::FromArgb(80,200,130))
        } catch {
            Emit "Standard install failed ($($_.Exception.Message)), trying provisioned..." ([System.Drawing.Color]::Gold)
            [System.Windows.Forms.Application]::DoEvents()
            try {
                $pp = @{ Online=$true; PackagePath=$bundlePath; ErrorAction="Stop" }
                if ($depPaths) { $pp["DependencyPackagePath"] = $depPaths }
                Add-AppxProvisionedPackage @pp | Out-Null
                Emit "Provisioned install succeeded." ([System.Drawing.Color]::FromArgb(80,200,130))
            } catch {
                Emit "ERROR: $($_.Exception.Message)" ([System.Drawing.Color]::Salmon)
                Emit "Please install 'App Installer' from the Microsoft Store and retry." ([System.Drawing.Color]::Salmon)
                return $false
            }
        }

        # Refresh PATH so winget is visible in this session without a reboot
        $env:PATH = [System.Environment]::GetEnvironmentVariable("PATH","Machine") + ";" +
                    [System.Environment]::GetEnvironmentVariable("PATH","User")
        return $true

    } catch {
        Emit "ERROR: $($_.Exception.Message)" ([System.Drawing.Color]::Salmon)
        return $false
    } finally {
        Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}


function Ensure-Winget {
    param([System.Windows.Forms.RichTextBox]$OutputBox)
    Repair-TempPath
    $wg = Get-WingetPath
    if ($wg) { return $wg }
    # Don't download App Installer again for every app when it didn't help
    if (-not $Script:WingetRepairFailed) {
        $ok = Install-Winget -OutputBox $OutputBox
        if (-not $ok) { return $null }
        Start-Sleep -Seconds 3
        $wg = Get-WingetPath
        if ($wg) { return $wg }
        $Script:WingetRepairFailed = $true
    }
    if ($OutputBox) {
        $OutputBox.SelectionColor = [System.Drawing.Color]::Salmon
        $OutputBox.AppendText("ERROR: winget still doesn't work after installing App Installer. Restart the PC and run this again.`r`n")
        foreach ($r in $Script:WingetRejects) { $OutputBox.AppendText("  $r`r`n") }
    }
    return $null
}

function Test-WingetPackage {
    param([string]$PackageId)
    try {
        $wg = Get-WingetPath
        if (-not $wg) { return $false }
        Repair-TempPath
        # Use Start-Process to avoid elevated-context output capture issues
        $outFile = "$env:TEMP\winget_scan_$([System.IO.Path]::GetRandomFileName()).txt"
        $proc = Start-Process -FilePath $wg `
            -ArgumentList @("list", "--id", $PackageId, "--exact", "--accept-source-agreements") `
            -Wait -NoNewWindow -PassThru `
            -RedirectStandardOutput $outFile `
            -RedirectStandardError  "$outFile.err" `
            -ErrorAction Stop
        $exitCode = $proc.ExitCode
        $output   = if (Test-Path $outFile) { Get-Content $outFile -Raw } else { "" }
        Remove-Item $outFile      -Force -ErrorAction SilentlyContinue
        Remove-Item "$outFile.err" -Force -ErrorAction SilentlyContinue
        if ($exitCode -ne 0) { return $false }
        # A real match has the package ID on a data row (not header/separator)
        $matched = ($output -split "`r?`n") | Where-Object {
            $_ -match [regex]::Escape($PackageId) -and
            $_ -notmatch "^[-\s]+$" -and
            $_ -notmatch "^\s*Name\s"
        }
        return ($matched.Count -gt 0)
    } catch { return $false }
}

# ── Deep "is it installed?" detection ─────────────────────────────────────────
# `winget list` misses many real installs: Chrome installed by an OEM image or
# by Google's own installer, Acrobat installed as the unified "Adobe Acrobat"
# app, per-user installs of another account, or a broken winget source cache.
# Winget then tries to install again, which fails (hash mismatch -1978335215,
# "another version is installed", etc.). So each app is checked the way
# Windows itself knows about it, cheapest first:
#   1. Known .exe locations (machine-wide and the signed-in user's profile)
#   2. App Paths registration (HKLM\...\App Paths\<exe>)
#   3. Uninstall entries (Programs and Features) in HKLM 64/32-bit and the
#      signed-in user's own hive, matched by DisplayName
#   4. winget list --id <id> --exact (last, because it is slow)
# Names are regexes matched against DisplayName. Keep them tight so add-ons
# such as "Zoom Outlook Plugin" don't count as the app itself.
$Script:AppDetection = @{
    "Google.Chrome" = @{
        Exes  = @("%ProgramFiles%\Google\Chrome\Application\chrome.exe",
                  "%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe",
                  "%UserProfile%\AppData\Local\Google\Chrome\Application\chrome.exe")
        AppPaths = @("chrome.exe")
        Names = @('^Google Chrome$')
    }
    "Adobe.Acrobat.Reader.64-bit" = @{
        # Reader installs today as the unified "Adobe Acrobat (64-bit)" app,
        # which also covers Acrobat Pro/Standard. Any of them opens PDFs, and
        # installing Reader on top of them fails.
        Exes  = @("%ProgramFiles%\Adobe\Acrobat DC\Acrobat\Acrobat.exe",
                  "%ProgramFiles(x86)%\Adobe\Acrobat DC\Acrobat\Acrobat.exe",
                  "%ProgramFiles%\Adobe\Acrobat Reader DC\Reader\AcroRd32.exe",
                  "%ProgramFiles(x86)%\Adobe\Acrobat Reader DC\Reader\AcroRd32.exe",
                  "%ProgramFiles(x86)%\Adobe\Acrobat Reader\Reader\AcroRd32.exe")
        AppPaths = @("Acrobat.exe", "AcroRd32.exe")
        Names = @('^Adobe Acrobat( Reader)?( DC)?( MUI)?( \((32|64)-bit\))?$', '^Adobe Acrobat Reader( DC)? - ')
    }
    "VideoLAN.VLC" = @{
        Exes  = @("%ProgramFiles%\VideoLAN\VLC\vlc.exe", "%ProgramFiles(x86)%\VideoLAN\VLC\vlc.exe")
        AppPaths = @("vlc.exe")
        Names = @('^VLC media player')
        UninstallArgs = "/S"   # NSIS silent switch, see Uninstall-FromArp
    }
    "7zip.7zip" = @{
        Exes  = @("%ProgramFiles%\7-Zip\7z.exe", "%ProgramFiles(x86)%\7-Zip\7z.exe")
        AppPaths = @("7zFM.exe")
        Names = @('^7-Zip( \d|$)')
    }
    "Zoom.Zoom" = @{
        Exes  = @("%ProgramFiles%\Zoom\bin\Zoom.exe", "%ProgramFiles(x86)%\Zoom\bin\Zoom.exe",
                  "%UserProfile%\AppData\Roaming\Zoom\bin\Zoom.exe")
        AppPaths = @()
        Names = @('^Zoom( Workplace)?\s*(\(\s*(32|64)-?bit\s*\))?$')
    }
    "Microsoft.Office" = @{
        # Click-to-Run Office (Microsoft 365 / Office 2016-2024). DisplayName
        # matching is skipped on purpose: lots of unrelated "Microsoft Office
        # ..." components exist. Word being present is the reliable signal.
        Exes  = @("%ProgramFiles%\Microsoft Office\root\Office16\WINWORD.EXE",
                  "%ProgramFiles(x86)%\Microsoft Office\root\Office16\WINWORD.EXE")
        AppPaths = @("Winword.exe")
        Names = @()
    }
    "TheDocumentFoundation.LibreOffice" = @{
        Exes  = @("%ProgramFiles%\LibreOffice\program\soffice.exe",
                  "%ProgramFiles(x86)%\LibreOffice\program\soffice.exe")
        AppPaths = @("soffice.exe")
        # "LibreOffice 24.8.4.2" etc., not "LibreOffice ... Help Pack"
        Names = @('^LibreOffice \d+(\.\d+)*$')
        UninstallArgs = "/qn"   # MSI install; Uninstall-FromArp runs msiexec /x /qn
    }
    # winget "portable" packages (zip / single exe): files go under
    # WinGet\Packages, with links in WinGet\Links and a Programs and Features
    # entry named after the package. Installed with --scope machine so the
    # tools are on PATH for every user.
    "Microsoft.Sysinternals.PsTools" = @{
        Exes  = @("%ProgramFiles%\WinGet\Links\PsExec.exe",
                  "%UserProfile%\AppData\Local\Microsoft\WinGet\Links\PsExec.exe")
        AppPaths = @()
        Names = @('^PsTools')
    }
    "Malwarebytes.AdwCleaner" = @{
        Exes  = @("%ProgramFiles%\WinGet\Links\adwcleaner.exe",
                  "%UserProfile%\AppData\Local\Microsoft\WinGet\Links\adwcleaner.exe")
        AppPaths = @()
        Names = @('^(Malwarebytes )?AdwCleaner')
    }
    "MIDIOX.DesktopRestore" = @{
        # Not in winget: installed from midiox.com (see Apply_install_desktop_restore).
        # Scan with -SkipWinget, since winget has no package to look up.
        Exes  = @()
        AppPaths = @()
        Names = @('^Desktop Restore')
        # Inno Setup (unins000.exe). Its QuietUninstallString is only /SILENT,
        # which still shows a progress window, so use our own switches.
        UninstallArgs = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART"
        IgnoreQuietString = $true
    }
}

# Profile folder of the signed-in user (not the elevated admin account).
function Get-InteractiveProfilePath {
    try {
        $sid = Get-InteractiveUserSid
        if ($sid) {
            $p = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction Stop).ProfileImagePath
            if ($p) { return [Environment]::ExpandEnvironmentVariables($p) }
        }
    } catch {}
    return $env:USERPROFILE
}

function Expand-AppPath {
    param([string]$Path)
    $pf86 = ${env:ProgramFiles(x86)}
    if (-not $pf86) { $pf86 = $env:ProgramFiles }
    # %ProgramFiles% from a 32-bit host would point at x86; use the real one.
    $pf64 = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $p = $Path.Replace("%ProgramFiles(x86)%", $pf86)
    $p = $p.Replace("%ProgramFiles%", $pf64)
    if ($p -like "*%UserProfile%*") { $p = $p.Replace("%UserProfile%", (Get-InteractiveProfilePath)) }
    return $p
}

# Returns $null when not found, otherwise a short description of where the
# app was found (used in the output so the user can see why it was skipped).
function Find-InstalledApp {
    param([string]$PackageId, [switch]$SkipWinget)

    $spec = $Script:AppDetection[$PackageId]
    if ($spec) {
        # 1. Known executables
        foreach ($raw in $spec.Exes) {
            $p = Expand-AppPath $raw
            if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return "file $p" }
        }

        # 2. App Paths registration (both registry views)
        foreach ($exe in $spec.AppPaths) {
            foreach ($root in @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths",
                                "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths")) {
                try {
                    $v = (Get-ItemProperty -LiteralPath "$root\$exe" -ErrorAction Stop).'(default)'
                    if ($v) {
                        $v = [Environment]::ExpandEnvironmentVariables($v.Trim('"'))
                        if (Test-Path -LiteralPath $v -PathType Leaf) { return "App Paths $v" }
                    }
                } catch {}
            }
        }

        # 3. Programs and Features entries
        if ($spec.Names.Count -gt 0) {
            $roots = @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
                       "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall")
            $hku = Get-InteractiveHkuRoot
            if ($hku) { $roots += "$hku\Software\Microsoft\Windows\CurrentVersion\Uninstall" }
            else      { $roots += "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall" }
            foreach ($root in $roots) {
                $entries = Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue
                foreach ($e in $entries) {
                    $props = Get-ItemProperty -LiteralPath $e.PSPath -ErrorAction SilentlyContinue
                    $dn = $props.DisplayName
                    if (-not $dn) { continue }
                    foreach ($rx in $spec.Names) {
                        if ($dn -notmatch $rx) { continue }
                        # Ignore stale entries whose install folder is gone
                        # (left behind by a broken uninstall).
                        $loc = $props.InstallLocation
                        if ($loc) {
                            $loc = [Environment]::ExpandEnvironmentVariables($loc.Trim().Trim('"'))
                            if (-not (Test-Path -LiteralPath $loc)) { continue }
                        }
                        $ver = if ($props.DisplayVersion) { " $($props.DisplayVersion)" } else { "" }
                        return "Programs and Features: $dn$ver"
                    }
                }
            }
        }
    }

    # 4. winget's own view (slow; skipped right after an install attempt)
    if (-not $SkipWinget -and (Test-WingetPackage $PackageId)) { return "winget list" }
    return $null
}

# ── Uninstall straight from Programs and Features ─────────────────────────────
# winget uninstall runs the app's own uninstaller, and when it can't match the
# installed copy to its catalog it doesn't know the silent switch. VLC then
# opens its NSIS wizard (which starts with an "Installer Language" box and
# looks like the installer) instead of uninstalling quietly. For apps whose
# AppDetection entry has UninstallArgs, run the uninstaller listed in
# Programs and Features directly with the right silent switch:
#   MsiExec entries -> msiexec /x {GUID} /qn /norestart
#   other entries   -> QuietUninstallString if present, else
#                      UninstallString + UninstallArgs
# NSIS uninstallers return at once and finish in a copy under %TEMP%, so
# success is judged by the app actually disappearing (polled, up to 3 min).
# Returns "success", "error", or $null when there is no entry to run (the
# caller then falls back to winget).
function Uninstall-FromArp {
    param([string]$PackageId, [string]$DisplayName)
    $spec = $Script:AppDetection[$PackageId]
    if (-not $spec -or -not $spec.UninstallArgs -or $spec.Names.Count -eq 0) { return $null }

    $roots = @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
               "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall")
    $hku = Get-InteractiveHkuRoot
    if ($hku) { $roots += "$hku\Software\Microsoft\Windows\CurrentVersion\Uninstall" }
    else      { $roots += "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall" }

    $ran = 0
    foreach ($root in $roots) {
        foreach ($e in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $props = Get-ItemProperty -LiteralPath $e.PSPath -ErrorAction SilentlyContinue
            $dn = $props.DisplayName
            if (-not $dn) { continue }
            if (-not ($spec.Names | Where-Object { $dn -match $_ })) { continue }

            $file = $null; $argStr = $null
            $us  = "$($props.UninstallString)".Trim()
            $qus = if ($spec.IgnoreQuietString) { "" } else { "$($props.QuietUninstallString)".Trim() }
            if ($us -match '(?i)msiexec' -and $us -match '(\{[0-9A-Fa-f\-]{36}\})') {
                $file = "$env:SystemRoot\System32\msiexec.exe"; $argStr = "/x $($Matches[1]) /qn /norestart"
            } else {
                $cmd = if ($qus) { $qus } else { $us }
                if (-not $cmd) { continue }
                if ($cmd -match '^\s*"([^"]+)"\s*(.*)$') { $file = $Matches[1]; $argStr = $Matches[2] }
                elseif ($cmd -match '^\s*(.+?\.exe)\s*(.*)$') { $file = $Matches[1]; $argStr = $Matches[2] }
                else { continue }
                if (-not $qus) { $argStr = "$argStr $($spec.UninstallArgs)".Trim() }
            }
            $file = [Environment]::ExpandEnvironmentVariables($file)
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }

            "Running $dn uninstaller: `"$file`" $argStr"
            try {
                $p = if ($argStr) { Start-Process -FilePath $file -ArgumentList $argStr -PassThru -ErrorAction Stop }
                     else         { Start-Process -FilePath $file -PassThru -ErrorAction Stop }
                while (-not $p.HasExited) { Start-Sleep -Milliseconds 250; [System.Windows.Forms.Application]::DoEvents() }
                $ran++
            } catch {
                "Could not start the $dn uninstaller: $($_.Exception.Message)"
            }
        }
    }
    if ($ran -eq 0) { return $null }

    $deadline = (Get-Date).AddMinutes(3)
    while ((Get-Date) -lt $deadline) {
        if (-not (Find-InstalledApp $PackageId -SkipWinget)) {
            "$DisplayName uninstalled."
            return "success"
        }
        $until = (Get-Date).AddSeconds(2)
        while ((Get-Date) -lt $until) { Start-Sleep -Milliseconds 250; [System.Windows.Forms.Application]::DoEvents() }
    }
    "$DisplayName is still installed after its uninstaller ran."
    return "error"
}

function Test-AppInstalled {
    param([string]$PackageId)
    return [bool](Find-InstalledApp $PackageId)
}

# ── Warn when another installer is busy ───────────────────────────────────────
# Windows only runs one MSI install at a time, and Windows Update / servicing
# (TiWorker) holds the same locks. If winget starts while one of those is
# busy, the install can fail (1618 / -1978334974 "another installation is in
# progress"). Before each install/uninstall this checks once (about a
# second, no waiting) and prints a warning naming what is busy:
#   - the Windows Installer "Global\_MSIExecute" mutex (held during any MSI install)
#   - Windows Update's installer (Microsoft.Update.Installer IsBusy)
#   - wusa.exe (standalone update packages) and other winget installs
#   - TiWorker.exe actively using CPU (Windows servicing/feature installs)
# The install then goes ahead; if it fails as busy it is retried once.
function Get-InstallerBusyReason {
    # Windows Installer
    $m = $null
    try {
        if ([System.Threading.Mutex]::TryOpenExisting("Global\_MSIExecute", [ref]$m)) {
            $m.Dispose(); return "another Windows Installer (MSI) install"
        }
    } catch {
        # The mutex exists but we may not open it: that still means busy.
        $ex = $_.Exception
        while ($ex) {
            if ($ex -is [System.UnauthorizedAccessException]) { return "another Windows Installer (MSI) install" }
            $ex = $ex.InnerException
        }
    }

    # Windows Update
    try {
        $wu = New-Object -ComObject Microsoft.Update.Installer -ErrorAction Stop
        if ($wu.IsBusy) { return "Windows Update installing updates" }
    } catch {}

    # Standalone update packages / other package-manager installs
    $others = Get-Process -Name "wusa","winget","AppInstallerCLI" -ErrorAction SilentlyContinue |
              Where-Object { $_.Id -ne $PID }
    if ($others) { return "$(($others | Select-Object -First 1).ProcessName).exe running" }

    # Servicing worker: only counts when it is actually working.
    $ti = Get-Process -Name "TiWorker" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ti) {
        try {
            $t0 = $ti.TotalProcessorTime.TotalMilliseconds
            Start-Sleep -Milliseconds 1000
            $ti.Refresh()
            $t1 = $ti.TotalProcessorTime.TotalMilliseconds
            if (($t1 - $t0) -gt 50) { return "Windows servicing (TiWorker) installing components" }
        } catch {}
    }
    return $null
}

function Show-InstallerBusyWarning {
    param([System.Windows.Forms.RichTextBox]$OutputBox)
    $reason = Get-InstallerBusyReason
    if (-not $reason) { return $false }
    if ($OutputBox) {
        $OutputBox.SelectionColor = [System.Drawing.Color]::Gold
        $OutputBox.AppendText("WARNING: $reason right now. The install may fail; if it does, run it again once that finishes.`r`n")
        $OutputBox.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }
    return $true
}

function Invoke-WingetAction {
    param(
        [string]$Action,
        [string]$PackageId,
        [string]$DisplayName,
        [string[]]$ExtraArgs = @(),
        [System.Windows.Forms.RichTextBox]$OutputBox,
        [System.Windows.Forms.Label]$StatusLabel
    )

    $wg = Ensure-Winget -OutputBox $OutputBox
    if (-not $wg) { return "error" }

    function Emit {
        param([string]$Line, [System.Drawing.Color]$Color)
        if ($OutputBox) {
            $OutputBox.SelectionColor = $Color
            $OutputBox.AppendText($Line + "`r`n")
            $OutputBox.ScrollToCaret()
            [System.Windows.Forms.Application]::DoEvents()
        }
    }

    function Run-Winget {
        param([string[]]$WingetArgs)
        Repair-TempPath
        $outFile = "$env:TEMP\winget_out_$([System.IO.Path]::GetRandomFileName()).txt"
        $errFile = "$outFile.err"

        Emit "Running: winget $($WingetArgs -join ' ')" ([System.Drawing.Color]::FromArgb(130,140,170))

        try {
            $proc = Start-Process -FilePath $wg `
                -ArgumentList $WingetArgs `
                -Wait -NoNewWindow -PassThru `
                -RedirectStandardOutput $outFile `
                -RedirectStandardError  $errFile `
                -ErrorAction Stop
        } catch {
            # winget never started. Name the paths, or the error is no help.
            $Script:WingetPath = $null   # look for a working one again next time
            throw "winget could not be started: $($_.Exception.Message) [winget: $wg] [temp: $env:TEMP]"
        }

        if (Test-Path $outFile) {
            foreach ($line in (Get-Content $outFile)) {
                if ($line.Trim()) { Emit $line ([System.Drawing.Color]::FromArgb(220,225,240)) }
            }
        }
        if (Test-Path $errFile) {
            foreach ($line in (Get-Content $errFile)) {
                if ($line.Trim()) { Emit $line ([System.Drawing.Color]::Salmon) }
            }
        }
        Remove-Item $outFile -Force -ErrorAction SilentlyContinue
        Remove-Item $errFile -Force -ErrorAction SilentlyContinue

        return $proc.ExitCode
    }

    # Run winget de-elevated under the interactive user session via schtasks.
    # Required for installers (e.g. Adobe Acrobat) that write per-user paths and
    # fail with exit 1603 when launched from an elevated process.
    function Run-Winget-AsUser {
        param([string[]]$WingetArgs)

        $taskName = "AutoConfigTool_Winget_$([System.IO.Path]::GetRandomFileName() -replace '\.','')"
        $workDir  = Get-UserTaskDir
        $outFile  = "$workDir\winget_asuser_$([System.IO.Path]::GetRandomFileName()).txt"
        $exitFile = "$outFile.exit"
        $cmdArgs  = $WingetArgs -join ' '

        # Batch wrapper: run winget, write exit code to file so we can read it back
        $script = "@echo off`r`n`"$wg`" $cmdArgs > `"$outFile`" 2>&1`r`necho %ERRORLEVEL% > `"$exitFile`"`r`n"
        $batFile = "$workDir\$taskName.bat"
        [System.IO.File]::WriteAllText($batFile, $script, [System.Text.Encoding]::ASCII)

        Emit "Installer requires user context - retrying de-elevated via Task Scheduler..." ([System.Drawing.Color]::Gold)
        Emit "Running as user: winget $cmdArgs" ([System.Drawing.Color]::FromArgb(130,140,170))

        try {
            # Register a one-shot task that runs as the interactive user (no elevation)
            if (-not (Start-InteractiveUserTask -TaskName $taskName -Execute "cmd.exe" -Argument "/c `"`"$batFile`"`"")) {
                Emit "ERROR: Could not start the de-elevated installer task." ([System.Drawing.Color]::Salmon)
                return -1
            }

            # Poll until the exit code file appears (winget done) - max 10 minutes
            $deadline = (Get-Date).AddMinutes(10)
            while (-not (Test-Path $exitFile) -and (Get-Date) -lt $deadline) {
                Start-Sleep -Milliseconds 500
                [System.Windows.Forms.Application]::DoEvents()
            }

            if (-not (Test-Path $exitFile)) {
                Emit "ERROR: Timed out waiting for de-elevated installer to finish." ([System.Drawing.Color]::Salmon)
                return -1
            }

            # Stream captured output into the GUI
            if (Test-Path $outFile) {
                foreach ($line in (Get-Content $outFile)) {
                    if ($line.Trim()) { Emit $line ([System.Drawing.Color]::FromArgb(220,225,240)) }
                }
            }

            $exitCode = [int]((Get-Content $exitFile -Raw).Trim())
            return $exitCode

        } finally {
            Remove-InteractiveUserTask -TaskName $taskName
            Remove-Item $batFile  -Force -ErrorAction SilentlyContinue
            Remove-Item $outFile  -Force -ErrorAction SilentlyContinue
            Remove-Item $exitFile -Force -ErrorAction SilentlyContinue
        }
    }

    $isInstall = ($Action -eq "install")
    $argList   = @($Action, "--id", $PackageId, "--exact") + $ExtraArgs + @("--accept-source-agreements")

    # Exit codes that mean the job is done.
    #   0           success
    #   -1978335189 no applicable update (already current)
    # Install only:
    #   -1978335135 package already installed
    #   -1978334963 another version is already installed
    #   -1978334962 a newer version is already installed
    $doneCodes = @(0, -1978335189)
    if ($isInstall) { $doneCodes += @(-1978335135, -1978334963, -1978334962) }

    # Exit codes that mean "something else is busy, try again later".
    #   -1978334974 another installation is in progress
    #   1618        MSI: another installation is in progress (raw installer code)
    #   -1978334975 / -1978334959 the app is running / in use by another app
    #   -1978334973 a file is in use
    $busyCodes = @(-1978334974, 1618, -1978334975, -1978334973, -1978334959)

    # winget's exit code is not the last word: Chrome/Acrobat installers often
    # fail when the app is already there (or exit oddly while the app was in
    # fact installed). Look at the machine itself before calling it a failure.
    function Test-Done {
        param([int]$Code)
        if ($Code -in $doneCodes) { return $true }
        if (-not $Script:AppDetection.ContainsKey($PackageId)) { return $false }
        $where = Find-InstalledApp $PackageId -SkipWinget
        if ($isInstall -and $where) {
            Emit "winget reported $Code, but $DisplayName is installed ($where) -- counting it as done." ([System.Drawing.Color]::FromArgb(80,200,130))
            return $true
        }
        if (-not $isInstall -and -not $where) {
            Emit "winget reported $Code, but $DisplayName is no longer installed -- counting it as done." ([System.Drawing.Color]::FromArgb(80,200,130))
            return $true
        }
        return $false
    }

    $asUser = $false
    function Invoke-Attempt {
        param([string[]]$WingetArgs)
        if ($asUser) { return Run-Winget-AsUser $WingetArgs }
        return Run-Winget $WingetArgs
    }

    Show-InstallerBusyWarning -OutputBox $OutputBox | Out-Null
    $exitCode = Invoke-Attempt $argList
    if (Test-Done $exitCode) { return "success" }

    # -1978335226 (ShellExecute install failed; the installer returned 1603):
    # installer rejected the elevated context. Retry de-elevated via Task
    # Scheduler as the interactive user, and keep using that for any retries.
    if ($exitCode -eq -1978335226) {
        $asUser   = $true
        $exitCode = Invoke-Attempt $argList
        if (Test-Done $exitCode) { return "success" }
    }

    # Busy: another installer / Windows Update grabbed the lock, or a file was
    # in use. Short pause, then one more try.
    # At most ONE retry per install in total, whatever the reason (busy,
    # hash mismatch or stale source). $retried tracks it.
    $retried = $false
    if ($exitCode -in $busyCodes) {
        $retried = $true
        $pause = 15
        Emit "Another install or update was in the way (code $exitCode). Waiting $pause s, then retrying once..." ([System.Drawing.Color]::Gold)
        $until = (Get-Date).AddSeconds($pause)
        while ((Get-Date) -lt $until) {
            Start-Sleep -Milliseconds 250
            [System.Windows.Forms.Application]::DoEvents()
        }
        $exitCode = Invoke-Attempt $argList
        if (Test-Done $exitCode) { return "success" }
    }

    # Hash mismatch (-1978335215): the vendor replaced the download (Chrome
    # and Acrobat use "always latest" links) before the winget catalog caught
    # up. Refresh the catalog and try once more; the catalog is usually
    # updated within a day. --ignore-security-hash is deliberately NOT used.
    if ($exitCode -eq -1978335215 -and -not $retried) {
        $retried = $true
        Emit "The $DisplayName download no longer matches winget's catalog (the vendor released a new version). Refreshing the catalog and retrying..." ([System.Drawing.Color]::Gold)
        Run-Winget @("source","update") | Out-Null
        $exitCode = Invoke-Attempt $argList
        if (Test-Done $exitCode) { return "success" }
    }
    if ($exitCode -eq -1978335215) {
        Emit "ERROR: winget's catalog has not caught up with the new $DisplayName release yet." ([System.Drawing.Color]::Salmon)
        Emit "  Try again later (usually within a day), or install $DisplayName from the vendor's website." ([System.Drawing.Color]::Salmon)
        return "error"
    }

    # Stale or broken source cache: reset sources and retry once.
    #   -1978335212 no packages found
    #   -1978335140 failed to extract archive
    $sourceCodes = @(-1978335212, -1978335140)
    if ($exitCode -in $sourceCodes -and -not $retried) {
        $retried = $true
        $reason = switch ($exitCode) {
            -1978335212 { "could not find the package (source cache may be stale)" }
            -1978335140 { "failed to extract the download" }
        }
        Emit "winget $reason -- resetting sources and retrying..." ([System.Drawing.Color]::Gold)
        Run-Winget @("source","reset","--force") | Out-Null
        Run-Winget @("source","update")          | Out-Null
        $exitCode = Invoke-Attempt $argList
        if (Test-Done $exitCode) { return "success" }
    }

    Emit "ERROR: winget exited with code $exitCode" ([System.Drawing.Color]::Salmon)
    if ($exitCode -in $busyCodes) {
        Emit "  Another install or Windows Update kept the installer busy. Let updates finish (or restart) and run this task again." ([System.Drawing.Color]::Salmon)
    } else {
        Emit "  Tip: try  winget $($argList -join ' ')  in a non-elevated PowerShell window." ([System.Drawing.Color]::Salmon)
    }
    return "error"
}


function Install-WingetPackage {
    param(
        [string]$PackageId,
        [string]$DisplayName,
        [string[]]$ExtraArgs = @(),
        [System.Windows.Forms.RichTextBox]$OutputBox,
        [System.Windows.Forms.Label]$StatusLabel
    )
    Write-Host "Installing $DisplayName..."
    # Skip the whole winget run when the app is already on this PC, however it
    # got there (see Find-InstalledApp).
    $where = Find-InstalledApp $PackageId
    if ($where) {
        "$DisplayName is already installed ($where) -- skipping install."
        return "success"
    }
    return Invoke-WingetAction "install" $PackageId $DisplayName (@("--silent","--accept-package-agreements") + $ExtraArgs) -OutputBox $OutputBox -StatusLabel $StatusLabel
}

function Uninstall-WingetPackage {
    param(
        [string]$PackageId,
        [string]$DisplayName,
        [string[]]$ExtraArgs = @(),
        [System.Windows.Forms.RichTextBox]$OutputBox,
        [System.Windows.Forms.Label]$StatusLabel
    )
    Write-Host "Uninstalling $DisplayName..."
    if (-not (Find-InstalledApp $PackageId)) {
        "$DisplayName is not installed -- nothing to remove."
        return "success"
    }
    # Apps with a known silent switch are removed with their own uninstaller
    # first; winget is the fallback (see Uninstall-FromArp).
    # Its text lines pass through to the output; its result is kept out of
    # the stream so an "error" here can't override winget's result.
    $arp = $null
    foreach ($line in @(Uninstall-FromArp $PackageId $DisplayName)) {
        if ("$line" -in "success","error") { $arp = "$line" } else { $line }
    }
    if ($arp -eq "success") { return "success" }
    return Invoke-WingetAction "uninstall" $PackageId $DisplayName (@("--silent") + $ExtraArgs) -OutputBox $OutputBox -StatusLabel $StatusLabel
}

# =============================================================================
# TASK DEFINITIONS
# =============================================================================

# ── Install Google Chrome ─────────────────────────────────────────────────────
function Scan_install_chrome {
    if (Test-AppInstalled "Google.Chrome") { return "applied" } else { return "not-applied" }
}
function Apply_install_chrome  { return Install-WingetPackage "Google.Chrome" "Google Chrome" -OutputBox $txtOutput }
function Revert_install_chrome { return Uninstall-WingetPackage "Google.Chrome" "Google Chrome" -OutputBox $txtOutput }

# ── Install Adobe Acrobat Reader ──────────────────────────────────────────────
function Scan_install_acrobat {
    if (Test-AppInstalled "Adobe.Acrobat.Reader.64-bit") { return "applied" } else { return "not-applied" }
}
function Apply_install_acrobat  { return Install-WingetPackage "Adobe.Acrobat.Reader.64-bit" "Adobe Acrobat Reader" -OutputBox $txtOutput }
function Revert_install_acrobat { return Uninstall-WingetPackage "Adobe.Acrobat.Reader.64-bit" "Adobe Acrobat Reader" -OutputBox $txtOutput }

# ── Install VLC ───────────────────────────────────────────────────────────────
function Scan_install_vlc {
    if (Test-AppInstalled "VideoLAN.VLC") { return "applied" } else { return "not-applied" }
}
function Apply_install_vlc  { return Install-WingetPackage "VideoLAN.VLC" "VLC Media Player" -OutputBox $txtOutput }
function Revert_install_vlc { return Uninstall-WingetPackage "VideoLAN.VLC" "VLC Media Player" -OutputBox $txtOutput }

# ── Install 7-Zip ─────────────────────────────────────────────────────────────
function Scan_install_7zip {
    if (Test-AppInstalled "7zip.7zip") { return "applied" } else { return "not-applied" }
}
function Apply_install_7zip  { return Install-WingetPackage "7zip.7zip" "7-Zip" -OutputBox $txtOutput }
function Revert_install_7zip { return Uninstall-WingetPackage "7zip.7zip" "7-Zip" -OutputBox $txtOutput }

# ── Install Zoom ──────────────────────────────────────────────────────────────
function Scan_install_zoom {
    if (Test-AppInstalled "Zoom.Zoom") { return "applied" } else { return "not-applied" }
}
function Apply_install_zoom  { return Install-WingetPackage "Zoom.Zoom" "Zoom" -OutputBox $txtOutput }
function Revert_install_zoom { return Uninstall-WingetPackage "Zoom.Zoom" "Zoom" -OutputBox $txtOutput }

# ── Modern Notepad: Classic Behavior ──────────────────────────────────────────
# Windows 11 (Store) Notepad does NOT read HKCU\Software\Microsoft\Notepad.
# Its settings live in an app hive:
#   %LOCALAPPDATA%\Packages\Microsoft.WindowsNotepad_8wekyb3d8bbwe\Settings\settings.dat
# Values sit under the hive's LocalState key and use custom registry types
# (0x5F5E10B = 1-byte bool, 0x5F5E104 = uint32), each followed by an 8-byte
# FILETIME. Ref: https://github.com/ogmini/Notepad-State-Library
# The hive can only be edited while Notepad is closed, and needs admin
# (reg load). Revert deletes the values so Notepad falls back to defaults.
#
# Only Notepad's own settings are changed. Older versions also wrote the
# NoRecentDocsHistory/NoRecentDocsMenu and DisableAIFeatures policies, which
# made Windows show "Some of these settings are managed by your
# organization"; Remove-LegacyPolicyValues deletes those at startup.
$Script:NotepadSettingsRel  = "AppData\Local\Packages\Microsoft.WindowsNotepad_8wekyb3d8bbwe\Settings\settings.dat"
$Script:NotepadHiveMount    = "ACT_NotepadSettings"
$Script:NotepadTypeBool     = [uint32]0x5F5E10B
$Script:NotepadTypeU32      = [uint32]0x5F5E104
$Script:NotepadTypeString   = [uint32]0x5F5E10C   # UTF-16, NULL terminated
$Script:NotepadAppSettings = @(
    @{ Name="GhostFile";          Kind="bool"; Value=0 },  # When Notepad starts: start new session
    @{ Name="OpenFile";           Kind="u32";  Value=1 },  # Opening files: open in a new window
    @{ Name="FormattingEnabled";  Kind="bool"; Value=0 },  # Formatting (Markdown): off
    @{ Name="RecentFilesEnabled"; Kind="bool"; Value=0 },  # Recent files: off
    @{ Name="AutoCorrect";        Kind="bool"; Value=0 },  # Autocorrect: off
    @{ Name="RewriteEnabled";     Kind="bool"; Value=0 },  # Writing tools (Rewrite): off
    # Spell check: off (globally and for every per-extension override)
    @{ Name="SpellCheckState";    Kind="string"; Match='"Enabled":false';
       Value='{"Enabled":false,"FileExtensionsOverrides":[[".md",false],[".ass",false],[".lic",false],[".srt",false],[".lrc",false],[".txt",false]]}' }
)
$Script:InteractiveUserSid = $null

# SID of the user who owns the desktop (explorer.exe) in this session.
function Get-InteractiveUserSid {
    if ($Script:InteractiveUserSid) { return $Script:InteractiveUserSid }
    $sid = $null
    try {
        $session = (Get-Process -Id $PID).SessionId
        $procs = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop
        $p = $procs | Where-Object { $_.SessionId -eq $session } | Select-Object -First 1
        if (-not $p) { $p = $procs | Select-Object -First 1 }
        if ($p) {
            $o = Invoke-CimMethod -InputObject $p -MethodName GetOwnerSid -ErrorAction Stop
            if ($o.Sid) { $sid = $o.Sid }
        }
    } catch {}
    if (-not $sid) {
        try {
            $u = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName
            if ($u) { $sid = ([System.Security.Principal.NTAccount]$u).Translate([System.Security.Principal.SecurityIdentifier]).Value }
        } catch {}
    }
    $Script:InteractiveUserSid = $sid
    return $sid
}

# Raw registry access for Notepad's custom value types (.NET/PowerShell can't
# write non-standard types).
function Initialize-NotepadRegHelper {
    if (([System.Management.Automation.PSTypeName]'ActNotepadReg').Type) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class ActNotepadReg {
    static readonly UIntPtr HKU = new UIntPtr(0x80000003u);
    const int KEY_READ = 0x20019, KEY_ALL = 0xF003F;
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern int RegOpenKeyEx(UIntPtr hKey, string sub, int opts, int sam, out UIntPtr res);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern int RegCreateKeyEx(UIntPtr hKey, string sub, int reserved, string cls, int opts, int sam, IntPtr sec, out UIntPtr res, out int disp);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern int RegQueryValueEx(UIntPtr hKey, string name, IntPtr reserved, out uint type, byte[] data, ref uint size);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern int RegSetValueEx(UIntPtr hKey, string name, int reserved, uint type, byte[] data, int size);
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode)] static extern int RegDeleteValue(UIntPtr hKey, string name);
    [DllImport("advapi32.dll")] static extern int RegCloseKey(UIntPtr hKey);
    public static byte[] Get(string sub, string name) {
        UIntPtr h; uint type;
        if (RegOpenKeyEx(HKU, sub, 0, KEY_READ, out h) != 0) return null;
        try {
            uint size = 0;
            if (RegQueryValueEx(h, name, IntPtr.Zero, out type, null, ref size) != 0) return null;
            byte[] d = new byte[size];
            if (RegQueryValueEx(h, name, IntPtr.Zero, out type, d, ref size) != 0) return null;
            return d;
        } finally { RegCloseKey(h); }
    }
    public static int Set(string sub, string name, uint type, byte[] data) {
        UIntPtr h; int disp;
        int r = RegCreateKeyEx(HKU, sub, 0, null, 0, KEY_ALL, IntPtr.Zero, out h, out disp);
        if (r != 0) return r;
        try { return RegSetValueEx(h, name, 0, type, data, data.Length); } finally { RegCloseKey(h); }
    }
    public static int Delete(string sub, string name) {
        UIntPtr h;
        int r = RegOpenKeyEx(HKU, sub, 0, KEY_ALL, out h);
        if (r == 2) return 0;   // key missing: nothing to delete
        if (r != 0) return r;
        try { r = RegDeleteValue(h, name); return (r == 2) ? 0 : r; } finally { RegCloseKey(h); }
    }
}
"@
}

function Get-NotepadSettingsFile {
    $profileDir = $null
    $sid = Get-InteractiveUserSid
    if ($sid) {
        try { $profileDir = Get-ItemPropertyValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" "ProfileImagePath" -ErrorAction Stop } catch {}
    }
    if (-not $profileDir) { $profileDir = $env:USERPROFILE }
    $f = Join-Path $profileDir $Script:NotepadSettingsRel
    if (Test-Path $f) { return $f }
    return $null
}

function Test-ModernNotepadRunning {
    $p = Get-Process -Name Notepad -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -like "*Microsoft.WindowsNotepad*" } catch { $false }
    }
    return [bool]$p
}

# Loads Notepad's settings.dat, runs $Action with the LocalState subkey path
# (relative to HKEY_USERS), then unloads. With -ReadOnly and the file locked
# (Notepad open), reads from a temporary copy instead.
# Returns @{ Ok=bool; Result=...; Error=string }.
function Invoke-WithNotepadHive {
    param([scriptblock]$Action, [switch]$ReadOnly)
    if (-not $Script:IsElevated) { return @{ Ok=$false; Error="Editing Notepad's settings needs the tool to run as administrator." } }
    $file = Get-NotepadSettingsFile
    if (-not $file) { return @{ Ok=$false; Error="Notepad's settings file was not found. Open and close Notepad once, then try again." } }
    Initialize-NotepadRegHelper
    $mount = $Script:NotepadHiveMount
    if (Test-Path "Registry::HKEY_USERS\$mount") { & reg.exe unload "HKU\$mount" 2>&1 | Out-Null }
    $tmp = $null
    & reg.exe load "HKU\$mount" "$file" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        if (-not $ReadOnly) { return @{ Ok=$false; Error="Could not open Notepad's settings file. Close Notepad and try again." } }
        $tmp = Join-Path $env:TEMP "ACT_notepad_settings_$PID.dat"
        try { Copy-Item $file $tmp -Force -ErrorAction Stop }
        catch { return @{ Ok=$false; Error="Notepad's settings file is in use (Notepad is open)." } }
        & reg.exe load "HKU\$mount" "$tmp" 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Remove-Item "$tmp*" -Force -ErrorAction SilentlyContinue
            return @{ Ok=$false; Error="Could not read Notepad's settings file." }
        }
    }
    try {
        $res = & $Action "$mount\LocalState"
        return @{ Ok=$true; Result=$res }
    } finally {
        [gc]::Collect(); [gc]::WaitForPendingFinalizers()
        & reg.exe unload "HKU\$mount" 2>&1 | Out-Null
        if ($tmp) { Remove-Item "$tmp*" -Force -ErrorAction SilentlyContinue }
    }
}

function Scan_notepad_classic {
    $allMatch = $true
    $r = Invoke-WithNotepadHive -ReadOnly -Action {
        param($sub)
        $ok = $true
        foreach ($s in $Script:NotepadAppSettings) {
            $d = [ActNotepadReg]::Get($sub, $s.Name)
            if ($null -eq $d) { $ok = $false; continue }
            if ($s.Kind -eq "string") {
                $txt = [System.Text.Encoding]::Unicode.GetString($d)
                if ($txt -notlike "*$($s.Match)*") { $ok = $false }
            } elseif ($s.Kind -eq "u32") {
                if ($d.Length -lt 4 -or [BitConverter]::ToUInt32($d, 0) -ne [uint32]$s.Value) { $ok = $false }
            } else {
                if ($d.Length -lt 1 -or $d[0] -ne [byte]$s.Value) { $ok = $false }
            }
        }
        $ok
    }
    if (-not $r.Ok) {
        if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "Scan [notepad_classic]: $($r.Error)" "WARN" }
        $allMatch = $false
    } elseif (-not $r.Result) { $allMatch = $false }
    if ($allMatch) { return "applied" } else { return "not-applied" }
}

function Apply_notepad_classic {
    if (Test-ModernNotepadRunning) {
        Write-Host "ERROR: Notepad is open. Close all Notepad windows and apply again."
        return "error"
    }
    $ok = $true
    $r = Invoke-WithNotepadHive -Action {
        param($sub)
        $failed = @()
        $ts = [BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc())
        foreach ($s in $Script:NotepadAppSettings) {
            if ($s.Kind -eq "string") {
                $type = $Script:NotepadTypeString; $val = [System.Text.Encoding]::Unicode.GetBytes($s.Value + [char]0)
            } elseif ($s.Kind -eq "u32") {
                $type = $Script:NotepadTypeU32;  $val = [BitConverter]::GetBytes([uint32]$s.Value)
            } else {
                $type = $Script:NotepadTypeBool; $val = [byte[]]@([byte]$s.Value)
            }
            $rc = [ActNotepadReg]::Set($sub, $s.Name, $type, [byte[]]($val + $ts))
            if ($rc -ne 0) { $failed += "$($s.Name) (code $rc)" }
        }
        $failed
    }
    if (-not $r.Ok) { Write-Host "ERROR: $($r.Error)"; $ok = $false }
    elseif ($r.Result) { Write-Host "ERROR writing Notepad settings: $($r.Result -join ', ')"; $ok = $false }
    if ($ok) {
        Write-Host "Notepad set to: new session on start, files open in new window, formatting/recent files/autocorrect/spell check/writing tools off."
        return "success"
    }
    return "error"
}

function Revert_notepad_classic {
    if (Test-ModernNotepadRunning) {
        Write-Host "ERROR: Notepad is open. Close all Notepad windows and revert again."
        return "error"
    }
    $ok = $true
    $r = Invoke-WithNotepadHive -Action {
        param($sub)
        $failed = @()
        foreach ($s in $Script:NotepadAppSettings) {
            $rc = [ActNotepadReg]::Delete($sub, $s.Name)
            if ($rc -ne 0) { $failed += "$($s.Name) (code $rc)" }
        }
        $failed
    }
    if (-not $r.Ok) { Write-Host "ERROR: $($r.Error)"; $ok = $false }
    elseif ($r.Result) { Write-Host "ERROR resetting Notepad settings: $($r.Result -join ', ')"; $ok = $false }
    if ($ok) {
        Write-Host "Notepad settings restored to Windows defaults."
        return "success"
    }
    return "error"
}

# ── Install PsTools (Sysinternals) ─────────────────────────────────────────────
function Scan_install_pstools {
    if (Test-AppInstalled "Microsoft.Sysinternals.PsTools") { return "applied" } else { return "not-applied" }
}
function Apply_install_pstools  { return Install-WingetPackage "Microsoft.Sysinternals.PsTools" "PsTools" -ExtraArgs @("--scope","machine") -OutputBox $txtOutput }
function Revert_install_pstools { return Uninstall-WingetPackage "Microsoft.Sysinternals.PsTools" "PsTools" -OutputBox $txtOutput }

# ── Install AdwCleaner (optional) ─────────────────────────────────────────────
function Scan_install_adwcleaner {
    if (Test-AppInstalled "Malwarebytes.AdwCleaner") { return "applied" } else { return "not-applied" }
}
function Apply_install_adwcleaner  { return Install-WingetPackage "Malwarebytes.AdwCleaner" "AdwCleaner" -ExtraArgs @("--scope","machine") -OutputBox $txtOutput }
function Revert_install_adwcleaner { return Uninstall-WingetPackage "Malwarebytes.AdwCleaner" "AdwCleaner" -OutputBox $txtOutput }

# ── Install Microsoft Office (no scan, off by default) ───────────────────────
function Scan_install_office { return "not-applied" }   # always shows unchecked; user must opt in
function Apply_install_office  { return Install-WingetPackage "Microsoft.Office" "Microsoft Office" -OutputBox $txtOutput }
function Revert_install_office { return Uninstall-WingetPackage "Microsoft.Office" "Microsoft Office" -OutputBox $txtOutput }

# ── Install Desktop Restore (optional, from midiox.com) ───────────────────────
# Saves and restores desktop icon positions (right-click the desktop). It is
# not in winget, so the installer is downloaded from the vendor each time.
# The installer is Inno Setup (dual x86/x64); /VERYSILENT /SUPPRESSMSGBOXES
# /NORESTART /SP- installs with no windows at all (same switches as the
# Chocolatey package). The result is checked afterwards either way.
$Script:DesktopRestoreUrl = "https://www.midiox.com/zip/DesktopRestoreInstall.exe"

function Scan_install_desktop_restore {
    if (Find-InstalledApp "MIDIOX.DesktopRestore" -SkipWinget) { return "applied" } else { return "not-applied" }
}
function Apply_install_desktop_restore {
    Write-Host "Installing Desktop Restore..."
    $where = Find-InstalledApp "MIDIOX.DesktopRestore" -SkipWinget
    if ($where) { "Desktop Restore is already installed ($where) -- skipping install."; return "success" }

    $file = Join-Path $env:TEMP "DesktopRestoreInstall_$([System.IO.Path]::GetRandomFileName()).exe"
    try {
        "Downloading $($Script:DesktopRestoreUrl)..."
        [System.Windows.Forms.Application]::DoEvents()
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        } catch {}
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add("User-Agent", "AutoConfigTool")
        try { $wc.DownloadFile($Script:DesktopRestoreUrl, $file) } finally { $wc.Dispose() }

        # Refuse a file whose signature is present but broken (tampered or
        # corrupted download). Unsigned is allowed: the vendor may not sign.
        $sig = Get-AuthenticodeSignature -LiteralPath $file
        if ($sig.Status -eq "Valid") { "Signed by: $($sig.SignerCertificate.Subject)" }
        elseif ($sig.Status -ne "NotSigned") {
            "ERROR: The downloaded installer's signature is invalid ($($sig.Status)). Not running it."
            return "error"
        }

        "Running the installer silently..."
        $p = Start-Process -FilePath $file -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-' -PassThru -ErrorAction Stop
        while (-not $p.HasExited) { Start-Sleep -Milliseconds 250; [System.Windows.Forms.Application]::DoEvents() }
        "Installer exited with code $($p.ExitCode)."

        $where = Find-InstalledApp "MIDIOX.DesktopRestore" -SkipWinget
        if ($where) { "Desktop Restore installed ($where)."; return "success" }
        "ERROR: Desktop Restore was not found after the installer finished."
        "  Try running $($Script:DesktopRestoreUrl) by hand."
        return "error"
    } catch {
        "ERROR: Desktop Restore install failed: $($_.Exception.Message)"
        return "error"
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}
function Revert_install_desktop_restore {
    Write-Host "Uninstalling Desktop Restore..."
    if (-not (Find-InstalledApp "MIDIOX.DesktopRestore" -SkipWinget)) {
        "Desktop Restore is not installed -- nothing to remove."
        return "success"
    }
    $result = "error"
    foreach ($line in @(Uninstall-FromArp "MIDIOX.DesktopRestore" "Desktop Restore")) {
        if ("$line" -in "success","error") { $result = "$line" } else { $line }
    }
    if ($result -ne "success") { "ERROR: Desktop Restore could not be removed. Uninstall it from Settings > Apps." }
    return $result
}

# ── Install LibreOffice (optional: not checked by Recommended) ────────────────
function Scan_install_libreoffice {
    if (Test-AppInstalled "TheDocumentFoundation.LibreOffice") { return "applied" } else { return "not-applied" }
}
function Apply_install_libreoffice  { return Install-WingetPackage "TheDocumentFoundation.LibreOffice" "LibreOffice" -OutputBox $txtOutput }
function Revert_install_libreoffice { return Uninstall-WingetPackage "TheDocumentFoundation.LibreOffice" "LibreOffice" -OutputBox $txtOutput }

# ── Search Box: hide ─────────────────────────────────────────────────────────
# 0=Hidden 1=Icon 2=Box  -- desired: 0 (hidden). Same value as Settings >
# Personalization > Taskbar > Search, so nothing is "managed".
# (Task id kept as search_box_icon so saved state still lines up.)
function Scan_search_box_icon {
    $v = Get-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Search" "SearchboxTaskbarMode"
    if ($null -ne $v -and [int]$v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_search_box_icon {
    $ok  = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Search" "SearchboxTaskbarMode" 0
    $ok2 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "ShowCortanaButton" 0
    Write-Host "Taskbar search hidden; Cortana button hidden."
    if ($ok -and $ok2) { return "success" } else { return "error" }
}
function Revert_search_box_icon {
    $ok  = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Search" "SearchboxTaskbarMode" 2
    $ok2 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "ShowCortanaButton" 1
    Write-Host "Search box restored to full box; Cortana button shown."
    if ($ok -and $ok2) { return "success" } else { return "error" }
}

# ── Taskbar: Never Combine Buttons ───────────────────────────────────────────
# 0=Always combine 1=Combine when full 2=Never combine -- desired: 2
function Scan_taskbar_never_combine {
    $v1 = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "TaskbarGlomLevel"
    $v2 = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "MMTaskbarGlomLevel"
    if ($v1 -eq 2 -and $v2 -eq 2) { return "applied" } else { return "not-applied" }
}
function Apply_taskbar_never_combine {
    $ok1 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "TaskbarGlomLevel" 2
    $ok2 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "MMTaskbarGlomLevel" 2
    Write-Host "Taskbar buttons set to Never Combine."
    if ($ok1 -and $ok2) { return "success" } else { return "error" }
}
function Revert_taskbar_never_combine {
    $ok1 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "TaskbarGlomLevel" 0
    $ok2 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "MMTaskbarGlomLevel" 0
    Write-Host "Taskbar buttons restored to Always Combine."
    if ($ok1 -and $ok2) { return "success" } else { return "error" }
}

# ── Notification Area: Always Show All Icons ──────────────────────────────────
# EnableAutoTray: 0=Show all, 1=Show none -- desired: 0
function Scan_notif_show_all_icons {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer" "EnableAutoTray"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_notif_show_all_icons {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer" "EnableAutoTray" 0
    Write-Host "Notification area set to show all icons."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_notif_show_all_icons {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer" "EnableAutoTray" 1
    Write-Host "Notification area restored to auto-hide icons."
    if ($ok) { return "success" } else { return "error" }
}

# ── Explorer: Show Full Path in Title Bar ─────────────────────────────────────
# FullPath: 0=Off 1=On -- desired: 1
function Scan_explorer_full_path {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\CabinetState" "FullPath"
    if ($v -eq 1) { return "applied" } else { return "not-applied" }
}
function Apply_explorer_full_path {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\CabinetState" "FullPath" 1
    Write-Host "Full path shown in Explorer title bar."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_explorer_full_path {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\CabinetState" "FullPath" 0
    Write-Host "Full path hidden from Explorer title bar."
    if ($ok) { return "success" } else { return "error" }
}

# ── Explorer: Show File Extensions ───────────────────────────────────────────
# HideFileExt: 0=Show 1=Hide -- desired: 0
function Scan_show_file_extensions {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "HideFileExt"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_show_file_extensions {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "HideFileExt" 0
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Write-Host "File extensions enabled. Explorer restarted."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_show_file_extensions {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "HideFileExt" 1
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Write-Host "File extensions hidden. Explorer restarted."
    if ($ok) { return "success" } else { return "error" }
}

# ── Explorer: Expand Ribbon ───────────────────────────────────────────────────
# MinimizedStateTabletModeOff: 0=Open(expanded) 1=Closed -- desired: 0
function Scan_explorer_ribbon {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Ribbon" "MinimizedStateTabletModeOff"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_explorer_ribbon {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Ribbon" "MinimizedStateTabletModeOff" 0
    Write-Host "Explorer ribbon expanded."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_explorer_ribbon {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Ribbon" "MinimizedStateTabletModeOff" 1
    Write-Host "Explorer ribbon minimized."
    if ($ok) { return "success" } else { return "error" }
}

# ── Explorer: Expand Copy Dialog ──────────────────────────────────────────────
# EnthusiastMode: 0=Closed 1=Open -- desired: 1
function Scan_explorer_copy_dialog {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\OperationStatusManager" "EnthusiastMode"
    if ($v -eq 1) { return "applied" } else { return "not-applied" }
}
function Apply_explorer_copy_dialog {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\OperationStatusManager" "EnthusiastMode" 1
    Write-Host "Copy dialog set to expanded view."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_explorer_copy_dialog {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\OperationStatusManager" "EnthusiastMode" 0
    Write-Host "Copy dialog restored to compact view."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Windows Tips ──────────────────────────────────────────────────────
# SubscribedContent-338389Enabled: 0=Off 1=On -- desired: 0
function Scan_disable_win_tips {
    $v = Get-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SubscribedContent-338389Enabled"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_win_tips {
    $ok = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SubscribedContent-338389Enabled" 0
    Write-Host "Windows tips and suggestions disabled."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_win_tips {
    $ok = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SubscribedContent-338389Enabled" 1
    Write-Host "Windows tips and suggestions re-enabled."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable App Suggestions on Start ─────────────────────────────────────────
# SystemPaneSuggestionsEnabled: 0=Off 1=On -- desired: 0
function Scan_disable_start_suggestions {
    $v = Get-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SystemPaneSuggestionsEnabled"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_start_suggestions {
    $ok = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SystemPaneSuggestionsEnabled" 0
    Write-Host "Start menu app suggestions disabled."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_start_suggestions {
    $ok = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SystemPaneSuggestionsEnabled" 1
    Write-Host "Start menu app suggestions re-enabled."
    if ($ok) { return "success" } else { return "error" }
}

# ── Hide People Button from Taskbar ──────────────────────────────────────────
# People: 0=Hidden 1=Shown -- desired: 0
function Scan_hide_people_button {
    $v = Get-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "People"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_hide_people_button {
    $ok = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "People" 0
    Write-Host "People button hidden from taskbar."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_hide_people_button {
    $ok = Set-RegValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "People" 1
    Write-Host "People button restored to taskbar."
    if ($ok) { return "success" } else { return "error" }
}

# ── Windows Update: Semi-Annual Channel ──────────────────────────────────────
# BranchReadinessLevel: 16=SAC-T 32=SAC other=default -- desired: 16
function Scan_update_semi_annual {
    $v = Get-RegValue "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" "BranchReadinessLevel"
    if ($v -eq 16) { return "applied" } else { return "not-applied" }
}
function Apply_update_semi_annual {
    $ok = Set-RegValue "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" "BranchReadinessLevel" 16
    Write-Host "Windows Update set to Semi-Annual Channel (Targeted)."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_update_semi_annual {
    $ok = Remove-RegValue "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" "BranchReadinessLevel"
    Write-Host "Windows Update channel restored to default."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Telemetry (diagnostic data level + DiagTrack service) ───────────
# Uses the value the Settings app itself writes for Privacy > Diagnostics &
# feedback > "Send optional diagnostic data" (1 = Required only, 3 = Optional
# on), NOT the Group Policy value under SOFTWARE\Policies, which makes
# Settings say "Some of these settings are managed by your organization".
# (0 = Security level is only honoured on Enterprise/Education anyway.)
$Script:TelemetrySettingsKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection"
function Scan_disable_telemetry {
    $v   = Get-RegValue $Script:TelemetrySettingsKey "AllowTelemetry"
    $svc = Get-Service -Name "DiagTrack" -ErrorAction SilentlyContinue
    if ($null -ne $v -and [int]$v -le 1 -and $svc -and $svc.StartType -eq "Disabled") { return "applied" } else { return "not-applied" }
}
function Apply_disable_telemetry {
    $ok = Set-RegValue $Script:TelemetrySettingsKey "AllowTelemetry" 1
    Stop-Service -Name "DiagTrack" -Force -ErrorAction SilentlyContinue
    Set-Service  -Name "DiagTrack" -StartupType Disabled -ErrorAction SilentlyContinue
    Write-Host "Optional diagnostic data turned off (Required only); DiagTrack service disabled."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_telemetry {
    $ok = Set-RegValue $Script:TelemetrySettingsKey "AllowTelemetry" 3
    Set-Service  -Name "DiagTrack" -StartupType Automatic -ErrorAction SilentlyContinue
    Start-Service -Name "DiagTrack" -ErrorAction SilentlyContinue
    Write-Host "Optional diagnostic data turned back on; DiagTrack service re-enabled."
    if ($ok) { return "success" } else { return "error" }
}

# ── Set Time Zone to Eastern Standard Time ────────────────────────────────────
function Scan_set_timezone_est {
    try {
        $tz = (Get-TimeZone).Id
        if ($tz -eq "Eastern Standard Time") { return "applied" } else { return "not-applied" }
    } catch { return "error" }
}
function Apply_set_timezone_est {
    try {
        Set-TimeZone -Id "Eastern Standard Time" -ErrorAction Stop
        Write-Host "Time zone set to Eastern Standard Time."
        return "success"
    } catch { Write-Host "ERROR: $($_.Exception.Message)"; return "error" }
}
function Revert_set_timezone_est {
    Write-Host "NOTE: Time zone revert not automated. Please set manually via Settings > Time & Language."
    return "success"
}

# ── Power: High Performance + Disable Disk Timeout ───────────────────────────
function Scan_power_high_performance {
    try {
        $active = powercfg /getactivescheme
        $diskAC = (powercfg /query SCHEME_CURRENT SUB_DISK DISKIDLE | Select-String "AC Power Setting Index" | ForEach-Object { $_ -replace '.*0x','' }).Trim()
        if ($active -match "8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c" -and $diskAC -eq "00000000") {
            return "applied"
        }
        return "not-applied"
    } catch { return "not-applied" }
}
function Apply_power_high_performance {
    powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
    powercfg /X /disk-timeout-ac 0
    powercfg /X /disk-timeout-dc 0
    Write-Host "High Performance plan active; disk timeout disabled."
    return "success"
}
function Revert_power_high_performance {
    powercfg /setactive 381b4222-f694-41f0-9685-ff5bb260df2e
    powercfg /X /disk-timeout-ac 20
    powercfg /X /disk-timeout-dc 10
    Write-Host "Balanced plan restored; disk timeout reset."
    return "success"
}

# ── Power: Disable Hibernation ────────────────────────────────────────────────
# powercfg /H OFF also deletes hiberfil.sys and turns off Fast Startup.
function Scan_disable_hibernate {
    $v = Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Control\Power" "HibernateEnabled"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_hibernate {
    powercfg /H OFF
    if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: powercfg /H OFF failed (exit $LASTEXITCODE)."; return "error" }
    Write-Host "Hibernation off (hiberfil.sys removed)."
    return "success"
}
function Revert_disable_hibernate {
    powercfg /H ON
    if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: powercfg /H ON failed (exit $LASTEXITCODE)."; return "error" }
    Write-Host "Hibernation re-enabled."
    return "success"
}

# ── Disable Chrome Software Reporter Tool ─────────────────────────────────────
function Scan_disable_chrome_reporter {
    $v = Get-RegValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\software_reporter_tool.exe" "Debugger"
    if ($v -eq "systray.exe") { return "applied" } else { return "not-applied" }
}
function Apply_disable_chrome_reporter {
    $ok = Set-RegValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\software_reporter_tool.exe" "Debugger" "systray.exe" "String"
    Write-Host "Chrome Software Reporter Tool blocked."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_chrome_reporter {
    $ok = Remove-RegValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\software_reporter_tool.exe" "Debugger"
    Write-Host "Chrome Software Reporter Tool unblocked."
    if ($ok) { return "success" } else { return "error" }
}

# ── Force Install uBlock Origin (all browsers) ────────────────────────────────
# Chrome, Edge, Brave: Chromium ExtensionInstallForcelist policy.
# Firefox (only if installed): ExtensionSettings policy in the registry
#   (HKLM\SOFTWARE\Policies\Mozilla\Firefox, REG_MULTI_SZ JSON), which works
#   for any install location. Older versions of this tool wrote
#   <Firefox>\distribution\policies.json instead; that file is removed if it
#   is the one this tool wrote.
# Opera (only if installed): Opera does not support enterprise policies, so
#   it can't be force-installed; the output says so and links the add-on.
$Script:FirefoxPolicyKey  = "HKLM:\SOFTWARE\Policies\Mozilla\Firefox"
$Script:UBlockFirefoxId   = "uBlock0@raymondhill.net"
$Script:UBlockFirefoxJson = '{"uBlock0@raymondhill.net":{"installation_mode":"force_installed","install_url":"https://addons.mozilla.org/firefox/downloads/latest/ublock-origin/latest.xpi"}}'
$Script:LegacyFirefoxPolicies = '{"policies":{"ExtensionSettings":{"uBlock0@raymondhill.net":{"installation_mode":"force_installed","install_url":"https://addons.mozilla.org/firefox/downloads/latest/ublock-origin/latest.xpi"}}}}'

function Get-ProgramFilesDirs {
    $dirs = @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ } | Select-Object -Unique
    return @($dirs)
}
function Test-FirefoxInstalled {
    foreach ($d in Get-ProgramFilesDirs) { if (Test-Path (Join-Path $d "Mozilla Firefox\firefox.exe")) { return $true } }
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\firefox.exe") { return $true }
    $prof = Get-InteractiveProfilePath
    if ($prof -and (Test-Path (Join-Path $prof "AppData\Local\Mozilla Firefox\firefox.exe"))) { return $true }
    return $false
}
function Test-OperaInstalled {
    $prof = Get-InteractiveProfilePath
    $cands = @()
    if ($prof) { $cands += (Join-Path $prof "AppData\Local\Programs\Opera\opera.exe"), (Join-Path $prof "AppData\Local\Programs\Opera GX\opera.exe") }
    foreach ($d in Get-ProgramFilesDirs) { $cands += (Join-Path $d "Opera\opera.exe"), (Join-Path $d "Opera GX\opera.exe") }
    foreach ($c in $cands) { if (Test-Path $c) { return $true } }
    return (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\opera.exe")
}
function Test-FirefoxUBlockPolicy {
    $v = Get-RegValue $Script:FirefoxPolicyKey "ExtensionSettings"
    return ($v -and ((@($v) -join "`n") -like "*$($Script:UBlockFirefoxId)*"))
}
function Remove-LegacyFirefoxPoliciesJson {
    foreach ($d in Get-ProgramFilesDirs) {
        $f = Join-Path $d "Mozilla Firefox\distribution\policies.json"
        if (-not (Test-Path $f)) { continue }
        try {
            $txt = (Get-Content -LiteralPath $f -Raw -ErrorAction Stop).Trim([char]0xFEFF).Trim()
            if ($txt -eq $Script:LegacyFirefoxPolicies) {
                Remove-Item -LiteralPath $f -Force -ErrorAction Stop
                Write-Host "Removed old Firefox policies.json written by an earlier version ($f)."
            }
        } catch {}
    }
}

function Scan_ublock_all_browsers {
    $chromeKey = Get-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist" "1"
    $edgeKey   = Get-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge\ExtensionInstallForcelist" "1"
    if (-not ($chromeKey -and $edgeKey)) { return "not-applied" }
    if ((Test-FirefoxInstalled) -and -not (Test-FirefoxUBlockPolicy)) { return "not-applied" }
    return "applied"
}
function Apply_ublock_all_browsers {
    $ok = $true
    # Chrome (MV2)
    $ok = (Set-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist" "1" "cjpalhdlnbpafiamejdnhcphjbkeiagm;https://clients2.google.com/service/update2/crx" "String") -and $ok
    # Chrome (MV3)
    $ok = (Set-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist" "2" "ddkjiahejlhfcafbddmgiahcphecmpfh;https://clients2.google.com/service/update2/crx" "String") -and $ok
    # Edge
    $ok = (Set-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge\ExtensionInstallForcelist" "1" "odfafepnkmbhccpbejgmiehpchacaeak;https://edge.microsoft.com/extensionwebstorebase/v1/crx" "String") -and $ok
    # Brave
    $ok = (Set-RegValue "HKLM:\SOFTWARE\Policies\BraveSoftware\Brave\ExtensionInstallForcelist" "1" "cjpalhdlnbpafiamejdnhcphjbkeiagm;https://clients2.google.com/service/update2/crx" "String") -and $ok
    Write-Host "uBlock Origin force-installed for Chrome, Edge and Brave."

    # Firefox
    if (Test-FirefoxInstalled) {
        $ffOk = Set-RegValue $Script:FirefoxPolicyKey "ExtensionSettings" ([string[]]@($Script:UBlockFirefoxJson)) "MultiString"
        if ($ffOk) { Write-Host "uBlock Origin force-installed for Firefox (applies the next time Firefox starts)." }
        else { $ok = $false }
        Remove-LegacyFirefoxPoliciesJson
    } else {
        Write-Host "Firefox not found -- skipped."
    }

    # Opera
    if (Test-OperaInstalled) {
        Write-Host "Opera found, but Opera does not support force-installing extensions by policy. Install uBlock Origin in Opera from https://addons.opera.com/extensions/details/ublock/"
    } else {
        Write-Host "Opera not found -- skipped."
    }
    if ($ok) { return "success" } else { return "error" }
}
function Revert_ublock_all_browsers {
    $paths = @(
        "HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist",
        "HKLM:\SOFTWARE\Policies\Microsoft\Edge\ExtensionInstallForcelist",
        "HKLM:\SOFTWARE\Policies\Opera\Software\extension_install_forcelist",   # written by older versions
        "HKLM:\SOFTWARE\Policies\BraveSoftware\Brave\ExtensionInstallForcelist"
    )
    foreach ($p in $paths) { if (Test-Path $p) { Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue } }
    if (Test-FirefoxUBlockPolicy) { $null = Remove-RegValue $Script:FirefoxPolicyKey "ExtensionSettings" }
    Remove-LegacyFirefoxPoliciesJson
    Write-Host "uBlock Origin force-install policies removed."
    return "success"
}

# ── Disable Chrome Background Running ────────────────────────────────────────
function Scan_disable_chrome_background {
    $v = Get-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome" "BackgroundModeEnabled"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_chrome_background {
    $ok = Set-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome" "BackgroundModeEnabled" 0
    Write-Host "Chrome background mode disabled via policy."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_chrome_background {
    $ok = Remove-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome" "BackgroundModeEnabled"
    Write-Host "Chrome background mode policy removed (default restored)."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Edge Background Running ──────────────────────────────────────────
function Scan_disable_edge_background {
    $v = Get-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge" "BackgroundModeEnabled"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_edge_background {
    $ok = Set-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge" "BackgroundModeEnabled" 0
    Write-Host "Edge background mode disabled via policy."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_edge_background {
    $ok = Remove-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge" "BackgroundModeEnabled"
    Write-Host "Edge background mode policy removed (default restored)."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Chrome Notifications ──────────────────────────────────────────────
# DefaultNotificationsSetting: 1=Allow 2=Block
function Scan_disable_chrome_notifications {
    $v = Get-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome" "DefaultNotificationsSetting"
    if ($v -eq 2) { return "applied" } else { return "not-applied" }
}
function Apply_disable_chrome_notifications {
    $ok = Set-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome" "DefaultNotificationsSetting" 2
    Write-Host "Chrome notifications blocked via policy."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_chrome_notifications {
    $ok = Remove-RegValue "HKLM:\SOFTWARE\Policies\Google\Chrome" "DefaultNotificationsSetting"
    Write-Host "Chrome notifications policy removed (default restored)."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Edge Notifications ────────────────────────────────────────────────
function Scan_disable_edge_notifications {
    $v = Get-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge" "DefaultNotificationsSetting"
    if ($v -eq 2) { return "applied" } else { return "not-applied" }
}
function Apply_disable_edge_notifications {
    $ok = Set-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge" "DefaultNotificationsSetting" 2
    Write-Host "Edge notifications blocked via policy."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_edge_notifications {
    $ok = Remove-RegValue "HKLM:\SOFTWARE\Policies\Microsoft\Edge" "DefaultNotificationsSetting"
    Write-Host "Edge notifications policy removed (default restored)."
    if ($ok) { return "success" } else { return "error" }
}

# ── Taskbar: Left Align ───────────────────────────────────────────────────────
# TaskbarAl: 0=Left 1=Center -- desired: 0
function Scan_taskbar_left_align {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "TaskbarAl"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_taskbar_left_align {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "TaskbarAl" 0
    Write-Host "Taskbar alignment set to Left."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_taskbar_left_align {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "TaskbarAl" 1
    Write-Host "Taskbar alignment restored to Center."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Task View Button ──────────────────────────────────────────────────
# ShowTaskViewButton: 0=Hidden 1=Shown -- desired: 0
function Scan_disable_task_view {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "ShowTaskViewButton"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_task_view {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "ShowTaskViewButton" 0
    Write-Host "Task View button hidden from taskbar."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_task_view {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "ShowTaskViewButton" 1
    Write-Host "Task View button restored to taskbar."
    if ($ok) { return "success" } else { return "error" }
}

# ── Remove Widgets ────────────────────────────────────────────────────────────
# Hiding the button needs TaskbarDa (HKCU\...\Explorer\Advanced), which the
# UCPD driver blocks on current Windows 11 builds, and the only other lever
# is the AllowNewsAndInterests policy, which makes Taskbar settings say
# "Some of these settings are managed by your organization". So instead we
# remove the Windows Web Experience Pack, the Store app that provides
# Widgets: no app, no button, no policy. Revert reinstalls it from the
# Microsoft Store via winget. The old policy value is deleted at startup by
# Remove-LegacyPolicyValues.
$Script:WidgetsPackageName = "MicrosoftWindows.Client.WebExperience"
$Script:WidgetsStoreId     = "9MSSGKG348SP"
function Scan_disable_widgets {
    try {
        $pkg = Get-AppxPackage -AllUsers -Name $Script:WidgetsPackageName -ErrorAction Stop
        if ($pkg) { return "not-applied" } else { return "applied" }
    } catch { return "error" }
}
function Apply_disable_widgets {
    $ok = $true
    try {
        Get-Process -Name "Widgets","WidgetService" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        $pkgs = @(Get-AppxPackage -AllUsers -Name $Script:WidgetsPackageName -ErrorAction Stop)
        foreach ($pkg in $pkgs) {
            try { Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop }
            catch { Write-Host "ERROR removing $($pkg.PackageFullName): $($_.Exception.Message)"; $ok = $false }
        }
    } catch { Write-Host "ERROR: $($_.Exception.Message)"; $ok = $false }
    if ($ok) {
        Write-Host "Widgets (Windows Web Experience Pack) removed."
        Restart-ExplorerForInteractiveUser
        return "success"
    }
    return "error"
}
function Revert_disable_widgets {
    $r = Install-WingetPackage $Script:WidgetsStoreId "Windows Web Experience Pack (Widgets)" -ExtraArgs @("--source","msstore") -OutputBox $txtOutput
    if ($r -eq "success") {
        Write-Host "Widgets reinstalled. Turn the button on in Settings > Personalization > Taskbar if it doesn't appear."
        Restart-ExplorerForInteractiveUser
    }
    return $r
}

# ── Disable Resume (Cross-Device Resume / Phone Link handoff) ─────────────────
# This is the Win11 24H2+ "Resume" feature under Settings > Apps > Resume --
# the cross-device handoff that pops up "you were doing X on your phone,
# resume on this PC?" notifications and the related OneDrive doc handoff.
#
# Per-user setting lives at:
#   HKCU\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration
#   IsResumeAllowed           0 = off, 1 = on
#   IsOneDriveResumeAllowed   0 = off, 1 = on  (per-app sub-toggle)
#
# The taskbar app button for Resume (Settings > Personalization > Taskbar >
# Taskbar items > Resume) is a separate per-user value:
#   HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced
#   IsEnabled                 0 = off, 1 = on (default)
#
# Older versions also set the "Configure search on the taskbar" policy
# (HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search\SearchOnTaskbarMode),
# which locked the taskbar search setting as "managed by your organization".
# That is gone; Remove-LegacyPolicyValues deletes it at startup. The search
# box itself is handled by the "Hide Taskbar Search" task.
function Scan_disable_resume {
    $master    = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" "IsResumeAllowed"
    $onedrive  = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" "IsOneDriveResumeAllowed"
    $button    = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "IsEnabled"
    if (($master -eq 0) -and ($onedrive -eq 0) -and ($null -ne $button -and [int]$button -eq 0)) { return "applied" } else { return "not-applied" }
}
function Apply_disable_resume {
    $ok1 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" "IsResumeAllowed" 0
    $ok2 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" "IsOneDriveResumeAllowed" 0
    $ok3 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "IsEnabled" 0
    Write-Host "Cross-Device Resume disabled; Resume taskbar button turned off."
    if ($ok1 -and $ok2 -and $ok3) { return "success" } else { return "error" }
}
function Revert_disable_resume {
    $ok1 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" "IsResumeAllowed" 1
    $ok2 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" "IsOneDriveResumeAllowed" 1
    $ok3 = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "IsEnabled" 1
    Write-Host "Cross-Device Resume re-enabled; Resume taskbar button turned on."
    if ($ok1 -and $ok2 -and $ok3) { return "success" } else { return "error" }
}

# ── Disable Show Recommended Files in Start ───────────────────────────────────
# Start_TrackDocs: 0=Off 1=On -- desired: 0
function Scan_disable_start_recommended {
    $v = Get-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "Start_TrackDocs"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_start_recommended {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "Start_TrackDocs" 0
    Write-Host "Recommended files hidden from Start menu."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_start_recommended {
    $ok = Set-RegValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "Start_TrackDocs" 1
    Write-Host "Recommended files restored in Start menu."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Recommendations for Tips, Shortcuts, New Apps, and More ──────────
# Settings > Personalization > Start toggle. Start_IrisRecommendations: 0=Off,
# 1 or missing=On -- desired: 0
$Script:StartAdvancedKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
function Scan_disable_start_tip_recs {
    $v = Get-RegValue $Script:StartAdvancedKey "Start_IrisRecommendations"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_start_tip_recs {
    $ok = Set-RegValue $Script:StartAdvancedKey "Start_IrisRecommendations" 0
    Write-Host "Start menu tip/shortcut/new app recommendations turned off."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_start_tip_recs {
    $ok = Set-RegValue $Script:StartAdvancedKey "Start_IrisRecommendations" 1
    Write-Host "Start menu tip/shortcut/new app recommendations turned back on."
    if ($ok) { return "success" } else { return "error" }
}

# ── Disable Show Mobile Device in Start ───────────────────────────────────────
# Settings > Personalization > Start > "Show mobile device in Start".
# Companions\Microsoft.YourPhone_8wekyb3d8bbwe IsEnabled: 0=Off, 1 or missing=On
# -- desired: 0
$Script:StartPhoneCompanionKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Start\Companions\Microsoft.YourPhone_8wekyb3d8bbwe"
function Scan_disable_start_mobile {
    $v = Get-RegValue $Script:StartPhoneCompanionKey "IsEnabled"
    if ($v -eq 0) { return "applied" } else { return "not-applied" }
}
function Apply_disable_start_mobile {
    $ok = Set-RegValue $Script:StartPhoneCompanionKey "IsEnabled" 0
    Write-Host "Mobile device turned off in Start menu."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_disable_start_mobile {
    $ok = Set-RegValue $Script:StartPhoneCompanionKey "IsEnabled" 1
    Write-Host "Mobile device turned back on in Start menu."
    if ($ok) { return "success" } else { return "error" }
}

# ── Start Menu: All Apps as List instead of Categories (25H2+) ───────────────
# The View menu in Start's All apps section. AllAppsViewMode: 0 or missing=
# Category (default), 1=Grid, 2=List -- desired: 2. Start picks it up after
# Explorer restarts or the user signs out.
$Script:StartKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Start"
function Scan_start_list_view {
    $v = Get-RegValue $Script:StartKey "AllAppsViewMode"
    if ($v -eq 2) { return "applied" } else { return "not-applied" }
}
function Apply_start_list_view {
    $ok = Set-RegValue $Script:StartKey "AllAppsViewMode" 2
    Write-Host "Start menu All apps set to List view. Takes effect after Explorer restarts or you sign out. Requires 25H2+."
    if ($ok) { return "success" } else { return "error" }
}
function Revert_start_list_view {
    $ok = Set-RegValue $Script:StartKey "AllAppsViewMode" 0
    Write-Host "Start menu All apps set back to Category view."
    if ($ok) { return "success" } else { return "error" }
}

# ── Delete Temp Files ─────────────────────────────────────────────────────────
# One-shot cleanup (noScan): when checked, Apply deletes everything inside the
# signed-in user's %TEMP% (<profile>\AppData\Local\Temp), not the elevated
# admin's. Files that are in use are skipped. The Temp folder itself is kept.
function Get-InteractiveTempPath {
    $profileDir = Get-InteractiveProfilePath
    if (-not $profileDir) { return $null }
    return (Join-Path $profileDir "AppData\Local\Temp")
}
function Scan_delete_temp_files { return "not-applied" }   # action, not a setting: always shows unchecked
function Apply_delete_temp_files {
    $temp = Get-InteractiveTempPath
    # Guard: only ever empty a folder that really is a profile's AppData\Local\Temp
    if (-not $temp -or $temp -notmatch '\\AppData\\Local\\Temp$' -or -not (Test-Path -LiteralPath $temp -PathType Container)) {
        Write-Host "ERROR: Could not find the user's Temp folder ($temp)."
        return "error"
    }
    Write-Host "Emptying $temp ..."
    $items   = @(Get-ChildItem -LiteralPath $temp -Force -ErrorAction SilentlyContinue)
    $deleted = 0; $skipped = 0; [long]$freed = 0
    foreach ($item in $items) {
        # Never delete the folder this tool is running from (e.g. run out of a zip in Temp)
        $full = $item.FullName.TrimEnd('\') + '\'
        if (($ScriptDir.TrimEnd('\') + '\').StartsWith($full, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $size = 0
        try {
            if ($item.PSIsContainer) {
                $size = (Get-ChildItem -LiteralPath $item.FullName -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
            } else { $size = $item.Length }
        } catch {}
        try {
            Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
            $deleted++; if ($size) { $freed += $size }
        } catch {
            # In use or access denied: leave it. A folder may be partly emptied.
            $skipped++
        }
    }
    $mb = [math]::Round($freed / 1MB, 1)
    Write-Host "Deleted $deleted item(s), freed about $mb MB."
    if ($skipped -gt 0) { Write-Host "Skipped $skipped item(s) that are in use (close open programs and run again to remove them)." }
    return "success"
}
function Revert_delete_temp_files {
    Write-Host "Deleted temp files can't be restored -- nothing to revert."
    return "success"
}

# ── Enable Volume Shadow Copy + Daily Snapshots ───────────────────────────────
# Sets the VSS service to Automatic and starts it, turns on System Protection
# for C:, and registers SYSTEM scheduled tasks:
#   VSS-Task-Daily       10:00 PM  daily restore point (System Restore)
#   VSS-Task-Daily-<X>   10:05 PM  daily shadow copy of drive X: (one per drive)
# Both tasks run once right away. WMIC is gone from current Windows 11, so the
# tasks run PowerShell (Checkpoint-Computer / Win32_ShadowCopy.Create) instead.
# Revert removes the tasks and sets VSS back to Manual (the Windows default);
# System Protection and existing restore points/shadow copies are left alone.
$Script:VssDrives         = @("C")          # drive letters that get a daily shadow copy task
$Script:VssRestoreTask    = "VSS-Task-Daily"
$Script:VssRestoreTime    = "10:00pm"
$Script:VssShadowTime     = "10:05pm"
function Get-VssDriveTaskName([string]$Letter) { return "VSS-Task-Daily-$Letter" }
function New-VssTaskAction([string]$Command) {
    $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Command))
    return New-ScheduledTaskAction -Execute "$env:windir\System32\WindowsPowerShell\v1.0\powershell.exe" `
        -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc"
}
function Scan_enable_vss {
    try {
        $svc = Get-CimInstance Win32_Service -Filter "Name='VSS'" -ErrorAction Stop
        if ($svc.StartMode -ne "Auto") { return "not-applied" }
        $names = @($Script:VssRestoreTask) + @($Script:VssDrives | ForEach-Object { Get-VssDriveTaskName $_ })
        foreach ($n in $names) {
            if (-not (Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue)) { return "not-applied" }
        }
        return "applied"
    } catch { return "error" }
}
function Apply_enable_vss {
    $ok = $true
    try {
        Set-Service -Name VSS -StartupType Automatic -ErrorAction Stop
        Start-Service -Name VSS -ErrorAction Stop
        Write-Host "Volume Shadow Copy service set to Automatic and started."
    } catch { Write-Host "ERROR: Could not configure the VSS service: $($_.Exception.Message)"; return "error" }

    try {
        Enable-ComputerRestore -Drive "$($env:SystemDrive)\" -ErrorAction Stop
        Write-Host "System Protection turned on for $($env:SystemDrive)."
    } catch { Write-Host "ERROR: Could not turn on System Protection: $($_.Exception.Message)"; $ok = $false }

    $principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $tasks = @()
    $tasks += [PSCustomObject]@{
        Name = $Script:VssRestoreTask; At = $Script:VssRestoreTime
        Cmd  = "Checkpoint-Computer -Description ('SystemRestore-' + (Get-Date -Format 'yyyy-MM-dd')) -RestorePointType MODIFY_SETTINGS"
        Desc = "AutoConfigTool: daily System Restore point"
    }
    foreach ($d in $Script:VssDrives) {
        $tasks += [PSCustomObject]@{
            Name = (Get-VssDriveTaskName $d); At = $Script:VssShadowTime
            Cmd  = "Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = '$($d):\'; Context = 'ClientAccessible' }"
            Desc = "AutoConfigTool: daily shadow copy of $($d):"
        }
    }
    foreach ($t in $tasks) {
        try {
            Register-ScheduledTask -TaskName $t.Name -Description $t.Desc -Trigger (New-ScheduledTaskTrigger -Daily -At $t.At) `
                -Action (New-VssTaskAction $t.Cmd) -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
            Start-ScheduledTask -TaskName $t.Name -ErrorAction Stop
            Write-Host "Scheduled task $($t.Name) created (daily at $($t.At)) and started once now."
        } catch { Write-Host "ERROR: Could not create task $($t.Name): $($_.Exception.Message)"; $ok = $false }
    }
    if ($ok) { return "success" } else { return "error" }
}
function Revert_enable_vss {
    $ok = $true
    $names = @($Script:VssRestoreTask) + @($Script:VssDrives | ForEach-Object { Get-VssDriveTaskName $_ })
    foreach ($n in $names) {
        try {
            if (Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue) {
                Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction Stop
                Write-Host "Scheduled task $n removed."
            }
        } catch { Write-Host "ERROR: Could not remove task $($n): $($_.Exception.Message)"; $ok = $false }
    }
    try {
        Set-Service -Name VSS -StartupType Manual -ErrorAction Stop
        Write-Host "Volume Shadow Copy service set back to Manual. System Protection and existing restore points were left as they are."
    } catch { Write-Host "ERROR: Could not set the VSS service to Manual: $($_.Exception.Message)"; $ok = $false }
    if ($ok) { return "success" } else { return "error" }
}

# =============================================================================
# LEGACY POLICY CLEANUP  --  PERMANENT, DO NOT REMOVE
# Bug fix for older versions of this tool, which wrote Windows Group Policy
# values that make Settings show "Some of these settings are managed by your
# organization". At every launch this removes the exact values those versions
# wrote (only when the value still holds what the tool wrote, so anything set
# by a real administrator is left alone), then deletes policy keys the tool
# created if they are now empty. Browser policies are kept on purpose and are
# not touched here.
#
# This section is independent of the current tasks. Keep every entry even if
# the task it names is changed, renamed or removed: a PC set up years ago
# with an old version still needs the cleanup. Only ever ADD entries here.
#
# What older versions wrote, and what replaced it (fixed December 2026):
#   Disable Telemetry   SOFTWARE\Policies\Microsoft\Windows\DataCollection
#                       AllowTelemetry 0 (apply) / 3 (revert)
#                       -> now the Settings app's own diagnostic data value
#   Disable Widgets     SOFTWARE\Policies\Microsoft\Dsh
#                       AllowNewsAndInterests 0 (apply) / 1 (revert)
#                       -> now removes the Widgets app instead
#   Disable Resume      SOFTWARE\Policies\Microsoft\Windows\Windows Search
#                       SearchOnTaskbarMode 0 (apply) / 3 (revert)
#                       -> dropped; "Hide Taskbar Search" uses the user setting
#   Notepad Classic     SOFTWARE\Policies\WindowsNotepad DisableAIFeatures 1
#                       HKCU ...\CurrentVersion\Policies\Explorer
#                       NoRecentDocsHistory 1, NoRecentDocsMenu 1
#                       -> dropped; Notepad's own settings cover it
# =============================================================================
$Script:LegacyPolicyValues = @(
    @{ Hive="Machine"; Sub="SOFTWARE\Policies\Microsoft\Windows\DataCollection";      Name="AllowTelemetry";        Values=@(0,3); Task="Disable Telemetry & DiagTrack" },
    @{ Hive="Machine"; Sub="SOFTWARE\Policies\Microsoft\Dsh";                         Name="AllowNewsAndInterests"; Values=@(0,1); Task="Remove Widgets" },
    @{ Hive="Machine"; Sub="SOFTWARE\Policies\Microsoft\Windows\Windows Search";      Name="SearchOnTaskbarMode";   Values=@(0,3); Task="Disable Cross-Device Resume" },
    @{ Hive="Machine"; Sub="SOFTWARE\Policies\WindowsNotepad";                        Name="DisableAIFeatures";     Values=@(1);   Task="Notepad: Classic Behavior" },
    @{ Hive="User";    Sub="Software\Microsoft\Windows\CurrentVersion\Policies\Explorer"; Name="NoRecentDocsHistory"; Values=@(1); Task="Notepad: Classic Behavior" },
    @{ Hive="User";    Sub="Software\Microsoft\Windows\CurrentVersion\Policies\Explorer"; Name="NoRecentDocsMenu";    Values=@(1); Task="Notepad: Classic Behavior" }
)
# Keys the old versions created and that may be deleted once empty.
$Script:LegacyPolicyKeys = @(
    "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection",
    "HKLM:\SOFTWARE\Policies\Microsoft\Dsh",
    "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search",
    "HKLM:\SOFTWARE\Policies\WindowsNotepad"
)

# Registry roots of every user profile hive currently loaded (the signed-in
# user and anyone else signed in), since the old tool wrote the recent-docs
# policies into whichever user was signed in at the time.
function Get-LoadedUserHiveRoots {
    $roots = @()
    try {
        foreach ($k in (Get-ChildItem "Registry::HKEY_USERS" -ErrorAction Stop)) {
            if ($k.PSChildName -match '^S-1-5-21-[\d-]+$') { $roots += "Registry::HKEY_USERS\$($k.PSChildName)" }
        }
    } catch {}
    if (-not $roots) { $roots = @("HKCU:") }
    return $roots
}

# Returns the list of "task: value" strings that were removed.
function Remove-LegacyPolicyValues {
    if (-not $Script:IsElevated) { return @() }
    $removed = @()
    foreach ($e in $Script:LegacyPolicyValues) {
        $paths = if ($e.Hive -eq "Machine") { @("HKLM:\$($e.Sub)") } else { Get-LoadedUserHiveRoots | ForEach-Object { "$_\$($e.Sub)" } }
        foreach ($path in $paths) {
            try { $v = [int](Get-ItemPropertyValue -Path $path -Name $e.Name -ErrorAction Stop) } catch { continue }
            if ($v -notin $e.Values) { continue }
            try {
                Remove-ItemProperty -Path $path -Name $e.Name -Force -ErrorAction Stop
                $removed += "$($e.Task): $($e.Name)"
                Write-Log "Legacy cleanup: removed $path\$($e.Name) (was $v)"
            } catch {
                Write-Log "Legacy cleanup: could not remove $path\$($e.Name): $($_.Exception.Message)" "ERROR"
            }
        }
    }
    foreach ($key in $Script:LegacyPolicyKeys) {
        try {
            if (-not (Test-Path $key)) { continue }
            $item = Get-Item $key -ErrorAction Stop
            if ($item.ValueCount -eq 0 -and $item.SubKeyCount -eq 0) {
                Remove-Item $key -Force -ErrorAction Stop
                Write-Log "Legacy cleanup: removed empty key $key"
            }
        } catch {}
    }
    return $removed
}

# =============================================================================
# APP REMOVAL  (Remove tab)  --  BETA
# =============================================================================
# The tab is labelled "Remove (Beta)" and every scan prints a beta notice
# (Write-RemoveEvidence). Drop both once it has been proven on real PCs.
# Each entry in $Script:RemoveTargets becomes a card on the Remove tab
# (task id remove_<Id>), grouped as Remote Access / Browsers / Other.
# On the Remove tab a checked box means "act on this app" (not "active").
# Scan-RemoveTarget sets $Script:RemoveState per app, shown by Update-CardUI:
#   installed -> red card, checked (optional apps unchecked): Apply runs its
#                uninstaller
#   traces    -> yellow card, unchecked: not installed but leftovers remain;
#                check it and Apply to delete them (warns about log data)
#   clean     -> green card, checked and greyed out: nothing to do
# Scan_ returns "applied" for installed/traces and "not-applied" for clean.
# Apply asks first (Yes/No/Cancel), listing uninstalls and trace deletions.
#
# FINDING AN APP (Find-RemoveTarget) looks in all of these:
#   - Programs and Features: HKLM (64- and 32-bit) and every loaded user hive,
#     including entries hidden with SystemComponent=1 (RMM agents do that)
#   - services whose name/display name matches SvcRx
#   - Store packages (Appx) and Windows optional features (Capability)
#   - known program folders (Folders) that still contain an .exe, in Program
#     Files, ProgramData, and every user's AppData (%LOCALAPPDATA% and
#     %APPDATA% are expanded for every profile on the PC)
#   - the deep scan (Deep Scan button; see Invoke-DeepScan): every program file on the system
#     drive outside Windows, and every program that runs as a service,
#     startup item, scheduled task or process, identified by its built-in
#     product info (FileRx) and code signer (SignerRx), so renamed or
#     repackaged copies are still found. Publisher in Programs and Features
#     is matched against SignerRx too.
#
# REMOVING IT (Invoke-RemoveTarget) uses the app's own uninstaller:
#   end its running programs (ProcRx, or anything running from its folders), then
#   MSI          -> msiexec /x {GUID} /qn /norestart
#   Inno Setup   -> unins000.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
#   other        -> QuietUninstallString if listed, else UninstallString plus
#                   the target's SilentArgs (a string, or a table of
#                   uninstaller-path regex -> args), else the plain UninstallString
#                   (the app's own uninstall window opens)
#   Store app    -> Remove-AppxPackage -AllUsers
#   Capability   -> Remove-WindowsCapability
#   Success = the app is no longer found (see above).
#
# WHEN IT FAILS, a dialog offers, per app:
#   Force remove        -> end its programs; delete its services, Run entries,
#                          Startup shortcuts, scheduled tasks, Start
#                          menu/desktop shortcuts, program folders and Programs
#                          and Features entries. Files in use go at next
#                          restart. Folders with no program left (settings,
#                          logs) are kept and reported as traces.
#
# TRACES (Get-TargetTraces): folders with no program left and Windows
# Prefetch entries show an app was here before. They don't count as
# installed; the card turns yellow and the scan output lists them. Force
# remove keeps them; only Apply on a checked yellow card deletes them
# (Remove-TargetTraces).
#   Remove from startup -> delete its Run entries, Startup shortcuts and
#                          scheduled tasks; set its services to Manual.
# The same dialog is on each Remove card's right-click menu.
# Folders are only deleted when they pass Test-SafeAppFolder, which refuses
# Windows, Program Files / ProgramData themselves, profile folders and similar.
#
# TO ADD AN APP: add an entry below. Rx matches the Programs and Features
# DisplayName and also the names of Run values and scheduled tasks. FileRx
# matches a file's ProductName / FileDescription / OriginalFilename /
# InternalName / file name. SignerRx matches the code-signing company and
# publisher; only set it when that company makes nothing else.
$Script:RemoveTargets = @(
    # ── Remote Access ─────────────────────────────────────────────────────────
    @{ Id="screenconnect"; Group="Remote Access"; Name="ScreenConnect"
       FileRx='(?i)ScreenConnect|ConnectWise Control'
       Rx='(?i)^(ScreenConnect|ConnectWise Control)\b'; SvcRx='(?i)^(ScreenConnect|ConnectWise Control) Client'; ProcRx='(?i)^ScreenConnect\.'
       Folders=@('%ProgramFiles(x86)%\ScreenConnect Client*', '%ProgramFiles%\ScreenConnect Client*') }
    @{ Id="remotepc"; Group="Remote Access"; Name="RemotePC (incl. RemotePC by IDrive)"
       FileRx='(?i)RemotePC|^RPC(Suite|Service|PerformanceService|Attended|DesktopHost)'
       Rx='(?i)^RemotePC\b'; SvcRx='(?i)^(RemotePC|RPCService|RPCWinService)'; ProcRx='(?i)^(RemotePC|RPCSuite|RPCService|RPCPerformanceService)'
       Folders=@('%ProgramFiles(x86)%\RemotePC', '%ProgramFiles%\RemotePC') }
    @{ Id="zohoassist"; Group="Remote Access"; Name="Zoho Assist"
       FileRx='(?i)Zoho ?Assist|ZohoURS|Zoho ?Meeting|ZA_Connect|ZAService|Zoho Remote'
       Rx='(?i)^Zoho (Assist|Meeting|URS|Unattended)'; SvcRx='(?i)^(Zoho ?(Assist|URS|Meeting))'; ProcRx='(?i)^(ZohoURS|ZohoMeeting|ZA_Connect|ZAService|ZohoAssist)'
       Folders=@('%ProgramFiles(x86)%\ZohoMeeting', '%ProgramFiles%\ZohoMeeting', '%ProgramFiles(x86)%\Zoho Assist', '%LOCALAPPDATA%\ZohoMeeting') }
    @{ Id="logmeinrescue"; Group="Remote Access"; Name="LogMeIn Rescue"
       FileRx='(?i)LogMeIn Rescue|LMI_?Rescue|LMIGuardian|Rescue ?(Applet|Calling Card)'
       Rx='(?i)^LogMeIn Rescue'; SvcRx='(?i)(LMIRescue|LogMeIn Rescue)'; ProcRx='(?i)^(LMI_?Rescue|LMIGuardian|LogMeInRescue|Support-LogMeInRescue)'
       Folders=@('%ProgramFiles(x86)%\LogMeIn Rescue*', '%ProgramFiles%\LogMeIn Rescue*', '%ProgramData%\LogMeIn Rescue*', '%LOCALAPPDATA%\LogMeIn Rescue*') }
    @{ Id="rustdesk"; Group="Remote Access"; Name="RustDesk"
       FileRx='(?i)RustDesk'; SignerRx='(?i)Purslane'
       Rx='(?i)^RustDesk'; SvcRx='(?i)^RustDesk'; ProcRx='(?i)^rustdesk'
       Folders=@('%ProgramFiles%\RustDesk', '%ProgramFiles(x86)%\RustDesk', '%APPDATA%\RustDesk') }
    @{ Id="datto"; Group="Remote Access"; Name="Datto RMM"
       FileRx='(?i)Datto ?RMM|CentraStage|AEMAgent|CagService'; SignerRx='(?i)^(Datto|CentraStage)'
       Rx='(?i)^(Datto RMM|Datto Windows Agent|CentraStage|Autotask Endpoint Management)'; SvcRx='(?i)^(CagService|Datto RMM|CentraStage)'; ProcRx='(?i)^(CagService|AEMAgent)$'
       Folders=@('%ProgramFiles(x86)%\CentraStage', '%ProgramFiles%\CentraStage', '%ProgramData%\CentraStage') }
    @{ Id="anydesk"; Group="Remote Access"; Name="AnyDesk"
       FileRx='(?i)AnyDesk'; SignerRx='(?i)AnyDesk Software|philandro'
       Rx='(?i)^AnyDesk'; SvcRx='(?i)^AnyDesk'; ProcRx='(?i)^AnyDesk'; SilentArgs="--silent"
       Folders=@('%ProgramFiles(x86)%\AnyDesk', '%ProgramFiles%\AnyDesk', '%ProgramData%\AnyDesk', '%APPDATA%\AnyDesk') }
    @{ Id="beyondtrust"; Group="Remote Access"; Name="BeyondTrust / Bomgar"
       FileRx='(?i)bomgar|BeyondTrust Remote Support|Remote Support (Jump Client|Customer Client|Representative)'; SignerRx='(?i)Bomgar'
       Rx='(?i)^(Bomgar|BeyondTrust Remote Support|Remote Support Jump Client|BeyondTrust .*(Jump Client|Customer Client))'; SvcRx='(?i)^(bomgar|BeyondTrust Remote Support|Remote Support Jump Client)'; ProcRx='(?i)^bomgar'
       Folders=@('%ProgramData%\bomgar-scc-*', '%ProgramFiles(x86)%\Bomgar', '%ProgramFiles%\Bomgar', '%LOCALAPPDATA%\bomgar-scc-*') }
    @{ Id="ultraviewer"; Group="Remote Access"; Name="UltraViewer"
       FileRx='(?i)UltraView(er)?'; SignerRx='(?i)DucFabulous'
       Rx='(?i)^UltraViewer'; SvcRx='(?i)^UltraView'; ProcRx='(?i)^UltraViewer'
       Folders=@('%ProgramFiles(x86)%\UltraViewer', '%ProgramFiles%\UltraViewer') }
    @{ Id="teamviewer"; Group="Remote Access"; Name="TeamViewer"; Optional=$true
       FileRx='(?i)TeamViewer'; SignerRx='(?i)TeamViewer'
       Rx='(?i)^TeamViewer'; SvcRx='(?i)^TeamViewer'; ProcRx='(?i)^(TeamViewer|tv_w32|tv_x64)'; SilentArgs="/S"
       Folders=@('%ProgramFiles%\TeamViewer', '%ProgramFiles(x86)%\TeamViewer') }
    @{ Id="splashtop"; Group="Remote Access"; Name="Splashtop"; Optional=$true
       FileRx='(?i)Splashtop'; SignerRx='(?i)Splashtop'
       Rx='(?i)^Splashtop'; SvcRx='(?i)^(Splashtop|SSUService|SRService)'; ProcRx='(?i)^(SRService|SRManager|SRAgent|SRFeature|SRUtility|strwinclt|Splashtop)'
       Folders=@('%ProgramFiles(x86)%\Splashtop', '%ProgramFiles%\Splashtop') }
    @{ Id="quickassist"; Group="Remote Access"; Name="Quick Assist"; Optional=$true
       Rx='(?i)^Quick Assist$'; ProcRx='(?i)^QuickAssist$'
       Appx=@('MicrosoftCorporationII.QuickAssist'); Capability='App.Support.QuickAssist~~~~0.0.1.0' }
    # ── Browsers ──────────────────────────────────────────────────────────────
    @{ Id="onelaunch"; Group="Browsers"; Name="OneLaunch"
       FileRx='(?i)OneLaunch'; SignerRx='(?i)OneLaunch'
       Rx='(?i)^OneLaunch'; ProcRx='(?i)^onelaunch'; SilentArgs="--force-uninstall"
       Folders=@('%LOCALAPPDATA%\OneLaunch', '%ProgramFiles%\OneLaunch', '%ProgramFiles(x86)%\OneLaunch') }
    @{ Id="onestart"; Group="Browsers"; Name="OneStart"
       FileRx='(?i)OneStart'; SignerRx='(?i)OneStart'
       Rx='(?i)^OneStart'; ProcRx='(?i)^OneStart'; SilentArgs="--force-uninstall"
       Folders=@('%LOCALAPPDATA%\OneStart.ai', '%LOCALAPPDATA%\OneStart', '%APPDATA%\OneStart') }
    @{ Id="wavebrowser"; Group="Browsers"; Name="Wave Browser"
       FileRx='(?i)Wave ?Browser|Wavesor|SWUpdater'; SignerRx='(?i)Wavesor|Eightpoint Technologies'
       Rx='(?i)^(Wave ?Browser|Wavesor)'; ProcRx='(?i)^(wavebrowser|SWUpdater|Wavesor)'; SilentArgs="--force-uninstall"
       Folders=@('%LOCALAPPDATA%\WaveBrowser', '%LOCALAPPDATA%\Wavesor Software', '%ProgramFiles(x86)%\Wavesor Software', '%ProgramFiles%\WaveBrowser') }
    @{ Id="swiftsearch"; Group="Browsers"; Name="Swift Search"
       FileRx='(?i)Swift ?Search'
       Rx='(?i)^Swift ?Search'; ProcRx='(?i)^SwiftSearch'
       Folders=@('%LOCALAPPDATA%\SwiftSearch', '%LOCALAPPDATA%\Swift Search', '%ProgramFiles(x86)%\SwiftSearch', '%ProgramFiles%\SwiftSearch') }
    @{ Id="shiftbrowser"; Group="Browsers"; Name="Shift Browser"
       FileRx='(?i)^Shift( Browser)?$|Shift Browser|Redbrick'; SignerRx='(?i)Redbrick'
       Rx='(?i)^Shift( Browser)?(\s|$)'; ProcRx='(?i)^shift$'; SilentArgs="--force-uninstall"
       Folders=@('%LOCALAPPDATA%\Shift') }
    @{ Id="nortonbrowser"; Group="Browsers"; Name="Norton Browser"
       FileRx='(?i)Norton ?(Secure ?|Private ?)?Browser'
       Rx='(?i)^Norton (Secure |Private )?Browser'; SvcRx='(?i)^Norton ?(Secure ?|Private ?)?Browser'; ProcRx='(?i)^Norton(Secure|Private)?Browser'
       # Newer builds register NortonBrowserUninstall.exe, which rejects
       # Chromium switches and takes /S; older per-user builds use setup.exe.
       SilentArgs=[ordered]@{ '(?i)\\NortonBrowserUninstall\.exe$'='/S'; '(?i)\\setup\.exe$'='--uninstall --force-uninstall' }
       Folders=@('%ProgramFiles%\Norton\Browser', '%ProgramFiles(x86)%\Norton\Browser', '%ProgramFiles%\Gen Digital\Browser', '%LOCALAPPDATA%\Norton\Browser') }
    # ── Other ─────────────────────────────────────────────────────────────────
    @{ Id="mcafeewebadvisor"; Group="Other"; Name="McAfee WebAdvisor"
       FileRx='(?i)WebAdvisor|McAfee Web ?(Boost|Control)'
       Rx='(?i)^McAfee Web ?(Advisor|Boost|Control)'; SvcRx='(?i)^McAfee ?WebAdvisor'
       SilentArgs=[ordered]@{ '(?i)\\WebAdvisor\\Uninstaller\.exe$'='/s' }
       Folders=@('%ProgramFiles%\McAfee\WebAdvisor', '%ProgramFiles(x86)%\McAfee\WebAdvisor') }
    @{ Id="mcafeesecuresearch"; Group="Other"; Name="McAfee Secure Search"
       FileRx='(?i)McAfee (Secure|Safe) ?Search|SecureSearch'
       Rx='(?i)^McAfee (Secure|Safe) ?Search|^McAfee Search'
       Folders=@('%ProgramFiles%\McAfee\SecureSearch', '%ProgramFiles(x86)%\McAfee\SecureSearch', '%ProgramFiles%\McAfee\McAfee Secure Search', '%ProgramFiles(x86)%\McAfee\McAfee Secure Search') }
)

function Get-RemoveTarget([string]$Id) { return $Script:RemoveTargets | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }

# Card entries for Get-TaskList
function Get-RemoveTaskEntries {
    foreach ($t in $Script:RemoveTargets) {
        $opt = [bool]$t.Optional
        [PSCustomObject]@{
            id          = "remove_$($t.Id)"
            name        = if ($opt) { "Remove $($t.Name) (Optional)" } else { "Remove $($t.Name)" }
            description = "Finds $($t.Name) even if renamed (product info and code signer) and uninstalls it with its own uninstaller; if that fails you can force remove it or take it out of startup" + $(if ($opt) { " (off by default)" } else { "" })
            group       = $t.Group
            tab         = "remove"
            optional    = $opt
        }
    }
}

# Scan_/Apply_/Revert_ functions for every target, so the normal task
# dispatch (Invoke-Scan / Invoke-Change) works for them.
foreach ($t in $Script:RemoveTargets) {
    $id = $t.Id
    Set-Item -Path "function:Scan_remove_$id"   -Value ([scriptblock]::Create("Scan-RemoveTarget '$id'"))
    Set-Item -Path "function:Apply_remove_$id"  -Value ([scriptblock]::Create("Invoke-RemoveTarget '$id'"))
    Set-Item -Path "function:Revert_remove_$id" -Value ([scriptblock]::Create("return 'success'"))
}

$Script:RemoveFound = @{}   # target id -> short "where it was found" text for its card

# Writes one line to the output pane (and the log) right away, so long
# uninstalls show progress as they go.
function Write-RemoveLine {
    param([string]$Text, $Color = $null)
    if ($txtOutput) {
        $txtOutput.SelectionColor = if ($Color) { $Color } elseif ($Text -match '^ERROR') { $clrDanger } else { $clrText }
        $txtOutput.AppendText("$Text`r`n")
        $txtOutput.ScrollToCaret()
    }
    Write-Log "Remove: $Text"
    [System.Windows.Forms.Application]::DoEvents()
}

# Waits without freezing the window.
function Wait-WithEvents([int]$Milliseconds) {
    $until = (Get-Date).AddMilliseconds($Milliseconds)
    while ((Get-Date) -lt $until) { Start-Sleep -Milliseconds 100; [System.Windows.Forms.Application]::DoEvents() }
}

function Get-SidUserName([string]$Sid) {
    try { return ((New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount]).Value -split '\\')[-1] }
    catch { return $Sid }
}

# Pulls the program path out of an UninstallString / DisplayIcon value
# ('"C:\x\unins000.exe" /x', 'C:\Program Files\x\app.exe,0', ...).
function Get-CommandExePath([string]$Command) {
    $c = "$Command".Trim()
    if (-not $c) { return $null }
    if ($c -match '^"([^"]+)"') { $c = $Matches[1] }
    elseif ($c -match '^(.+?\.exe)\b') { $c = $Matches[1] }
    $c = ($c -replace ',\s*-?\d+$', '').Trim()
    return [Environment]::ExpandEnvironmentVariables($c)
}

# A Programs and Features entry counts as installed while its key exists
function Test-AppStillInstalled($App) { return (Test-Path -LiteralPath $App.KeyPath) }

# ── Safety check before deleting a folder ─────────────────────────────────────
# Only a program's own folder may be deleted: never a drive root, anything in
# Windows, Program Files / ProgramData themselves, Microsoft's shared folders,
# Store app storage, or a user profile and its standard folders.
function Test-SafeAppFolder([string]$Path) {
    if (-not $Path) { return $false }
    try { $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { return $false }
    if ($full.Length -le 3 -or $full -notmatch '^[A-Za-z]:\\') { return $false }
    $ic = [StringComparison]::OrdinalIgnoreCase

    $pf   = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $pf86 = ${env:ProgramFiles(x86)}
    $under = @($env:SystemRoot, "$pf\WindowsApps", "$pf\Windows", "$pf\Common Files\microsoft shared",
               "$env:ProgramData\Microsoft\Windows", "$env:ProgramData\Package Cache")
    if ($pf86) { $under += "$pf86\Windows" }
    $exact = @($pf, $pf86, $env:ProgramData, "$env:ProgramData\Microsoft", "$pf\Common Files", "$pf\Microsoft",
               "$env:SystemDrive\Users", $env:PUBLIC, "$env:SystemDrive\Users\Default")
    if ($pf86) { $exact += @("$pf86\Common Files", "$pf86\Microsoft") }

    $profiles = @()
    try {
        foreach ($k in Get-ChildItem "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList" -ErrorAction Stop) {
            $pp = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
            if ($pp) { $profiles += [Environment]::ExpandEnvironmentVariables($pp) }
        }
    } catch {}
    $profiles += Get-InteractiveProfilePath
    foreach ($pr in ($profiles | Select-Object -Unique)) {
        $exact += $pr
        foreach ($sub in "AppData","AppData\Local","AppData\Roaming","AppData\LocalLow","AppData\Local\Programs",
                         "AppData\Local\Microsoft","AppData\Roaming\Microsoft","AppData\Local\Temp","Desktop",
                         "Documents","Downloads","Music","Pictures","Videos","OneDrive","Favorites","Saved Games",
                         "AppData\Roaming\Microsoft\Windows") {
            $exact += "$pr\$sub"
        }
        $under += @("$pr\AppData\Local\Microsoft\WindowsApps", "$pr\AppData\Local\Packages",
                    "$pr\AppData\Local\Microsoft\Windows", "$pr\AppData\Roaming\Microsoft\Windows")
    }
    foreach ($e in $exact) { if ($e -and $full.Equals($e.TrimEnd('\'), $ic)) { return $false } }
    foreach ($u in $under) {
        if (-not $u) { continue }
        $u = $u.TrimEnd('\')
        if ($full.Equals($u, $ic) -or $full.StartsWith("$u\", $ic)) { return $false }
    }
    # "Program Files\Windows Defender", "Program Files\WindowsPowerShell", ...
    foreach ($base in @($pf, $pf86)) {
        if ($base -and $full.StartsWith("$($base.TrimEnd('\'))\Windows", $ic)) { return $false }
    }
    return $true
}

# The app's own folder(s): InstallLocation, else the folder of its icon or
# uninstaller (one level up when that folder is just "Uninstall").
function Get-AppFolders($App) {
    $cands = @()
    if ($App.InstallLocation) { $cands += $App.InstallLocation }
    elseif ($App.Kind -ne "Store") {
        foreach ($src in @($App.DisplayIcon, $App.UninstallString)) {
            $exe = Get-CommandExePath $src
            if (-not $exe -or -not [System.IO.Path]::IsPathRooted($exe)) { continue }
            if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { continue }
            $dir = Split-Path -Parent $exe
            if ((Split-Path -Leaf $dir) -match '(?i)^_?(uninst|uninstall|uninstaller)$') { $dir = Split-Path -Parent $dir }
            $cands += $dir
        }
    }
    $out = @()
    foreach ($c in $cands) {
        try { $f = [System.IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($c)).TrimEnd('\') } catch { continue }
        if ((Test-Path -LiteralPath $f -PathType Container) -and (Test-SafeAppFolder $f) -and $out -notcontains $f) { $out += $f }
    }
    return ,$out
}

# True when a command line or path points inside one of the folders.
function Test-PathInFolders([string]$Text, [string[]]$Folders) {
    if (-not $Text -or -not $Folders) { return $false }
    $t = [Environment]::ExpandEnvironmentVariables($Text).ToLowerInvariant()
    foreach ($f in $Folders) {
        if ($t.Contains($f.TrimEnd('\').ToLowerInvariant() + '\')) { return $true }
    }
    return $false
}

# ── Uninstall with the app's own uninstaller ──────────────────────────────────
function Get-AppUninstallCommand($App, [bool]$Silent) {
    $msiexec = "$env:SystemRoot\System32\msiexec.exe"
    if ($App.ProductCode) {
        if ($Silent) { return @{ File = $msiexec; Args = "/x $($App.ProductCode) /qn /norestart"; Silent = $true } }
        return @{ File = $msiexec; Args = "/x $($App.ProductCode)"; Silent = $false }
    }
    $cmd = $App.UninstallString; $isSilent = $false; $extra = ""; $useArgs = $false
    if ($Silent) {
        if ($App.IsInno -and $App.UninstallString) { $extra = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART"; $isSilent = $true }
        elseif ($App.QuietUninstallString) { $cmd = $App.QuietUninstallString; $isSilent = $true }
        elseif ($App.SilentArgs) { $useArgs = $true }
    }
    if (-not $cmd) { $cmd = $App.QuietUninstallString; $isSilent = $true }
    $cmd = "$cmd".Trim()
    if ($cmd -match '^"([^"]+)"\s*(.*)$')        { $file = $Matches[1]; $argStr = $Matches[2] }
    elseif ($cmd -match '^(.+?\.exe)\s*(.*)$')    { $file = $Matches[1]; $argStr = $Matches[2] }
    elseif ($cmd -match '^(\S+)\s*(.*)$')         { $file = $Matches[1]; $argStr = $Matches[2] }
    else { return $null }
    $file = [Environment]::ExpandEnvironmentVariables($file)
    if ($useArgs) {
        # SilentArgs is a string, or a table of uninstaller-path regex -> args
        # for apps whose uninstaller changed between versions. When no entry
        # matches, the plain UninstallString runs (its own window opens).
        if ($App.SilentArgs -is [System.Collections.IDictionary]) {
            foreach ($k in $App.SilentArgs.Keys) {
                if ($file -match $k) { $extra = $App.SilentArgs[$k]; $isSilent = $true; break }
            }
        } else { $extra = $App.SilentArgs; $isSilent = $true }
        # Don't repeat a switch the UninstallString already has
        if ($extra) {
            $extra = (@($extra -split '\s+' | Where-Object { $_ -and ($argStr -split '\s+') -notcontains $_ }) -join ' ')
        }
    }
    return @{ File = $file; Args = "$argStr $extra".Trim(); Silent = $isSilent }
}

# Runs the uninstaller and waits for it. Many uninstallers (NSIS, Inno)
# hand off to a copy of themselves in %TEMP% and exit at once, so after the
# first process ends this keeps waiting while the app is still listed and a
# helper started since then is still running.
function Invoke-AppUninstaller($App, [bool]$Silent) {
    $c = Get-AppUninstallCommand $App $Silent
    if (-not $c) { Write-RemoveLine "ERROR: $($App.Name) has no usable uninstall command."; return "error" }
    if ([System.IO.Path]::IsPathRooted($c.File) -and -not (Test-Path -LiteralPath $c.File -PathType Leaf)) {
        Write-RemoveLine "ERROR: Its uninstaller is missing: $($c.File)"
        return "error"
    }
    $how = if ($c.Silent) { "silently" } else { "(its uninstall window will open; follow it to finish)" }
    Write-RemoveLine "Running its uninstaller $how`: `"$($c.File)`" $($c.Args)" $clrSubtext

    $before  = @{}; foreach ($pr in Get-Process -ErrorAction SilentlyContinue) { $before[$pr.Id] = $true }
    $limit   = if ($c.Silent) { 15 } else { 30 }   # minutes
    $deadline = (Get-Date).AddMinutes($limit)
    try {
        $p = if ($c.Args) { Start-Process -FilePath $c.File -ArgumentList $c.Args -PassThru -ErrorAction Stop }
             else         { Start-Process -FilePath $c.File -PassThru -ErrorAction Stop }
    } catch {
        Write-RemoveLine "ERROR: Could not start the uninstaller: $($_.Exception.Message)"
        return "error"
    }
    while (-not $p.HasExited -and (Get-Date) -lt $deadline) { Wait-WithEvents 300 }
    if (-not $p.HasExited) { Write-RemoveLine "ERROR: The uninstaller is still running after $limit minutes; stopped waiting."; return "error" }
    $code = $null; try { $code = $p.ExitCode } catch {}

    # Follow-up helpers (uninstaller copies in %TEMP%, msiexec children, ...)
    $grace = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline -and (Test-AppStillInstalled $App)) {
        $helpers = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
            -not $before[$_.Id] -and $_.Id -ne $PID -and (
                $_.Name -match '(?i)^(au_|un_a|un_|unins|uninst|uninstall|_iu14d2n)' -or
                ("$($_.Path)" -match '(?i)\\temp\\'))
        })
        if ($helpers.Count -eq 0 -and (Get-Date) -gt $grace) { break }
        Wait-WithEvents 1000
    }

    $codeText = if ($null -ne $code) { " (exit code $code)" } else { "" }
    if (-not (Test-AppStillInstalled $App)) {
        $note = if ($code -eq 3010 -or $code -eq 1641) { " A restart is needed to finish." } else { "" }
        Write-RemoveLine "$($App.Name) uninstalled.$note" $clrSuccess
        return "success"
    }
    $why = switch ($code) {
        1602    { " The uninstall was cancelled." }
        1603    { " The uninstaller hit a fatal error." }
        1618    { " Another installation is in progress; try again once it finishes." }
        default { "" }
    }
    Write-RemoveLine "ERROR: $($App.Name) is still installed after its uninstaller ran$codeText.$why"
    return "error"
}

# Target path of a .lnk shortcut (empty if it can't be read)
function Get-ShortcutTarget([string]$Lnk) {
    try {
        if (-not $Script:WshShell) { $Script:WshShell = New-Object -ComObject WScript.Shell }
        return $Script:WshShell.CreateShortcut($Lnk).TargetPath
    } catch { return $null }
}

# ── Force remove ──────────────────────────────────────────────────────────────
function Initialize-NativeFileHelper {
    if ('ACT.NativeFile' -as [type]) { return }
    Add-Type -Namespace ACT -Name NativeFile -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern bool MoveFileEx(string lpExistingFileName, string lpNewFileName, int dwFlags);
'@
}

# Deletes a folder; takes ownership if access is denied; anything still in
# use is scheduled for deletion at the next restart. Returns $true when the
# folder is gone or scheduled.
function Remove-FolderHard([string]$Folder) {
    if (-not (Test-SafeAppFolder $Folder)) { Write-RemoveLine "ERROR: Refusing to delete protected folder $Folder"; return $false }
    try { Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction Stop } catch {}
    if (-not (Test-Path -LiteralPath $Folder)) { Write-RemoveLine "Deleted $Folder"; return $true }

    $null = & takeown.exe /f "$Folder" /r /d y 2>&1
    $null = & icacls.exe "$Folder" /grant "*S-1-5-32-544:F" /t /c /q 2>&1
    try { Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction Stop } catch {}
    if (-not (Test-Path -LiteralPath $Folder)) { Write-RemoveLine "Deleted $Folder"; return $true }

    try {
        Initialize-NativeFileHelper
        $files = @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -File -ErrorAction SilentlyContinue)
        foreach ($f in $files) { [void][ACT.NativeFile]::MoveFileEx($f.FullName, $null, 4) }   # MOVEFILE_DELAY_UNTIL_REBOOT
        $dirs = @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -Directory -ErrorAction SilentlyContinue |
                  Sort-Object { $_.FullName.Length } -Descending)
        foreach ($d in $dirs) { [void][ACT.NativeFile]::MoveFileEx($d.FullName, $null, 4) }
        [void][ACT.NativeFile]::MoveFileEx($Folder, $null, 4)
        Write-RemoveLine "$($files.Count) file(s) in $Folder are in use and will be deleted at the next restart." $clrWarn
        return $true
    } catch {
        Write-RemoveLine "ERROR: Could not delete $Folder`: $($_.Exception.Message)"
        return $false
    }
}


# ── Finding a target ──────────────────────────────────────────────────────────
$Script:ArpCache  = $null; $Script:ArpCacheTime = [datetime]::MinValue
$Script:SvcCache  = $null; $Script:SvcCacheTime = [datetime]::MinValue
function Clear-RemoveCaches([switch]$Deep) {
    $Script:ArpCache = $null; $Script:SvcCache = $null; $Script:TraceDirCache = $null; $Script:PrefetchCache = $null
    if ($Deep) { $Script:DeepHits = $null }   # forget deep scan hits (nothing calls this today; Deep Scan replaces them)
}
$Script:RemoveEvidence = @{}   # target id -> list of "what was found" lines (Write-RemoveEvidence)

# Every Programs and Features entry (all hives, hidden ones included), cached
# for 30 seconds so one scan of the Remove tab reads the registry once.
function Get-ArpEntries {
    if ($Script:ArpCache -and ((Get-Date) - $Script:ArpCacheTime).TotalSeconds -lt 30) { return $Script:ArpCache }
    $list = [System.Collections.Generic.List[PSCustomObject]]::new()
    $roots = @(
        @{ Path = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall";             Scope = "all users" },
        @{ Path = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"; Scope = "all users, 32-bit" }
    )
    foreach ($h in (Get-LoadedUserHiveRoots)) {
        $who = if ($h -match 'HKEY_USERS\\(.+)$') { Get-SidUserName $Matches[1] } else { $Script:InteractiveUser }
        $roots += @{ Path = "$h\Software\Microsoft\Windows\CurrentVersion\Uninstall"; Scope = "user $who" }
    }
    foreach ($root in $roots) {
        foreach ($k in @(Get-ChildItem -LiteralPath $root.Path -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            $dn = "$($p.DisplayName)".Trim()
            if (-not $dn) { continue }
            if ($p.ParentKeyName -or $p.ParentDisplayName) { continue }          # updates / add-ons of another entry
            if ("$($p.ReleaseType)" -match '(?i)update|hotfix') { continue }
            $us  = "$($p.UninstallString)".Trim()
            $qus = "$($p.QuietUninstallString)".Trim()
            $code = $null
            if ($k.PSChildName -match '^\{[0-9A-Fa-f\-]{36}\}$' -and ("$($p.WindowsInstaller)" -eq "1" -or $us -match '(?i)msiexec')) { $code = $k.PSChildName }
            elseif ($us -match '(?i)msiexec' -and $us -match '(\{[0-9A-Fa-f\-]{36}\})') { $code = $Matches[1] }
            $loc = "$($p.InstallLocation)".Trim().Trim('"')
            if ($loc) { $loc = [Environment]::ExpandEnvironmentVariables($loc) }
            $list.Add([PSCustomObject]@{
                Kind                 = "Win32"
                Name                 = $dn
                Version              = "$($p.DisplayVersion)"
                Publisher            = "$($p.Publisher)".Trim()
                Scope                = $root.Scope
                KeyPath              = $k.PSPath
                UninstallString      = $us
                QuietUninstallString = $qus
                ProductCode          = $code
                IsInno               = ($k.PSChildName -like "*_is1" -or [bool]$p.'Inno Setup: AppId')
                InstallLocation      = $loc
                DisplayIcon          = "$($p.DisplayIcon)"
                SilentArgs           = $null
            })
        }
    }
    $Script:ArpCache = $list; $Script:ArpCacheTime = Get-Date
    return $list
}

function Get-ServiceList {
    if ($Script:SvcCache -and ((Get-Date) - $Script:SvcCacheTime).TotalSeconds -lt 30) { return $Script:SvcCache }
    $Script:SvcCache = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue)
    $Script:SvcCacheTime = Get-Date
    return $Script:SvcCache
}

# Profile folders of every user account on the PC
function Get-UserProfilePaths {
    $out = @()
    try {
        foreach ($k in Get-ChildItem "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList" -ErrorAction Stop) {
            if ($k.PSChildName -notmatch '^S-1-5-21-') { continue }
            $pp = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
            if ($pp) { $pp = [Environment]::ExpandEnvironmentVariables($pp); if (Test-Path -LiteralPath $pp) { $out += $pp } }
        }
    } catch {}
    $ip = Get-InteractiveProfilePath
    if ($ip -and $out -notcontains $ip) { $out += $ip }
    return @($out | Select-Object -Unique)
}

# The target's known folders that exist (wildcards allowed; %LOCALAPPDATA%
# and %APPDATA% are tried for every profile).
function Resolve-TargetFolders($Target) {
    $pf   = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $pf86 = ${env:ProgramFiles(x86)}; if (-not $pf86) { $pf86 = $pf }
    $patterns = @()
    foreach ($raw in @($Target.Folders)) {
        if (-not $raw) { continue }
        $p = $raw.Replace('%ProgramFiles(x86)%', $pf86).Replace('%ProgramFiles%', $pf).Replace('%ProgramData%', $env:ProgramData)
        if ($p -match '%LOCALAPPDATA%|%APPDATA%') {
            foreach ($prof in Get-UserProfilePaths) {
                $patterns += $p.Replace('%LOCALAPPDATA%', "$prof\AppData\Local").Replace('%APPDATA%', "$prof\AppData\Roaming")
            }
        } else { $patterns += $p }
    }
    $out = @()
    foreach ($pat in ($patterns | Select-Object -Unique)) {
        foreach ($d in @(Get-Item -Path $pat -Force -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer })) {
            if ((Test-SafeAppFolder $d.FullName) -and $out -notcontains $d.FullName) { $out += $d.FullName }
        }
    }
    return ,$out
}

# ── Deep scan ─────────────────────────────────────────────────────────────────
# Names and folders are easy to change, so the Remove tab also identifies
# programs by what they are. Once per Remove tab scan it checks every .exe/.msi
# in Program Files (both), ProgramData, all of C:\Users (every profile: AppData,
# Downloads, Desktop, Temp...), C:\Windows\Temp and other top-level folders on
# the system drive, plus every program that runs as a service, Run/RunOnce
# entry, Startup folder item, scheduled task or running process, wherever
# it lives. For each file it reads:
#   - the version info built into the file (ProductName, FileDescription,
#     OriginalFilename, InternalName), which stays the same when the file is
#     renamed, and the file name itself, matched against the target's FileRx
#   - the company that code-signed the file (and CompanyName), matched
#     against SignerRx. SignerRx is only set for vendors that make nothing else.
# Skipped: reparse points (no loops), cloud-only OneDrive files (reading them
# would download them), Store app storage, browser profile caches, WinSxS.
# It takes minutes, so it only runs from the Deep Scan button (Remove tab
# only); opening the tab or Scan System runs the quick checks alone. Hits are
# kept until the next Deep Scan, and every later scan or removal re-checks
# just those files (Test-Path), so they stay fast.
$Script:DeepHits    = $null   # target id -> list of hits (Path, Why, Source, Signer); $null until Deep Scan runs
$Script:DeepScanTime = $null
$Script:DeepSeen    = $null
$Script:DeepChecked = 0
$Script:DeepSkipRx  = '(?i)\\(WindowsApps|WinSxS|Package Cache|node_modules|\.git|\$Recycle\.Bin|System Volume Information)(\\|$)' +
                      '|\\AppData\\Local\\(Packages|Microsoft\\Windows)(\\|$)' +
                      '|\\(Google\\Chrome|Microsoft\\Edge|BraveSoftware\\Brave-Browser|Opera Software\\[^\\]+)\\User Data(\\|$)' +
                      '|\\Mozilla\\Firefox\\Profiles(\\|$)'

# Version info and signer of one file
function Get-ExeInfo([string]$Path) {
    $vi = $null
    try { $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path) } catch {}
    $signer = ""
    try {
        $c = [System.Security.Cryptography.X509Certificates.X509Certificate]::CreateFromSignedFile($Path)
        $signer = if ($c.Subject -match 'O="?([^",]+)') { $Matches[1] } elseif ($c.Subject -match 'CN="?([^",]+)') { $Matches[1] } else { $c.Subject }
    } catch {}
    return [PSCustomObject]@{
        Path         = $Path
        FileName     = [System.IO.Path]::GetFileNameWithoutExtension($Path)
        Product      = "$($vi.ProductName)".Trim()
        Description  = "$($vi.FileDescription)".Trim()
        Company      = "$($vi.CompanyName)".Trim()
        OriginalName = "$($vi.OriginalFilename)".Trim()
        InternalName = "$($vi.InternalName)".Trim()
        Signer       = $signer
    }
}

# One combined pattern of every FileRx / SignerRx, so most files (which match
# nothing) are ruled out with a few regex tests instead of one per target.
$Script:DeepAnyRx = $null
function Get-DeepAnyRx {
    if (-not $Script:DeepAnyRx) {
        $parts = foreach ($t in $Script:RemoveTargets) {
            foreach ($rx in @($t.FileRx, $t.SignerRx)) { if ($rx) { "(?:" + ($rx -replace '^\(\?i\)', '') + ")" } }
        }
        $Script:DeepAnyRx = New-Object System.Text.RegularExpressions.Regex(($parts -join "|"),
            ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Compiled))
    }
    return $Script:DeepAnyRx
}

# Which targets a file belongs to, and why
function Get-FileTargetMatch($Info) {
    $any = Get-DeepAnyRx
    $maybe = $false
    foreach ($fld in "Product", "Description", "OriginalName", "InternalName", "FileName", "Signer", "Company") {
        $v = $Info.$fld
        if ($v -and $any.IsMatch($v)) { $maybe = $true; break }
    }
    if (-not $maybe) { return @() }
    $out = @()
    foreach ($t in $Script:RemoveTargets) {
        $why = $null
        if ($t.FileRx) {
            foreach ($fld in "Product", "Description", "OriginalName", "InternalName", "FileName") {
                $v = $Info.$fld
                if ($v -and $v -match $t.FileRx) { $why = "$fld '$v'"; break }
            }
        }
        if (-not $why -and $t.SignerRx) {
            if ($Info.Signer -and $Info.Signer -match $t.SignerRx)       { $why = "signed by '$($Info.Signer)'" }
            elseif ($Info.Company -and $Info.Company -match $t.SignerRx) { $why = "company '$($Info.Company)'" }
        }
        if ($why) { $out += [PSCustomObject]@{ Id = $t.Id; Why = $why } }
    }
    return $out
}

function Add-DeepFile([string]$Path, [string]$Source) {
    if (-not $Path -or -not $Script:DeepSeen.Add($Path)) { return }
    $Script:DeepChecked++
    if ($Script:DeepChecked % 250 -eq 0) {
        $lblStatus.Text = "Deep scan: $($Script:DeepChecked) programs checked..."
        [System.Windows.Forms.Application]::DoEvents()
    }
    $info = if ($Path -match '(?i)\.msi$') {
        [PSCustomObject]@{ Path = $Path; FileName = [System.IO.Path]::GetFileNameWithoutExtension($Path); Product = ""; Description = ""
                           Company = ""; OriginalName = ""; InternalName = ""; Signer = "" }
    } else { Get-ExeInfo $Path }
    foreach ($m in (Get-FileTargetMatch $info)) {
        $Script:DeepHits[$m.Id].Add([PSCustomObject]@{ Path = $Path; Why = $m.Why; Source = $Source; Signer = $info.Signer })
    }
}

function Invoke-DeepScan {
    $Script:DeepHits = @{}
    foreach ($t in $Script:RemoveTargets) { $Script:DeepHits[$t.Id] = [System.Collections.Generic.List[PSCustomObject]]::new() }
    $Script:DeepSeen    = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $Script:DeepChecked = 0
    $started = Get-Date
    $lblStatus.Text = "Deep scan: looking through program files..."; $lblStatus.ForeColor = $clrWarn
    if ($txtOutput) {
        $txtOutput.SelectionColor = $clrSubtext
        $txtOutput.AppendText("Deep scan: checking every program file on $env:SystemDrive outside Windows, plus services, startup items, scheduled tasks and running programs...`r`n")
        [System.Windows.Forms.Application]::DoEvents()
    }

    # 1. Files
    $pf   = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $roots = @($pf, ${env:ProgramFiles(x86)}, $env:ProgramData, "$env:SystemDrive\Users", "$env:SystemRoot\Temp")
    $skipTop = @("Windows", "Program Files", "Program Files (x86)", "ProgramData", "Users", "`$Recycle.Bin", "System Volume Information",
                 "Recovery", "PerfLogs", "Config.Msi", "Documents and Settings", "`$WinREAgent", "`$Windows.~BT", "`$Windows.~WS", "OneDriveTemp")
    try {
        $sysRoot = New-Object System.IO.DirectoryInfo("$env:SystemDrive\")
        foreach ($d in $sysRoot.GetDirectories()) {
            if ($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($skipTop -notcontains $d.Name) { $roots += $d.FullName }
        }
        foreach ($f in $sysRoot.GetFiles()) { if ($f.Extension -match '(?i)^\.(exe|msi)$') { Add-DeepFile $f.FullName "file" } }
    } catch {}

    $cloudOnly = 0x1000 -bor 0x40000 -bor 0x400000   # Offline, RecallOnOpen, RecallOnDataAccess
    $stack = New-Object System.Collections.Generic.Stack[object]
    foreach ($r in ($roots | Where-Object { $_ } | Select-Object -Unique)) {
        if ([System.IO.Directory]::Exists($r)) { $stack.Push(@($r, 0)) }
    }
    while ($stack.Count -gt 0) {
        $item = $stack.Pop(); $dir = $item[0]; $depth = $item[1]
        if ($dir -match $Script:DeepSkipRx) { continue }
        $di = New-Object System.IO.DirectoryInfo($dir)
        try {
            foreach ($f in $di.EnumerateFiles()) {
                if ($f.Extension -notmatch '(?i)^\.(exe|msi)$') { continue }
                if ([int]$f.Attributes -band $cloudOnly) { continue }
                Add-DeepFile $f.FullName "file"
            }
        } catch {}
        if ($depth -ge 12) { continue }
        try {
            foreach ($sd in $di.EnumerateDirectories()) {
                if ($sd.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
                $stack.Push(@($sd.FullName, ($depth + 1)))
            }
        } catch {}
    }

    # 2. Everything that runs, wherever its program file is (including Windows)
    $lblStatus.Text = "Deep scan: checking services, startup items, tasks and running programs..."
    [System.Windows.Forms.Application]::DoEvents()
    foreach ($s in (Get-ServiceList)) {
        $exe = Get-CommandExePath "$($s.PathName)"
        if ($exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) { Add-DeepFile $exe "service $($s.Name)" }
    }
    $runKeys = @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run", "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce",
                 "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run", "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce")
    foreach ($h in (Get-LoadedUserHiveRoots)) {
        $runKeys += @("$h\Software\Microsoft\Windows\CurrentVersion\Run", "$h\Software\Microsoft\Windows\CurrentVersion\RunOnce")
    }
    foreach ($rk in $runKeys) {
        $key = Get-Item -LiteralPath $rk -ErrorAction SilentlyContinue
        if (-not $key) { continue }
        foreach ($vn in @($key.GetValueNames())) {
            $exe = Get-CommandExePath "$($key.GetValue($vn))"
            if ($exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) { Add-DeepFile $exe "startup entry '$vn'" }
        }
    }
    $startupDirs = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Startup")
    foreach ($prof in Get-UserProfilePaths) { $startupDirs += "$prof\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup" }
    foreach ($sd in $startupDirs) {
        foreach ($f in @(Get-ChildItem -LiteralPath $sd -Filter *.lnk -File -Force -ErrorAction SilentlyContinue)) {
            $exe = Get-ShortcutTarget $f.FullName
            if ($exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) { Add-DeepFile $exe "Startup folder item $($f.Name)" }
        }
    }
    try {
        foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
            foreach ($a in @($t.Actions)) {
                if (-not $a.Execute) { continue }
                $exe = Get-CommandExePath "$($a.Execute)"
                if ($exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) { Add-DeepFile $exe "scheduled task $($t.TaskPath)$($t.TaskName)" }
            }
        }
    } catch {}
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
        $path = $null; try { $path = $p.Path } catch {}
        if ($path) { Add-DeepFile $path "running process $($p.Name) (PID $($p.Id))" }
    }

    $secs = [math]::Round(((Get-Date) - $started).TotalSeconds)
    if ($txtOutput) {
        $txtOutput.SelectionColor = $clrSubtext
        $txtOutput.AppendText("Deep scan: checked $($Script:DeepChecked) program files in $secs s.`r`n")
    }
    Write-Log "Deep scan: $($Script:DeepChecked) files in $secs s"
    $Script:DeepScanTime = Get-Date
}

# Deep scan hits, or nothing before the first Deep Scan
function Get-DeepScanHits {
    if ($null -eq $Script:DeepHits) { return @{} }
    return $Script:DeepHits
}

# Lists everything found for each app after a Remove tab scan
function Write-RemoveEvidence {
    if (-not $txtOutput) { return }
    $found = @($Script:RemoveTargets | Where-Object { $Script:RemoveEvidence[$_.Id] -and $Script:RemoveEvidence[$_.Id].Count -gt 0 })
    $txtOutput.SelectionColor = $clrWarn
    $txtOutput.AppendText("The Remove tab is in BETA: check what it found before you apply, and report anything it misses or gets wrong.`r`n")
    $txtOutput.SelectionColor = $clrSubtext
    if ($Script:DeepScanTime) {
        $txtOutput.AppendText("Includes deep scan results from $($Script:DeepScanTime.ToString('h:mm tt')) (click Deep Scan to search again).`r`n")
    } else {
        $txtOutput.AppendText("Quick scan only. Click Deep Scan to also find renamed or hidden copies (takes a few minutes).`r`n")
    }
    $traced = @($Script:RemoveTargets | Where-Object { @($Script:RemoveTraces[$_.Id] | Where-Object { $_ }).Count -gt 0 })
    if ($traced.Count -gt 0) {
        $txtOutput.SelectionColor = $clrWarn
        $txtOutput.AppendText("`r`nTraces of past installs (check the yellow card and Apply to delete them):`r`n")
        foreach ($t in $traced) {
            $tr = @($Script:RemoveTraces[$t.Id] | Where-Object { $_ })
            $txtOutput.SelectionColor = $clrWarn
            $txtOutput.AppendText("  $($t.Name):`r`n")
            $txtOutput.SelectionColor = $clrText
            foreach ($line in ($tr | Select-Object -First 10)) { $txtOutput.AppendText("    - $($line.Text)`r`n") }
            if ($tr.Count -gt 10) { $txtOutput.AppendText("    ... and $($tr.Count - 10) more (see the log)`r`n") }
            foreach ($line in $tr) { Write-Log "Remove scan trace [$($t.Id)]: $($line.Text)" }
        }
    }
    if ($found.Count -eq 0) {
        $txtOutput.SelectionColor = $clrSuccess
        $txtOutput.AppendText("None of the listed apps are installed.`r`n")
        $txtOutput.ScrollToCaret()
        return
    }
    $txtOutput.SelectionColor = $clrWarn
    $txtOutput.AppendText("`r`nWhat was found:`r`n")
    foreach ($t in $found) {
        $ev = @($Script:RemoveEvidence[$t.Id])
        $txtOutput.SelectionColor = $clrWarn
        $txtOutput.AppendText("  $($t.Name):`r`n")
        $txtOutput.SelectionColor = $clrText
        foreach ($line in ($ev | Select-Object -First 12)) { $txtOutput.AppendText("    - $line`r`n") }
        if ($ev.Count -gt 12) { $txtOutput.AppendText("    ... and $($ev.Count - 12) more (see the log)`r`n") }
        foreach ($line in $ev) { Write-Log "Remove scan [$($t.Id)]: $line" }
    }
    $txtOutput.ScrollToCaret()
}

# ── Traces of past installs ───────────────────────────────────────────────────
# Folders that belong to an app but no longer hold a program (settings, logs,
# e.g. %APPDATA%\AnyDesk or UltraViewer's log folder) and Windows Prefetch
# entries (written each time a program runs) show an app was installed or run
# here before. They don't count as "found" and are never deleted (logs are
# kept as evidence); the card and the scan output list them.
# Folder names are matched against the target's FileRx (or Rx), one and two
# levels deep in Program Files, ProgramData and every profile's AppData
# (Local, Roaming, LocalLow), plus the target's own Folders.
$Script:TraceDirCache  = $null
$Script:PrefetchCache  = $null
$Script:RemoveTraces   = @{}   # target id -> list of traces (Kind, Path, Text)
$Script:RemoveState    = @{}   # target id -> installed | traces | clean (set by Scan-RemoveTarget)

function Get-TraceDirCandidates {
    if ($Script:TraceDirCache) { return $Script:TraceDirCache }
    $pf   = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $roots = @($pf, ${env:ProgramFiles(x86)}, $env:ProgramData)
    foreach ($prof in Get-UserProfilePaths) { $roots += @("$prof\AppData\Local", "$prof\AppData\Roaming", "$prof\AppData\LocalLow") }
    $list = [System.Collections.Generic.List[System.IO.DirectoryInfo]]::new()
    foreach ($r in ($roots | Where-Object { $_ } | Select-Object -Unique)) {
        if (-not [System.IO.Directory]::Exists($r)) { continue }
        try {
            foreach ($d1 in (New-Object System.IO.DirectoryInfo($r)).GetDirectories()) {
                if ($d1.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
                $list.Add($d1)
                try { foreach ($d2 in $d1.GetDirectories()) { if (-not ($d2.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { $list.Add($d2) } } } catch {}
            }
        } catch {}
    }
    $Script:TraceDirCache = $list
    return $list
}

function Get-PrefetchEntries {
    if ($Script:PrefetchCache) { return $Script:PrefetchCache }
    $Script:PrefetchCache = @(Get-ChildItem -LiteralPath "$env:SystemRoot\Prefetch" -Filter *.pf -File -ErrorAction SilentlyContinue |
        ForEach-Object { [PSCustomObject]@{ Exe = ($_.Name -replace '-[0-9A-F]{8}\.pf$', ''); LastRun = $_.LastWriteTime; Path = $_.FullName } })
    return $Script:PrefetchCache
}

function Test-FolderHasProgram([string]$Folder) {
    return @(Get-ChildItem -LiteralPath $Folder -Filter *.exe -File -Recurse -Depth 3 -Force -ErrorAction SilentlyContinue | Select-Object -First 1).Count -gt 0
}

# Traces for one target: objects with Kind (Folder / Prefetch), Path, Text
function Get-TargetTraces($Target, $Found) {
    $rx = if ($Target.FileRx) { $Target.FileRx } else { $Target.Rx }
    $lines = @()
    $dirs = @($Found.Folders | Where-Object { $Found.ProgramFolders -notcontains $_ })
    if ($rx) {
        foreach ($d in (Get-TraceDirCandidates)) {
            if ($d.Name -notmatch $rx) { continue }
            if ($dirs -contains $d.FullName -or $Found.ProgramFolders -contains $d.FullName) { continue }
            # a subfolder of one already listed adds nothing
            if (@($dirs | Where-Object { $d.FullName.StartsWith("$_\", [StringComparison]::OrdinalIgnoreCase) }).Count) { continue }
            if (-not [System.IO.Directory]::Exists($d.FullName) -or (Test-FolderHasProgram $d.FullName)) { continue }
            $dirs += $d.FullName
        }
    }
    foreach ($d in $dirs) {
        $when = ""; try { $when = (Get-Item -LiteralPath $d -Force -ErrorAction Stop).LastWriteTime.ToString("yyyy-MM-dd") } catch {}
        $lines += [PSCustomObject]@{ Kind = "Folder"; Path = $d
                                     Text = "Leftover folder (no program in it): $d" + $(if ($when) { " (last changed $when)" } else { "" }) }
    }
    $pfRx = if ($Target.ProcRx) { $Target.ProcRx } else { $rx }
    if ($pfRx) {
        foreach ($p in (Get-PrefetchEntries)) {
            $base = $p.Exe -replace '\.EXE$', ''
            if ($base -match $pfRx -or ($rx -and $base -match $rx)) { $lines += [PSCustomObject]@{ Kind = "Prefetch"; Path = $p.Path; Text = "Ran on this PC: $($p.Exe), last run $($p.LastRun.ToString('yyyy-MM-dd HH:mm')) (Windows Prefetch $($p.Path))" } }
        }
    }
    return $lines
}

function Find-RemoveTarget($Target) {
    $r = [PSCustomObject]@{ Entries = @(); Services = @(); Appx = @(); Capability = $false; Files = @()
                            Folders = @(); ProgramFolders = @(); Found = $false; Summary = ""; Evidence = @() }
    # Programs and Features: by name, by product name anywhere in the name, or by publisher
    $r.Entries = @(Get-ArpEntries | Where-Object {
        ($Target.Rx -and $_.Name -match $Target.Rx) -or ($Target.FileRx -and $_.Name -match $Target.FileRx) -or
        ($Target.SignerRx -and $_.Publisher -and $_.Publisher -match $Target.SignerRx)
    })
    if ($Target.SvcRx) { $r.Services = @(Get-ServiceList | Where-Object { $_.Name -match $Target.SvcRx -or $_.DisplayName -match $Target.SvcRx }) }
    foreach ($n in @($Target.Appx)) {
        if ($n) { $r.Appx += @(Get-AppxPackage -AllUsers -Name $n -ErrorAction SilentlyContinue) }
    }
    if ($Target.Capability) {
        try { $r.Capability = ((Get-WindowsCapability -Online -Name $Target.Capability -ErrorAction Stop).State -eq "Installed") } catch {}
    }
    $r.Folders = Resolve-TargetFolders $Target
    # A folder only counts as "installed" while it still holds a program;
    # settings folders left behind (e.g. %APPDATA%\AnyDesk) don't.
    $r.ProgramFolders = @($r.Folders | Where-Object {
        @(Get-ChildItem -LiteralPath $_ -Filter *.exe -File -Recurse -Depth 3 -Force -ErrorAction SilentlyContinue | Select-Object -First 1).Count -gt 0
    })
    # Deep scan: program files identified by version info / signer, anywhere
    $deep = Get-DeepScanHits
    $byPath = [ordered]@{}
    foreach ($h in @($deep[$Target.Id] | Where-Object { $_ })) {   # PS 5.1: @($null) has one item
        if (-not (Test-Path -LiteralPath $h.Path -PathType Leaf)) { continue }
        if ($byPath.Contains($h.Path)) { if ($h.Source -ne "file") { $byPath[$h.Path].Sources += $h.Source }; continue }
        $byPath[$h.Path] = [PSCustomObject]@{ Path = $h.Path; Why = $h.Why; Signer = $h.Signer; Sources = @($h.Source | Where-Object { $_ -ne "file" }) }
    }
    $r.Files = @($byPath.Values)

    $parts = @()
    if ($r.Entries.Count)  { $e = $r.Entries[0]; $parts += "$($e.Name) $($e.Version)".Trim() + $(if ($r.Entries.Count -gt 1) { " (+$($r.Entries.Count - 1) more)" } else { "" }) }
    if ($r.Services.Count) { $parts += "service " + (($r.Services | Select-Object -First 2 | ForEach-Object { $_.Name }) -join ", ") }
    if ($r.Appx.Count)     { $parts += "Store app" }
    if ($r.Capability)     { $parts += "Windows feature" }
    if ($r.ProgramFolders.Count -and -not $r.Entries.Count) { $parts += "folder $($r.ProgramFolders[0])" }
    if ($r.Files.Count -and -not $r.Entries.Count -and -not $r.ProgramFolders.Count) {
        $parts += "file $($r.Files[0].Path)" + $(if ($r.Files.Count -gt 1) { " (+$($r.Files.Count - 1) more)" } else { "" })
    }
    $r.Found   = $parts.Count -gt 0
    $r.Summary = $parts -join "; "

    $ev = @()
    foreach ($e in $r.Entries)  { $ev += "Installed app: $($e.Name) $($e.Version) ($($e.Scope))" }
    foreach ($sv in $r.Services) { $ev += "Service: $($sv.DisplayName) [$($sv.Name)] $($sv.PathName)" }
    foreach ($p in $r.Appx)     { $ev += "Store app: $($p.PackageFullName)" }
    if ($r.Capability)          { $ev += "Windows feature: $($Target.Capability)" }
    foreach ($fd in $r.ProgramFolders) { $ev += "Program folder: $fd" }
    foreach ($fi in $r.Files) {
        $how = if ($fi.Sources.Count) { "; " + (($fi.Sources | Select-Object -Unique) -join "; ") } else { "" }
        $ev += "File: $($fi.Path) ($($fi.Why)$how)"
    }
    $r.Evidence = $ev
    return $r
}

# All folders that belong to the target: its known folders plus the folders
# of its Programs and Features entries.
function Get-TargetFolders($Target, $Found) {
    $out = @($Found.Folders)
    foreach ($e in $Found.Entries) { foreach ($f in (Get-AppFolders $e)) { if ($out -notcontains $f) { $out += $f } } }
    return ,$out
}

function Scan-RemoveTarget([string]$Id) {
    $t = Get-RemoveTarget $Id
    if (-not $t) { return "error" }
    $f = Find-RemoveTarget $t
    $Script:RemoveFound[$Id] = $f.Summary
    $Script:RemoveEvidence[$Id] = $f.Evidence
    $Script:RemoveTraces[$Id]   = @(Get-TargetTraces $t $f | Where-Object { $_ })
    # installed -> red, checked (uninstall on Apply)
    # traces    -> yellow, unchecked (check + Apply deletes the leftovers)
    # clean     -> green, checked and greyed out (nothing to do)
    $Script:RemoveState[$Id] = if ($f.Found) { "installed" } elseif ($Script:RemoveTraces[$Id].Count -gt 0) { "traces" } else { "clean" }
    if ($Script:RemoveState[$Id] -eq "clean") { return "not-applied" } else { return "applied" }
}

function Stop-TargetProcesses($Target, [string[]]$Folders, [string[]]$Files = @()) {
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($p.Id -eq $PID) { continue }
        $hit = ($Target.ProcRx -and $p.Name -match $Target.ProcRx)
        if (-not $hit) {
            $path = $null; try { $path = $p.Path } catch {}
            $hit = ($path -and ((Test-PathInFolders $path $Folders) -or ($Files -contains $path)))
        }
        if (-not $hit) { continue }
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; Write-RemoveLine "Closed $($p.Name).exe" $clrSubtext } catch {}
    }
}

# True when a command line / path refers to one of the folders or files
function Test-RefersToTarget([string]$Text, [string[]]$Folders, [string[]]$Files) {
    if (-not $Text) { return $false }
    if (Test-PathInFolders $Text $Folders) { return $true }
    $t = [Environment]::ExpandEnvironmentVariables($Text).ToLowerInvariant()
    foreach ($f in @($Files)) { if ($f -and $t.Contains($f.ToLowerInvariant())) { return $true } }
    return $false
}

# ── Uninstall (Apply) ─────────────────────────────────────────────────────────
function Invoke-RemoveTarget([string]$Id) {
    if ($Script:RemoveState[$Id] -eq "traces") { return Remove-TargetTraces $Id }
    $t = Get-RemoveTarget $Id
    Clear-RemoveCaches
    $f = Find-RemoveTarget $t
    if (-not $f.Found) { Write-RemoveLine "$($t.Name) was not found; nothing to remove." $clrSubtext; return "success" }
    Write-RemoveLine "Found: $($f.Summary)" $clrSubtext
    $folders = Get-TargetFolders $t $f
    Stop-TargetProcesses $t $folders @($f.Files | ForEach-Object { $_.Path })

    foreach ($e in $f.Entries) {
        if (-not (Test-Path -LiteralPath $e.KeyPath)) { continue }   # already removed along with another entry
        if (-not $e.UninstallString -and -not $e.QuietUninstallString) {
            Write-RemoveLine "ERROR: '$($e.Name)' lists no uninstaller."
            continue
        }
        $e.SilentArgs = $t.SilentArgs
        Write-RemoveLine "Uninstalling $($e.Name) $($e.Version) ($($e.Scope))..."
        $null = Invoke-AppUninstaller $e $true
    }
    foreach ($pkg in $f.Appx) {
        Write-RemoveLine "Removing Store app $($pkg.Name) for all users..."
        try { Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop }
        catch { Write-RemoveLine "ERROR: $($_.Exception.Message)" }
    }
    if ($f.Capability) {
        Write-RemoveLine "Removing Windows feature $($t.Capability)..."
        try { $null = Remove-WindowsCapability -Online -Name $t.Capability -ErrorAction Stop }
        catch { Write-RemoveLine "ERROR: $($_.Exception.Message)" }
    }

    Wait-WithEvents 1000
    Clear-RemoveCaches
    $after = Find-RemoveTarget $t
    if (-not $after.Found) { Write-RemoveLine "$($t.Name) removed." $clrSuccess; return "success" }
    Write-RemoveLine "ERROR: $($t.Name) is still on this PC ($($after.Summary))."
    foreach ($line in ($after.Evidence | Select-Object -First 8)) { Write-RemoveLine "    - $line" $clrSubtext }
    return "error"
}

# ── Delete traces (checked yellow card + Apply) ──────────────────────────────
# Deletes the leftover folders and Prefetch entries the last scan listed for
# an app that is no longer installed. The user was warned this deletes logs.
function Remove-TargetTraces([string]$Id) {
    $t = Get-RemoveTarget $Id
    Clear-RemoveCaches
    $f = Find-RemoveTarget $t
    if ($f.Found) { Write-RemoveLine "ERROR: $($t.Name) is installed again ($($f.Summary)); scan and uninstall it first."; return "error" }
    $traces = @(Get-TargetTraces $t $f | Where-Object { $_ })
    if ($traces.Count -eq 0) { Write-RemoveLine "No traces of $($t.Name) left." $clrSubtext; return "success" }
    $ok = $true
    foreach ($tr in $traces) {
        if ($tr.Kind -eq "Folder") {
            if (-not (Test-SafeAppFolder $tr.Path)) { Write-RemoveLine "ERROR: Refusing to delete protected folder $($tr.Path)"; $ok = $false; continue }
            if (-not (Remove-FolderHard $tr.Path)) { $ok = $false }
        } else {
            try { Remove-Item -LiteralPath $tr.Path -Force -ErrorAction Stop; Write-RemoveLine "Deleted $($tr.Path)" }
            catch { Write-RemoveLine "ERROR: Could not delete $($tr.Path): $($_.Exception.Message)"; $ok = $false }
        }
    }
    Clear-RemoveCaches
    if ($ok) { Write-RemoveLine "Traces of $($t.Name) deleted." $clrSuccess; return "success" }
    return "error"
}

# ── Startup entries ───────────────────────────────────────────────────────────
# Run / RunOnce values (machine, 32-bit, every loaded user), Startup folder
# shortcuts (all profiles) and non-Microsoft scheduled tasks are removed when
# their name matches the target's Rx or they run something in its folders.
# Services matching SvcRx or running from its folders are deleted with
# -DeleteServices (force remove), otherwise stopped and set to Manual.
function Remove-TargetStartup($Target, [string[]]$Folders, [switch]$DeleteServices, [string[]]$Files = @()) {
    $rx = $Target.Rx
    $n = 0

    $runKeys = @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run", "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce",
                 "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run", "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce")
    foreach ($h in (Get-LoadedUserHiveRoots)) {
        $runKeys += @("$h\Software\Microsoft\Windows\CurrentVersion\Run", "$h\Software\Microsoft\Windows\CurrentVersion\RunOnce")
    }
    foreach ($rk in $runKeys) {
        $key = Get-Item -LiteralPath $rk -ErrorAction SilentlyContinue
        if (-not $key) { continue }
        foreach ($vn in @($key.GetValueNames())) {
            if (-not $vn) { continue }
            $data = "$($key.GetValue($vn))"
            if (-not (($rx -and $vn -match $rx) -or (Test-RefersToTarget $data $Folders $Files))) { continue }
            try {
                Remove-ItemProperty -LiteralPath $rk -Name $vn -Force -ErrorAction Stop
                # Settings > Apps > Startup keeps an on/off flag per value; drop it too
                $approved = ($rk -replace '\\WOW6432Node\\', '\') -replace '\\CurrentVersion\\Run(Once)?$', '\CurrentVersion\Explorer\StartupApproved\Run'
                Remove-ItemProperty -LiteralPath $approved -Name $vn -Force -ErrorAction SilentlyContinue
                Write-RemoveLine "Removed startup entry '$vn' ($($rk -replace '^.*::',''))"
                $n++
            } catch { Write-RemoveLine "ERROR: Could not remove startup entry '$vn': $($_.Exception.Message)" }
        }
    }

    $startupDirs = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Startup")
    foreach ($prof in Get-UserProfilePaths) { $startupDirs += "$prof\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup" }
    foreach ($sd in $startupDirs) {
        foreach ($f in @(Get-ChildItem -LiteralPath $sd -File -Force -ErrorAction SilentlyContinue)) {
            if ($f.Name -eq "desktop.ini") { continue }
            $target = if ($f.Extension -eq ".lnk") { Get-ShortcutTarget $f.FullName } else { $f.FullName }
            if (-not (($rx -and $f.BaseName -match $rx) -or (Test-RefersToTarget $target $Folders $Files))) { continue }
            try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; Write-RemoveLine "Removed Startup folder item $($f.FullName)"; $n++ }
            catch { Write-RemoveLine "ERROR: Could not remove $($f.FullName): $($_.Exception.Message)" }
        }
    }

    try {
        foreach ($t in @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskPath -notlike "\Microsoft\*" })) {
            $hit = ($rx -and $t.TaskName -match $rx)
            foreach ($a in @($t.Actions)) {
                if ((Test-RefersToTarget "$($a.Execute)" $Folders $Files) -or (Test-RefersToTarget "$($a.Arguments)" $Folders $Files)) { $hit = $true }
            }
            if (-not $hit) { continue }
            try {
                Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
                Write-RemoveLine "Removed scheduled task $($t.TaskPath)$($t.TaskName)"; $n++
            } catch { Write-RemoveLine "ERROR: Could not remove scheduled task $($t.TaskName): $($_.Exception.Message)" }
        }
    } catch {}

    $svcs = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {
        ($Target.SvcRx -and ($_.Name -match $Target.SvcRx -or $_.DisplayName -match $Target.SvcRx)) -or
        (Test-RefersToTarget "$($_.PathName)" $Folders $Files)
    })
    foreach ($svc in $svcs) {
        if ($DeleteServices) {
            try { Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue } catch {}
            $out = & sc.exe delete "$($svc.Name)" 2>&1
            if ($LASTEXITCODE -eq 0) { Write-RemoveLine "Deleted service $($svc.DisplayName) ($($svc.Name))"; $n++ }
            else { Write-RemoveLine "ERROR: Could not delete service $($svc.Name): $out" }
        } elseif ($svc.StartMode -eq "Auto") {
            try {
                Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue
                Set-Service -Name $svc.Name -StartupType Manual -ErrorAction Stop
                Write-RemoveLine "Service $($svc.DisplayName) stopped and set to Manual (no longer starts with Windows)"; $n++
            } catch { Write-RemoveLine "ERROR: Could not change service $($svc.Name): $($_.Exception.Message)" }
        }
    }
    if ($n -eq 0) { Write-RemoveLine "No startup entries found for $($Target.Name)." $clrSubtext }
    return $n
}

function Remove-TargetFromStartup([string]$Id) {
    $t = Get-RemoveTarget $Id
    $txtOutput.SelectionColor = $clrAccent
    $txtOutput.AppendText("`r`n-- Removing from startup: $($t.Name) --`r`n")
    $lblStatus.Text = "Removing from startup: $($t.Name)..."; $lblStatus.ForeColor = $clrWarn
    [System.Windows.Forms.Application]::DoEvents()
    Clear-RemoveCaches
    $f = Find-RemoveTarget $t
    $null = Remove-TargetStartup $t (Get-TargetFolders $t $f) -Files @($f.Files | ForEach-Object { $_.Path })
    return "success"
}

# ── Force remove ──────────────────────────────────────────────────────────────
function Remove-TargetForcibly([string]$Id) {
    $t = Get-RemoveTarget $Id
    $txtOutput.SelectionColor = $clrWarn
    $txtOutput.AppendText("`r`n-- Force removing: $($t.Name) --`r`n")
    $lblStatus.Text = "Force removing: $($t.Name)..."; $lblStatus.ForeColor = $clrWarn
    [System.Windows.Forms.Application]::DoEvents()
    Clear-RemoveCaches
    $f = Find-RemoveTarget $t
    $folders = Get-TargetFolders $t $f
    if ($folders.Count -eq 0 -and $f.Entries.Count -gt 0) {
        Write-RemoveLine "No program folder found (or it is in a protected location); its entries and startup items are still removed." $clrWarn
    }

    $files = @($f.Files | ForEach-Object { $_.Path })
    Stop-TargetProcesses $t $folders $files
    $null = Remove-TargetStartup $t $folders -DeleteServices -Files $files

    # Start menu and desktop shortcuts, for every profile
    $menuRoots = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs")
    $deskRoots = @("$env:PUBLIC\Desktop")
    foreach ($prof in Get-UserProfilePaths) {
        $menuRoots += "$prof\AppData\Roaming\Microsoft\Windows\Start Menu\Programs"
        $deskRoots += @("$prof\Desktop", "$prof\OneDrive\Desktop")
    }
    foreach ($r in ($menuRoots + $deskRoots)) {
        $recurse = $menuRoots -contains $r
        foreach ($l in @(Get-ChildItem -LiteralPath $r -Filter *.lnk -File -Recurse:$recurse -Force -ErrorAction SilentlyContinue)) {
            $target = Get-ShortcutTarget $l.FullName
            if (-not (($t.Rx -and $l.BaseName -match $t.Rx) -or (Test-RefersToTarget $target $folders $files))) { continue }
            try { Remove-Item -LiteralPath $l.FullName -Force -ErrorAction Stop; Write-RemoveLine "Removed shortcut $($l.FullName)" } catch {}
            $parent = Split-Path -Parent $l.FullName
            if ($recurse -and $parent -ne $r -and -not (Get-ChildItem -LiteralPath $parent -Force -ErrorAction SilentlyContinue)) {
                Remove-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Store app (also from the Windows image, so new users don't get it) and Windows feature
    foreach ($n in @($t.Appx)) {
        if (-not $n) { continue }
        try {
            foreach ($pp in @(Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { $_.DisplayName -eq $n })) {
                $null = Remove-AppxProvisionedPackage -Online -PackageName $pp.PackageName -AllUsers -ErrorAction Stop
                Write-RemoveLine "Removed $n from the Windows image."
            }
        } catch { Write-RemoveLine "ERROR: $($_.Exception.Message)" }
    }
    foreach ($pkg in $f.Appx) {
        try { Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop; Write-RemoveLine "Removed Store app $($pkg.Name)." }
        catch { Write-RemoveLine "ERROR: $($_.Exception.Message)" }
    }
    if ($f.Capability) {
        try { $null = Remove-WindowsCapability -Online -Name $t.Capability -ErrorAction Stop; Write-RemoveLine "Removed Windows feature $($t.Capability)." }
        catch { Write-RemoveLine "ERROR: $($_.Exception.Message)" }
    }

    # Only folders that still hold a program are deleted; data-only folders
    # (settings, logs) are left in place as a record and listed as traces.
    $folderFail = $false
    foreach ($folder in $folders) {
        if (-not (Test-Path -LiteralPath $folder)) { continue }
        if (-not (Test-FolderHasProgram $folder)) { Write-RemoveLine "Left $folder in place (no program in it, only data/logs)." $clrSubtext; continue }
        if (-not (Remove-FolderHard $folder)) { $folderFail = $true }
    }

    # Copies found by the deep scan outside those folders (renamed or
    # portable copies, installers in Downloads...). Only the file itself is
    # deleted, never the folder it sits in. Files signed by Microsoft are
    # left alone.
    foreach ($fi in $f.Files) {
        if (-not (Test-Path -LiteralPath $fi.Path -PathType Leaf)) { continue }
        if ($fi.Signer -match '(?i)^Microsoft') { Write-RemoveLine "Left $($fi.Path) alone (signed by Microsoft)." $clrWarn; continue }
        try { Remove-Item -LiteralPath $fi.Path -Force -ErrorAction Stop; Write-RemoveLine "Deleted $($fi.Path)" }
        catch {
            try {
                Initialize-NativeFileHelper
                if ([ACT.NativeFile]::MoveFileEx($fi.Path, $null, 4)) { Write-RemoveLine "$($fi.Path) is in use; it will be deleted at the next restart." $clrWarn }
                else { Write-RemoveLine "ERROR: Could not delete $($fi.Path)"; $folderFail = $true }
            } catch { Write-RemoveLine "ERROR: Could not delete $($fi.Path): $($_.Exception.Message)"; $folderFail = $true }
        }
    }

    foreach ($e in $f.Entries) {
        if (-not (Test-Path -LiteralPath $e.KeyPath)) { continue }
        try { Remove-Item -LiteralPath $e.KeyPath -Recurse -Force -ErrorAction Stop; Write-RemoveLine "Removed Programs and Features entry '$($e.Name)'." }
        catch { Write-RemoveLine "ERROR: Could not remove entry '$($e.Name)': $($_.Exception.Message)" }
    }

    Wait-WithEvents 500
    Clear-RemoveCaches
    $after = Find-RemoveTarget $t
    if (-not $after.Found) { Write-RemoveLine "$($t.Name) force removed." $clrSuccess; return "success" }
    $onlyFolders = -not ($after.Entries.Count -or $after.Services.Count -or $after.Appx.Count -or $after.Capability)
    if ($onlyFolders -and -not $folderFail) {
        Write-RemoveLine "$($t.Name) force removed; files that were in use are deleted at the next restart." $clrWarn
        return "success"
    }
    Write-RemoveLine "ERROR: $($t.Name) is still partly on this PC ($($after.Summary))."
    foreach ($line in ($after.Evidence | Select-Object -First 8)) { Write-RemoveLine "    - $line" $clrSubtext }
    return "error"
}

# =============================================================================
# TASK LIST  --  order controls display order in UI
# defaultEnabled only matters for tasks where scan always returns "not-applied"
# (e.g. MS Office).  All others are set by the startup scan.
# =============================================================================
function Get-TaskList {
    return @(
        # ── Browser Policies ──────────────────────────────────────────────────
        [PSCustomObject]@{ id="ublock_all_browsers";        name="Force Install uBlock Origin";          description="Force-installs uBlock Origin in Chrome, Edge and Brave, plus Firefox if installed. Opera has no policy support, so it gets a link to install it by hand"; group="Browser"; tab="optimize" },
        [PSCustomObject]@{ id="disable_chrome_reporter";    name="Block Chrome Software Reporter";       description="Prevents Chrome's software_reporter_tool.exe from running"; group="Browser"; tab="optimize" },
        [PSCustomObject]@{ id="disable_chrome_background";  name="Disable Chrome Background Mode";       description="Prevents Chrome from running in the background when closed"; group="Browser"; tab="optimize" },
        [PSCustomObject]@{ id="disable_edge_background";    name="Disable Edge Background Mode";         description="Prevents Edge from running in the background when closed";  group="Browser"; tab="optimize" },
        [PSCustomObject]@{ id="disable_chrome_notifications"; name="Disable Chrome Notifications";       description="Blocks Chrome from showing web push notifications";          group="Browser"; tab="optimize" },
        [PSCustomObject]@{ id="disable_edge_notifications";   name="Disable Edge Notifications";         description="Blocks Edge from showing web push notifications";            group="Browser"; tab="optimize" },
        # ── Software ──────────────────────────────────────────────────────────
        [PSCustomObject]@{ id="install_chrome";        name="Install Google Chrome";                   description="Installs Google Chrome via winget";                          group="Software" },
        [PSCustomObject]@{ id="install_acrobat";       name="Install Adobe Acrobat Reader";            description="Installs Adobe Acrobat Reader (64-bit) via winget";          group="Software" },
        [PSCustomObject]@{ id="install_vlc";           name="Install VLC Media Player";                description="Installs VLC via winget";                                    group="Software" },
        [PSCustomObject]@{ id="install_7zip";          name="Install 7-Zip";                           description="Installs 7-Zip via winget";                                  group="Software" },
        [PSCustomObject]@{ id="install_zoom";          name="Install Zoom";                            description="Installs Zoom via winget";                                   group="Software" },
        [PSCustomObject]@{ id="notepad_classic";       name="Notepad: Classic Behavior";               description="Sets Windows 11 Notepad to start a new session, open files in a new window, and turn off formatting, recent files, autocorrect, spell check and writing tools (AI). Close Notepad first."; group="Software"; win11Only=$true; tab="optimize" },
        [PSCustomObject]@{ id="install_pstools";       name="Install PsTools";                         description="Installs the Sysinternals PsTools suite (PsExec, PsKill, PsInfo...) via winget, on PATH for all users"; group="Software" },
        [PSCustomObject]@{ id="install_adwcleaner";    name="Install AdwCleaner (Optional)";           description="Installs Malwarebytes AdwCleaner (adware and junkware scanner) via winget (off by default)"; group="Software"; optional=$true },
        [PSCustomObject]@{ id="install_office";        name="Install Microsoft Office (Optional)";     description="Installs Microsoft Office via winget (off by default)";      group="Software"; noScan=$true; optional=$true },
        [PSCustomObject]@{ id="install_libreoffice";   name="Install LibreOffice (Optional)";          description="Installs LibreOffice, a free office suite, via winget (off by default)"; group="Software"; optional=$true },
        [PSCustomObject]@{ id="install_desktop_restore"; name="Install Desktop Restore (Optional)";    description="Installs Desktop Restore from midiox.com, which saves and restores desktop icon positions from the desktop right-click menu (off by default)"; group="Software"; optional=$true },
        # ── Taskbar & Explorer ────────────────────────────────────────────────
        [PSCustomObject]@{ id="taskbar_left_align";    name="Left Align Taskbar";                     description="Moves taskbar icons to the left (Windows 11 default is center)"; group="Taskbar"; hasHkcu=$true },
        [PSCustomObject]@{ id="search_box_icon";       name="Hide Taskbar Search";                    description="Hides the search box/icon from the taskbar (same as the Settings option); hides Cortana button";     group="Taskbar"; hasHkcu=$true },
        [PSCustomObject]@{ id="taskbar_never_combine"; name="Never Combine Taskbar Buttons";          description="Shows separate buttons for each window on the taskbar";      group="Taskbar"; hasHkcu=$true },
        [PSCustomObject]@{ id="notif_show_all_icons";  name="Always Show All Tray Icons";             description="Disables auto-hide in the notification area";                group="Taskbar"; hasHkcu=$true },
        [PSCustomObject]@{ id="hide_people_button";    name="Hide People Button from Taskbar";        description="Removes the People button from the taskbar";                 group="Taskbar"; hasHkcu=$true },
        [PSCustomObject]@{ id="disable_task_view";     name="Disable Task View Button";               description="Hides the Task View button from the taskbar";                group="Taskbar"; hasHkcu=$true },
        [PSCustomObject]@{ id="disable_widgets";       name="Remove Widgets";                         description="Removes the Widgets app (Windows Web Experience Pack), which also removes its taskbar button. Revert reinstalls it from the Microsoft Store"; group="Taskbar"; win11Only=$true; tab="optimize" },
        [PSCustomObject]@{ id="explorer_full_path";    name="Show Full Path in Title Bar";            description="Displays the full folder path in Explorer's title bar";      group="Explorer"; hasHkcu=$true },
        [PSCustomObject]@{ id="show_file_extensions";  name="Show File Extensions";                   description="Makes Explorer show extensions for all known file types";    group="Explorer"; hasHkcu=$true },
        [PSCustomObject]@{ id="explorer_ribbon";       name="Expand Explorer Ribbon";                 description="Keeps the Explorer ribbon expanded by default";              group="Explorer"; hasHkcu=$true },
        [PSCustomObject]@{ id="explorer_copy_dialog";  name="Expand Copy Dialog";                     description="Shows detailed progress in file copy/move dialogs";          group="Explorer"; hasHkcu=$true },
        # ── Start Menu ────────────────────────────────────────────────────────
        [PSCustomObject]@{ id="disable_start_recommended";  name="Disable Show Recommended Files in Start"; description="Turns off 'Show recommended files in Start, recent files in File Explorer, and items in Jump Lists'"; group="Start Menu"; win11Only=$true; hasHkcu=$true },
        [PSCustomObject]@{ id="disable_start_tip_recs";     name="Disable Tips, Shortcuts & New App Recs"; description="Turns off 'Show recommendations for tips, shortcuts, new apps, and more' in Start"; group="Start Menu"; win11Only=$true; hasHkcu=$true },
        [PSCustomObject]@{ id="disable_start_mobile";       name="Disable Show Mobile Device in Start";   description="Turns off 'Show mobile device in Start' (the Phone Link panel)"; group="Start Menu"; win11Only=$true; hasHkcu=$true },
        [PSCustomObject]@{ id="start_list_view";            name="Start Menu: Categories to List (25H2+)"; description="Switches the All apps section of Start from Category view to List view. Takes effect after Explorer restarts or you sign out (Windows 11 25H2 or later)"; group="Start Menu"; win11Only=$true; hasHkcu=$true },
        # ── Privacy & Telemetry ───────────────────────────────────────────────
        [PSCustomObject]@{ id="disable_resume";        name="Disable Cross-Device Resume";            description="Turns off the Win11 Resume / Phone Link handoff feature (IsResumeAllowed=0, IsOneDriveResumeAllowed=0) and the Resume button in Taskbar settings"; group="Privacy"; win11Only=$true; hasHkcu=$true; tab="optimize" },
        [PSCustomObject]@{ id="disable_win_tips";           name="Disable Windows Tips & Suggestions";    description="Turns off Get tips, tricks and suggestions notifications"; group="Privacy"; hasHkcu=$true },
        [PSCustomObject]@{ id="disable_start_suggestions";  name="Disable Start Menu App Suggestions";   description="Removes suggested apps from the Start menu";               group="Privacy"; hasHkcu=$true },
        [PSCustomObject]@{ id="disable_telemetry";          name="Disable Telemetry & DiagTrack";        description="Turns off optional diagnostic data (same as the Settings toggle) and disables the DiagTrack service"; group="Privacy"; tab="optimize" },
        [PSCustomObject]@{ id="update_semi_annual";         name="Updates: Semi-Annual Channel";         description="Sets Windows Update to Semi-Annual Channel (Targeted)";    group="Privacy" },
        # ── System ────────────────────────────────────────────────────────────
        # ── Backup ────────────────────────────────────────────────────────────
        [PSCustomObject]@{ id="enable_vss";                 name="Enable Volume Shadow Copy (C:)";       description="Sets VSS to Automatic, turns on System Protection for C:, and adds SYSTEM tasks for a daily restore point (10:00 PM) and a daily C: shadow copy (10:05 PM). Both run once right away"; group="Backup"; tab="optimize" },
        # ── Cleanup ───────────────────────────────────────────────────────────
        [PSCustomObject]@{ id="delete_temp_files";          name="Clear Temp Files (Optional)";          description="Deletes everything in the signed-in user's %TEMP% folder. Files in use are skipped. Runs each time it is checked and applied"; group="Cleanup"; noScan=$true; optional=$true; badge="Runs when applied (no scan)"; tab="optimize" },
        [PSCustomObject]@{ id="set_timezone_est";           name="Set Time Zone to Eastern (EST)";       description="Sets system time zone to Eastern Standard Time";            group="System" },
        [PSCustomObject]@{ id="power_high_performance";     name="High Performance (Optional)";          description="Switches to the High Performance power plan and turns off the disk sleep timeout"; group="System"; optional=$true },
        [PSCustomObject]@{ id="disable_hibernate";          name="No Hibernate (Optional)";              description="Turns off hibernation (removes hiberfil.sys; also turns off Fast Startup)"; group="System"; optional=$true }
    ) + @(Get-RemoveTaskEntries)   # Remove tab cards, built from $Script:RemoveTargets
}

# =============================================================================
# PATHS & LOGGING
# =============================================================================
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$StateFile = Join-Path $ScriptDir "task-state.json"
$LogFile   = Join-Path $ScriptDir "autoconfigtool.log"

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -Path $LogFile -Value "[$ts] [$Level] $Message"
}

# =============================================================================
# TASK DEFAULTS CONFIG FILE  (AutoConfigTool.ini next to this script)
# =============================================================================
# Every task is one of:
#   recommended  ticked by "Check Recommended" (Remove tab: ticked when found)
#   optional     left unticked by "Check Recommended"; name ends "(Optional)"
#   disabled     hidden: no card, never scanned or applied
# The built-in defaults are the ones in Get-TaskList (optional=$true means
# optional, otherwise recommended). If AutoConfigTool.ini exists next to this
# script, each task it lists uses the state given there instead; tasks it
# doesn't list keep their built-in default. Lines look like
#   install_zoom = optional
# AutoConfigTool.sample.ini is written next to the script with every task at
# its built-in default (rewritten whenever the task list changes), so copy it
# to AutoConfigTool.ini and edit that. Both files are per-computer: they are
# not in the repo and self-update leaves them alone.
$Script:TaskConfigFile   = Join-Path $ScriptDir "AutoConfigTool.ini"
$Script:TaskConfigSample = Join-Path $ScriptDir "AutoConfigTool.sample.ini"
$Script:TaskConfigLevels = @("recommended", "optional", "disabled")
$Script:TaskConfigNotes  = [System.Collections.Generic.List[string]]::new()   # problems, shown at startup
$Script:TaskConfigInfo   = ""                                                 # summary line, shown at startup

function Get-TaskDefaultLevel($Task) {
    if ($Task.PSObject.Properties["optional"] -and $Task.optional) { return "optional" }
    return "recommended"
}

# Writes AutoConfigTool.sample.ini listing every task at its built-in default,
# grouped by tab. Skipped when the file already has exactly this content.
function Write-TaskConfigSample($TaskList) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("; AutoConfigTool task defaults -- SAMPLE (rewritten by the tool, do not edit)")
    $lines.Add(";")
    $lines.Add("; To change which tasks are recommended, copy this file to AutoConfigTool.ini")
    $lines.Add("; in the same folder and edit that copy. Each line is:")
    $lines.Add(";     task_id = recommended | optional | disabled")
    $lines.Add(";   recommended  ticked by Check Recommended (Remove tab: ticked when found)")
    $lines.Add(";   optional     left unticked by Check Recommended")
    $lines.Add(";   disabled     hidden from the tool (not scanned or applied)")
    $lines.Add("; Tasks left out of AutoConfigTool.ini keep their built-in default, shown below.")
    $lines.Add("; Text after ; or # is a comment.")
    $tabs = @(@("config", "Configure"), @("optimize", "Optimize"), @("install", "Install"), @("remove", "Remove"))
    foreach ($tab in $tabs) {
        $inTab = @($TaskList | Where-Object { (Get-TaskTab $_) -eq $tab[0] })
        if (-not $inTab.Count) { continue }
        $lines.Add("")
        $lines.Add("[$($tab[1])]")
        $width = ($inTab | ForEach-Object { $_.id.Length } | Measure-Object -Maximum).Maximum
        foreach ($t in $inTab) {
            $label = $t.name -replace ' \(Optional\)$', ''
            $lines.Add(("{0} = {1,-11} ; {2}" -f $t.id.PadRight($width), (Get-TaskDefaultLevel $t), $label))
        }
    }
    $text = ($lines -join "`r`n") + "`r`n"
    if (Test-Path -LiteralPath $Script:TaskConfigSample) {
        $old = [System.IO.File]::ReadAllText($Script:TaskConfigSample)
        if ($old -eq $text) { return }
    }
    [System.IO.File]::WriteAllText($Script:TaskConfigSample, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# Reads AutoConfigTool.ini into id -> level. Bad lines are noted and skipped.
function Read-TaskConfig {
    $map = @{}
    if (-not (Test-Path -LiteralPath $Script:TaskConfigFile)) { return $map }
    try { $raw = @(Get-Content -LiteralPath $Script:TaskConfigFile -ErrorAction Stop) }
    catch { $Script:TaskConfigNotes.Add("Couldn't read AutoConfigTool.ini: $($_.Exception.Message)"); return $map }
    $n = 0
    foreach ($line in $raw) {
        $n++
        $l = ($line -replace '[;#].*$', '').Trim()
        if (-not $l -or $l -match '^\[.*\]$') { continue }
        if ($l -notmatch '^([^=]+)=(.*)$') { $Script:TaskConfigNotes.Add("Line ${n}: not 'task_id = state', ignored: $($line.Trim())"); continue }
        $id = $Matches[1].Trim().ToLower()
        $lv = $Matches[2].Trim().ToLower()
        if ($lv -notin $Script:TaskConfigLevels) {
            $Script:TaskConfigNotes.Add("Line ${n}: '$($Matches[2].Trim())' for $id isn't recommended, optional or disabled, ignored")
            continue
        }
        $map[$id] = $lv
    }
    return $map
}

# Get-TaskList with AutoConfigTool.ini applied: disabled tasks are dropped and
# each task's optional flag and "(Optional)" name suffix follow its state.
function Get-ConfiguredTaskList {
    $all = @(Get-TaskList)
    try { Write-TaskConfigSample $all } catch { Write-Log "Couldn't write AutoConfigTool.sample.ini: $($_.Exception.Message)" "WARN" }
    $cfg = Read-TaskConfig
    $known = @{}
    foreach ($t in $all) { $known[$t.id] = $true }
    foreach ($k in $cfg.Keys) {
        if (-not $known[$k]) { $Script:TaskConfigNotes.Add("Unknown task id '$k' ignored (see AutoConfigTool.sample.ini for the list)") }
    }
    $changed = 0; $hidden = 0
    $result = foreach ($t in $all) {
        $def = Get-TaskDefaultLevel $t
        $lv  = if ($cfg.ContainsKey($t.id)) { $cfg[$t.id] } else { $def }
        if ($lv -ne $def) { $changed++ }
        if ($lv -eq "disabled") { $hidden++; continue }
        if ($lv -ne $def) {
            $opt  = ($lv -eq "optional")
            $base = $t.name -replace ' \(Optional\)$', ''
            $t | Add-Member -NotePropertyName optional -NotePropertyValue $opt -Force
            $t.name = if ($opt) { "$base (Optional)" } else { $base }
            if (-not $opt) { $t.description = $t.description -replace ' \(off by default\)$', '' }
        }
        $t
    }
    if (Test-Path -LiteralPath $Script:TaskConfigFile) {
        $Script:TaskConfigInfo = "Task defaults from AutoConfigTool.ini: $changed changed from built-in ($hidden disabled)."
        Write-Log $Script:TaskConfigInfo
    }
    foreach ($note in $Script:TaskConfigNotes) { Write-Log "AutoConfigTool.ini: $note" "WARN" }
    return @($result)
}

# =============================================================================
# SELF-UPDATE  (from the main branch of the public GitHub repo)
# =============================================================================
# Lists every file at the root of the main branch and compares each with the
# copy next to this script (line endings ignored). If any differ or are
# missing, the user is offered the update; a new AutoConfigTool.ps1 is checked
# for PowerShell syntax errors first, the old copy of each file is kept as
# <name>.bak, and the tool restarts.
# No token is needed because the repository is public.
$Script:UpdateRepo   = "onedozencrabs/AutoConfigTool"
$Script:UpdateBranch = "main"
$Script:UpdateBase   = "https://raw.githubusercontent.com/$($Script:UpdateRepo)/$($Script:UpdateBranch)"
$Script:SelfPath     = $MyInvocation.MyCommand.Path

function Get-UpdateBytes {
    param([string]$Url, [int]$TimeoutMs = 10000)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {}
    # Query string sidesteps stale caches between the PC and GitHub
    $sep = if ($Url.Contains("?")) { "&" } else { "?" }
    $req = [System.Net.HttpWebRequest]::Create("$Url$($sep)nocache=$([DateTime]::UtcNow.Ticks)")
    $req.Timeout          = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.UserAgent        = "AutoConfigTool-Updater"
    $req.Headers.Add("Cache-Control", "no-cache")
    $resp = $req.GetResponse()
    try {
        $ms = New-Object System.IO.MemoryStream
        $resp.GetResponseStream().CopyTo($ms)
        return ,$ms.ToArray()
    } finally { $resp.Close() }
}

function ConvertTo-UpdateText {
    # Bytes -> text with BOM stripped and line endings unified, for comparing
    param([byte[]]$Bytes)
    $text = [System.Text.Encoding]::UTF8.GetString($Bytes)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    return ($text -replace "`r`n", "`n").TrimEnd()
}

function Get-UpdateFileList {
    # Names of every file at the root of the main branch, via the GitHub API.
    # Falls back to the two files the tool always ships with if the API can't
    # be reached (e.g. its unauthenticated rate limit is used up).
    param([int]$TimeoutMs = 10000)
    $names = @("AutoConfigTool.ps1", "AutoConfigTool.bat")
    try {
        $json  = [System.Text.Encoding]::UTF8.GetString(
            (Get-UpdateBytes "https://api.github.com/repos/$($Script:UpdateRepo)/contents?ref=$($Script:UpdateBranch)" $TimeoutMs))
        $items = $json | ConvertFrom-Json
        $names += @($items | Where-Object { $_.type -eq "file" } | ForEach-Object { $_.name })
    } catch {
        Write-Log "Update check: couldn't list files on GitHub, checking the main files only ($($_.Exception.Message))" "WARN"
    }
    # Root-level file names only; nothing that could point outside this folder
    return @($names | Where-Object { $_ -and $_ -notmatch '[\\/:]' -and $_ -notmatch '^\.' } | Select-Object -Unique)
}

function Get-UpdateInfo {
    # Compares every file on the main branch with the copy next to this script.
    # Returns @{ Status = "update" | "current" | "error"; Message; Files }
    # where Files is a list of @{ Name; Bytes } that differ or are missing here.
    param([int]$TimeoutMs = 10000)
    $info = @{ Status = "error"; Message = ""; Files = @() }
    if (-not $Script:SelfPath -or -not (Test-Path $Script:SelfPath)) {
        $info.Message = "Can't locate this script file on disk."
        return $info
    }
    $dir     = Split-Path -Parent $Script:SelfPath
    $selfName = Split-Path -Leaf $Script:SelfPath
    $changed = New-Object System.Collections.ArrayList

    foreach ($name in (Get-UpdateFileList $TimeoutMs)) {
        try {
            $remote = Get-UpdateBytes "$($Script:UpdateBase)/$name" $TimeoutMs
        } catch {
            if ($name -eq "AutoConfigTool.ps1") {
                $info.Message = "Couldn't reach GitHub: $($_.Exception.Message)"
                return $info
            }
            Write-Log "Update check: couldn't download $name ($($_.Exception.Message))" "WARN"
            continue
        }
        $localPath = if ($name -eq "AutoConfigTool.ps1") { $Script:SelfPath } else { Join-Path $dir $name }
        if (Test-Path -LiteralPath $localPath) {
            $same = (ConvertTo-UpdateText $remote) -ceq (ConvertTo-UpdateText ([System.IO.File]::ReadAllBytes($localPath)))
            if ($same) { continue }
        }
        if ($name -eq "AutoConfigTool.ps1") {
            # Sanity-check the new script before ever offering it
            $remoteText  = ConvertTo-UpdateText $remote
            $parseErrors = $null
            [void][System.Management.Automation.Language.Parser]::ParseInput($remoteText, [ref]$null, [ref]$parseErrors)
            if ($remoteText.Length -lt 1000 -or $remoteText -notmatch 'function Get-TaskList' -or
                ($parseErrors -and $parseErrors.Count -gt 0)) {
                $info.Message = "The version on GitHub failed validation, so it was not offered."
                return $info
            }
        }
        [void]$changed.Add(@{ Name = $name; Bytes = $remote })
    }

    if ($changed.Count -eq 0) {
        $info.Status = "current"; $info.Message = "Auto Config Tool is up to date."
        return $info
    }
    $info.Files   = @($changed)
    $info.Status  = "update"
    $info.Message = "A newer version is available on GitHub ($($Script:UpdateRepo), $($Script:UpdateBranch) branch). Changed: $(($changed | ForEach-Object { $_.Name }) -join ', ')."
    return $info
}

function Install-Update {
    # Writes every changed file next to this script, keeping the previous copy
    # of each as <name>.bak. The script itself goes first; if it fails nothing
    # else is touched. Returns $true on success.
    param($Info)
    $dir   = Split-Path -Parent $Script:SelfPath
    $files = @($Info.Files | Sort-Object { if ($_.Name -eq "AutoConfigTool.ps1") { 0 } else { 1 } })
    foreach ($f in $files) {
        $isSelf = $f.Name -eq "AutoConfigTool.ps1"
        $target = if ($isSelf) { $Script:SelfPath } else { Join-Path $dir $f.Name }
        $tmp    = "$target.new"
        try {
            if ($f.Name -match '\.(bat|cmd)$') {
                # cmd.exe wants CRLF line endings
                $text = ConvertTo-UpdateText $f.Bytes
                [System.IO.File]::WriteAllText($tmp, (($text -replace "`n", "`r`n") + "`r`n"), (New-Object System.Text.ASCIIEncoding))
            } else {
                [System.IO.File]::WriteAllBytes($tmp, $f.Bytes)
            }
            if (Test-Path -LiteralPath $target) {
                Copy-Item -LiteralPath $target -Destination "$target.bak" -Force -ErrorAction Stop
            }
            Move-Item -LiteralPath $tmp -Destination $target -Force -ErrorAction Stop
            Write-Log "Self-update: replaced $target."
        } catch {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            if ($isSelf) {
                Write-Log "Self-update failed: $($_.Exception.Message)" "ERROR"
                return $false
            }
            Write-Log "Self-update: couldn't update $target ($($_.Exception.Message))" "WARN"
        }
    }
    return $true
}

function Restart-AutoConfigTool {
    # This process is already elevated, so the new one is too (no UAC prompt)
    Start-Process -FilePath "powershell.exe" `
        -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$($Script:SelfPath)`"") `
        -WorkingDirectory (Split-Path -Parent $Script:SelfPath)
}

# =============================================================================
# STATE
# =============================================================================
function Load-State {
    if (Test-Path $StateFile) {
        try { return Get-Content $StateFile -Raw | ConvertFrom-Json }
        catch { Write-Log "Could not parse state file, starting fresh." "WARN" }
    }
    return [PSCustomObject]@{}
}

function Save-State([PSCustomObject]$State) {
    $State | ConvertTo-Json -Depth 5 | Set-Content $StateFile -Encoding UTF8
}

function Update-State([PSCustomObject]$State, [string]$TaskId, [hashtable]$Fields) {
    $existing = [PSCustomObject]@{}
    $prop = $State.PSObject.Properties[$TaskId]
    if ($prop) { $existing = $prop.Value }
    foreach ($kv in $Fields.GetEnumerator()) {
        $existing | Add-Member -NotePropertyName $kv.Key -NotePropertyValue $kv.Value -Force
    }
    $State | Add-Member -NotePropertyName $TaskId -NotePropertyValue $existing -Force
}

# =============================================================================
# SCAN / CHANGE DISPATCH
# =============================================================================
function Invoke-Scan {
    param([string]$TaskId, [bool]$NoScan = $false)
    if ($NoScan) { return "not-applied" }
    $fn = "Scan_$TaskId"
    if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
        Write-Log "No scan function: $fn" "WARN"; return "error"
    }
    try {
        $r = & $fn
        Write-Log "Scan [$TaskId]: $r"
        if ($r -in "applied","not-applied","error") { return $r }
        return "error"
    } catch {
        Write-Log "Scan [$TaskId] threw: $($_.Exception.Message)" "ERROR"
        return "error"
    }
}

function Invoke-Change {
    param(
        [string]$TaskId, [string]$TaskName, [string]$Action,
        [System.Windows.Forms.RichTextBox]$OutputBox,
        [System.Windows.Forms.Label]$StatusLabel
    )
    $prefix = if ($Action -eq "revert") { "Revert" } else { "Apply" }
    $fn     = "${prefix}_${TaskId}"
    $verb   = if ($Action -eq "revert") { "Reverting" } else { "Applying" }

    $OutputBox.SelectionColor = [System.Drawing.Color]::CornflowerBlue
    $OutputBox.AppendText("`r`n-- $verb`: $TaskName --`r`n")
    $OutputBox.SelectionColor = $clrText
    $StatusLabel.Text      = "$verb`: $TaskName..."
    $StatusLabel.ForeColor = $clrWarn
    [System.Windows.Forms.Application]::DoEvents()

    Write-Log "$verb`: $TaskId"

    if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
        $OutputBox.SelectionColor = $clrDanger
        $OutputBox.AppendText("No ${prefix}_ function found for: $TaskId`r`n")
        $OutputBox.SelectionColor = $clrText
        return "error"
    }
    try {
        $Script:HkcuCurrentTaskId = $TaskId
        $captured = & $fn *>&1
        $Script:HkcuCurrentTaskId = $null
        $result   = "success"
        foreach ($line in $captured) {
            $lineStr = "$line"
            if ($lineStr -in "success","error") { $result = $lineStr; continue }
            $OutputBox.SelectionColor = if ($lineStr -match "^ERROR") { $clrDanger } else { $clrText }
            $OutputBox.AppendText($lineStr + "`r`n")
        }
        Write-Log "$verb [$TaskId]: $result"
        $OutputBox.ScrollToCaret()
        return $result
    } catch {
        $Script:HkcuCurrentTaskId = $null
        $OutputBox.SelectionColor = $clrDanger
        $OutputBox.AppendText("ERROR: $($_.Exception.Message)`r`n")
        $OutputBox.SelectionColor = $clrText
        Write-Log "$verb [$TaskId] threw: $($_.Exception.Message)" "ERROR"
        return "error"
    }
}

# =============================================================================
# COLORS & FONTS
# =============================================================================
$clrBg      = [System.Drawing.Color]::FromArgb(18,  20,  30)
$clrPanel   = [System.Drawing.Color]::FromArgb(26,  30,  46)
$clrCard    = [System.Drawing.Color]::FromArgb(34,  39,  58)
$clrGroup   = [System.Drawing.Color]::FromArgb(22,  26,  40)
$clrBorder  = [System.Drawing.Color]::FromArgb(55,  65,  95)
$clrAccent  = [System.Drawing.Color]::FromArgb(80, 140, 255)
$clrText    = [System.Drawing.Color]::FromArgb(220, 225, 240)
$clrSubtext = [System.Drawing.Color]::FromArgb(130, 140, 170)
$clrSuccess = [System.Drawing.Color]::FromArgb( 80, 200, 130)
$clrWarn    = [System.Drawing.Color]::FromArgb(255, 195,  60)
$clrDanger  = [System.Drawing.Color]::FromArgb(255,  90,  90)
$clrUnknown = [System.Drawing.Color]::FromArgb( 90,  90, 120)

$fontMono   = New-Object System.Drawing.Font("Consolas", 9)
$fontLabel  = New-Object System.Drawing.Font("Segoe UI", 9)
$fontBold   = New-Object System.Drawing.Font("Segoe UI Semibold", 9)
$fontTitle  = New-Object System.Drawing.Font("Segoe UI", 14, [System.Drawing.FontStyle]::Bold)
$fontSmall  = New-Object System.Drawing.Font("Segoe UI", 7.5)
$fontGroup  = New-Object System.Drawing.Font("Segoe UI", 7.5, [System.Drawing.FontStyle]::Bold)

# =============================================================================
# CARD UI HELPERS
# =============================================================================
$CardControls  = @{}
$ScanResults   = @{}
$GroupControls = @{}   # groupKey -> @{ Header=panel; Checkbox=cb; Arrow=lbl; Cards=list; Collapsed=bool; Tab=tabKey; Name=groupName }
$TaskGroupKey  = @{}   # taskId   -> groupKey ("<tabKey>|<groupName>", or "" when the task has no group)

# Left-hand task tabs, in display order. A task picks its tab with an
# optional tab="config|optimize|install|remove" property; without one,
# install_* tasks go to Install and everything else to Configure.
$TabDefs = @(
    [PSCustomObject]@{ Key = "config";   Title = "Configure"; Empty = "No configuration tasks." }
    [PSCustomObject]@{ Key = "optimize"; Title = "Optimize";  Empty = "No optimization tasks yet." }
    [PSCustomObject]@{ Key = "install";  Title = "Install";   Empty = "No app install tasks." }
    [PSCustomObject]@{ Key = "remove";   Title = "Remove (Beta)"; Empty = "No app removal tasks." }
)
$TabScroll  = @{}   # tabKey -> scrolling panel holding that tab's cards
$TabButtons = @{}   # tabKey -> tab strip button
$Script:ActiveTab = "config"
$Script:ScannedTabs = @{}   # tabKey -> $true once that tab's tasks have been scanned
$Script:ScanBusy    = $false

function Get-TaskTab($Task) {
    if ($Task.PSObject.Properties["tab"] -and $Task.tab) { return $Task.tab }
    if ($Task.id -like "install_*") { return "install" }
    return "config"
}

# On the Remove tab "applied" means the app was found (it is what gets removed)
function Get-ScanColor([string]$r, [string]$Tab = "", [string]$TaskId = "") {
    if ($Tab -eq "remove") {
        if ($r -eq "error") { return $clrDanger }
        switch ($Script:RemoveState[($TaskId -replace '^remove_', '')]) {
            "installed" { return $clrDanger } "traces" { return $clrWarn } "clean" { return $clrSuccess } default { return $clrUnknown }
        }
    }
    switch ($r) {
        "applied"     { return $clrSuccess }
        "not-applied" { return $clrWarn    }
        "error"       { return $clrDanger  }
        "n/a"         { return $clrUnknown }
        default       { return $clrUnknown }
    }
}
function Get-ScanLabel([string]$r, [string]$Tab = "", [string]$TaskId = "") {
    if ($Tab -eq "remove") {
        if ($r -eq "error") { return "Scan error" }
        switch ($Script:RemoveState[($TaskId -replace '^remove_', '')]) {
            "installed" { return "Installed" } "traces" { return "Not installed, traces left" } "clean" { return "Not on this PC" } default { return "Not scanned yet" }
        }
    }
    switch ($r) {
        "applied"     { return "Active on this system" }
        "not-applied" { return "Not active"            }
        "error"       { return "Scan error"            }
        "n/a"         { return "Windows 11 only"       }
        default       { return "Not scanned yet"       }
    }
}
function Update-CardUI {
    param([string]$TaskId, [string]$ScanResult, [string]$LastChanged = "")
    $cc = $CardControls[$TaskId]
    if (-not $cc) { return }
    $color = Get-ScanColor $ScanResult $cc.Tab $TaskId
    $cc.Accent.BackColor      = $color
    $cc.StatusBadge.ForeColor = $color
    $cc.StatusBadge.Text      = Get-ScanLabel $ScanResult $cc.Tab $TaskId
    if ($LastChanged) {
        $cc.LastChanged.Text      = "Last changed: $LastChanged"
        $cc.LastChanged.ForeColor = $clrSubtext
    }
    if ($cc.Tab -eq "remove") {
        # Remove tab cards (checked = act on it):
        #   installed -> red,    checked (optional apps unchecked), uninstall on Apply
        #   traces    -> yellow, unchecked; check + Apply deletes the leftovers
        #   clean     -> green,  checked and greyed out, nothing to do
        $tid   = $TaskId -replace '^remove_', ''
        $state = if ($ScanResult -eq "error") { "error" } else { $Script:RemoveState[$tid] }
        $clean = ($state -eq "clean")
        $cc.Checkbox.Enabled = -not $clean
        if ($cc.NameLabel) { $cc.NameLabel.ForeColor = if ($clean) { $clrUnknown } else { $clrText } }
        switch ($state) {
            "installed" {
                $cc.StatusBadge.Text = "Installed: $($Script:RemoveFound[$tid])"
                $task = $Tasks | Where-Object { $_.id -eq $TaskId } | Select-Object -First 1
                $cc.Checkbox.Checked = -not (Test-TaskOptional $task)
            }
            "traces" {
                $n = @($Script:RemoveTraces[$tid] | Where-Object { $_ }).Count
                $cc.StatusBadge.Text = "Not installed, $n trace(s) left (check and Apply to delete them; see output)"
                $cc.Checkbox.Checked = $false
            }
            "clean" {
                $cc.StatusBadge.Text = "Not on this PC (no traces)"
                $cc.Checkbox.Checked = $true
            }
        }
    } else {
        if ($ScanResult -eq "applied")     { $cc.Checkbox.Checked = $true  }
        if ($ScanResult -eq "not-applied") { $cc.Checkbox.Checked = $false }
    }
    # Propagate to the group checkbox (Sync-GroupCheckboxFromItems defined below)
    if ($cc.Group) { Sync-GroupCheckboxFromItems -GroupName $cc.Group }
}

# Repositions every header and card in one tab after a collapse/expand.
# Only the tab that changed is laid out again; the other tabs are untouched.
function Refresh-CardPositions {
    param([string]$Tab)
    $pnl = $TabScroll[$Tab]
    if (-not $pnl) { return }
    $pnl.SuspendLayout()
    # Positions are relative to the visible area, so start from the current scroll offset
    $y = 4 + $pnl.AutoScrollPosition.Y
    $orderedGroups = $Tasks | Where-Object { $TaskGroupKey[$_.id] } |
                     ForEach-Object { $TaskGroupKey[$_.id] } | Select-Object -Unique
    foreach ($gk in $orderedGroups) {
        $gc = $GroupControls[$gk]
        if (-not $gc -or $gc.Tab -ne $Tab) { continue }
        $gc.Header.Location = New-Object System.Drawing.Point(2, $y)
        $y += $gc.Header.Height + 2
        if (-not $gc.Collapsed) {
            foreach ($c in $gc.Cards) {
                $c.Location = New-Object System.Drawing.Point(2, $y)
                $c.Visible  = $true
                $y += $c.Height + 6
            }
        } else {
            foreach ($c in $gc.Cards) { $c.Visible = $false }
        }
    }
    $pnl.AutoScrollMinSize = New-Object System.Drawing.Size(0, ($y - $pnl.AutoScrollPosition.Y))
    $pnl.ResumeLayout()
}

# Shows one tab's task list and highlights its button in the tab strip
function Select-TaskTab {
    param([string]$Tab)
    $Script:ActiveTab = $Tab
    foreach ($td in $TabDefs) {
        $btn = $TabButtons[$td.Key]
        $pnl = $TabScroll[$td.Key]
        if ($td.Key -eq $Tab) {
            if ($btnDeepScan) { $btnDeepScan.Visible = ($Tab -eq "remove"); $btnSelectAll.Visible = ($Tab -ne "remove") }
            $lblSubtitle.Text = if ($Tab -eq "remove") { "Checked = remove from this PC  " } else { "Checked = active on this system  " }
            $btn.BackColor = $clrAccent
            $btn.ForeColor = [System.Drawing.Color]::White
            $btn.FlatAppearance.BorderColor = $clrAccent
            $pnl.Visible = $true
            $pnl.BringToFront()
        } else {
            $btn.BackColor = $clrCard
            $btn.ForeColor = $clrSubtext
            $btn.FlatAppearance.BorderColor = $clrBorder
            $pnl.Visible = $false
        }
    }
    # Tabs not scanned at startup are scanned the first time they are opened
    if ($Form -and $Form.Visible) { Invoke-TabScanIfNeeded }
}

# Refreshes a group checkbox from the current checked state of its item checkboxes.
function Sync-GroupCheckboxFromItems {
    param([string]$GroupName)
    $gc = $GroupControls[$GroupName]
    if (-not $gc) { return }
    $taskIds = $VisibleTasks | Where-Object { $TaskGroupKey[$_.id] -eq $GroupName } |
               ForEach-Object { $_.id }
    $checkedCount = 0
    $total = 0
    foreach ($tid in $taskIds) {
        if ($CheckBoxes[$tid]) {
            $total++
            if ($CheckBoxes[$tid].Checked) { $checkedCount++ }
        }
    }
    $gcb = $gc.Checkbox
    $savedTag = $gcb.Tag   # preserve group name (or whatever was there)
    $gcb.Tag = "syncing"
    if     ($checkedCount -eq 0)      { $gcb.CheckState = [System.Windows.Forms.CheckState]::Unchecked     }
    elseif ($checkedCount -eq $total) { $gcb.CheckState = [System.Windows.Forms.CheckState]::Checked       }
    else                              { $gcb.CheckState = [System.Windows.Forms.CheckState]::Indeterminate }
    $gcb.Tag = $savedTag   # restore (keeps group name intact for CheckedChanged handler)
}

# =============================================================================
# LOAD DATA
# =============================================================================
$Tasks = Get-ConfiguredTaskList   # Get-TaskList with AutoConfigTool.ini applied
$State = Load-State

# =============================================================================
# COMMAND LINE (SILENT) MODE
# =============================================================================
# Runs tasks without opening the window, for example:
#   AutoConfigTool.ps1 /Configure /Install:All
#   AutoConfigTool.ps1 --alltabs recommended
# Switches can start with /, - or --; a mode can follow after :, = or a space.
#   /Configure /Optimize /Install /Remove   run that tab
#   /AllTabs                                run all four tabs
#   :Recommended (default) or :All          which items on the tab to run
#   /ScanOnly                               only report each item's state
#   /Help or /?                             show this help
# Recommended follows AutoConfigTool.ini (see TASK DEFAULTS CONFIG FILE);
# disabled items are never run. Only Apply is run: nothing is reverted or
# uninstalled, except that the Remove tab uninstalls the apps it finds
# (recommended: installed apps that aren't optional; all: every app found,
# and deletes the leftover traces of apps no longer installed). There are no
# prompts: the switches are the confirmation. Output goes to the console and
# to autoconfigtool.log. Exit code: 0 done, 1 something failed, 2 bad switch.
$Script:CliTabNames = [ordered]@{ configure = "config"; config = "config"; optimize = "optimize"; install = "install"; remove = "remove" }
$Script:CliTabTitles = @{ config = "Configure"; optimize = "Optimize"; install = "Install"; remove = "Remove" }

# Turns the script's arguments into @{ Tabs = [ordered]tab->mode; ScanOnly; Help; Errors }.
# Returns $null when there are no arguments (normal window mode).
function ConvertFrom-CliArgs([object[]]$ArgList) {
    if (-not $ArgList -or $ArgList.Count -eq 0) { return $null }
    $r = [PSCustomObject]@{ Tabs = [ordered]@{}; ScanOnly = $false; Help = $false; Errors = [System.Collections.Generic.List[string]]::new() }
    $modes = @("recommended", "all")
    $i = 0
    while ($i -lt $ArgList.Count) {
        $a = "$($ArgList[$i])".Trim(); $i++
        if (-not $a) { continue }
        if ($a -notmatch '^(--?|/)([A-Za-z?]+)(?:[:=](.*))?$') { $r.Errors.Add("Not a switch: $a"); continue }
        $name = $Matches[2].ToLower()
        $mode = if ($Matches[3]) { $Matches[3].Trim().ToLower() } else { $null }
        # A mode can also be the next argument (e.g. --install all)
        if (-not $mode -and $i -lt $ArgList.Count -and "$($ArgList[$i])".ToLower() -in $modes) { $mode = "$($ArgList[$i])".ToLower(); $i++ }
        if ($mode -eq "rec") { $mode = "recommended" }
        switch -Regex ($name) {
            '^(help|h|\?)$' { $r.Help = $true; continue }
            '^(scanonly|scan)$' { $r.ScanOnly = $true; continue }
            '^(alltabs|everything)$' {
                if ($mode -and $mode -notin $modes) { $r.Errors.Add("/$($Matches[0]): '$mode' isn't Recommended or All"); break }
                foreach ($k in @("config", "optimize", "install", "remove")) { $r.Tabs[$k] = if ($mode) { $mode } else { "recommended" } }
                continue
            }
            default {
                if (-not $Script:CliTabNames.Contains($name)) { $r.Errors.Add("Unknown switch: $a"); break }
                if ($mode -and $mode -notin $modes) { $r.Errors.Add("${a}: '$mode' isn't Recommended or All"); break }
                $r.Tabs[$Script:CliTabNames[$name]] = if ($mode) { $mode } else { "recommended" }
            }
        }
    }
    return $r
}

function Show-CliHelp {
    Write-Host @"
AutoConfigTool command line (runs without opening the window)

  AutoConfigTool.ps1 [/Configure[:mode]] [/Optimize[:mode]] [/Install[:mode]] [/Remove[:mode]]
  AutoConfigTool.ps1 /AllTabs[:mode]
  AutoConfigTool.ps1 /ScanOnly /AllTabs

  mode is Recommended (the default) or All. Switches can start with /, - or --
  and the mode can follow after :, = or a space (e.g. --install all).

  Recommended  items marked recommended (AutoConfigTool.ini can change which)
  All          every item on the tab that isn't disabled
  /ScanOnly    report each item's state and change nothing
  /Remove      uninstalls the apps found; /Remove:All also uninstalls optional
               apps and deletes leftover traces (logs) of removed ones

Items already in place are skipped; nothing is reverted or uninstalled
otherwise. Output also goes to autoconfigtool.log. Exit code 0 = done,
1 = something failed, 2 = bad switch.
"@
}

# Console output. Functions shared with the window write to $txtOutput, so in
# this mode it is a RichTextBox that is never shown; new text in it is copied
# to the console (and the log) after each step.
$Script:CliPrinted = 0
$Script:CliPartial = ""
function Write-CliLine([string]$Text, [string]$Color = "") {
    if (-not $Color) { $Color = if ($Text -match '^\s*ERROR') { "Red" } elseif ($Text -match '^\s*WARN') { "Yellow" } else { "Gray" } }
    Write-Host $Text -ForegroundColor $Color
    if ($Text.Trim()) { Write-Log "Console: $Text" }
}
function Sync-CliOutput([switch]$Final) {
    if (-not $txtOutput) { return }
    $t = $txtOutput.Text
    if ($t.Length -gt $Script:CliPrinted) {
        $buf = $Script:CliPartial + $t.Substring($Script:CliPrinted)
        $Script:CliPrinted = $t.Length
        $parts = $buf -split "\r?\n"
        for ($k = 0; $k -lt $parts.Count - 1; $k++) { Write-CliLine $parts[$k] }
        $Script:CliPartial = $parts[-1]
    }
    if ($Final -and $Script:CliPartial) { Write-CliLine $Script:CliPartial; $Script:CliPartial = "" }
    if (-not $Script:CliPartial -and $Script:CliPrinted -gt 0) { $Script:CliPrinted = 0; $txtOutput.Clear() }
}

# Scans the given tasks the same way the window does (HKCU reads batched into
# one de-elevated process). Fills $ScanResults and returns nothing.
function Invoke-CliScan($TaskSet) {
    if (@($TaskSet | Where-Object { (Get-TaskTab $_) -eq "remove" }).Count) { Clear-RemoveCaches }
    $directHkcu = Test-HkcuDirectRead
    $hkcu = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($task in $TaskSet) {
        if ($task.PSObject.Properties["noScan"] -and $task.noScan) { $ScanResults[$task.id] = "not-applied"; continue }
        if ($task.PSObject.Properties["hasHkcu"] -and $task.hasHkcu -and -not $directHkcu) { $hkcu.Add($task); continue }
        $ScanResults[$task.id] = Invoke-Scan -TaskId $task.id
    }
    if ($hkcu.Count) {
        Start-HkcuBatch
        foreach ($task in $hkcu) { $null = Invoke-Scan -TaskId $task.id }
        Stop-HkcuBatch -OutputBox $txtOutput -ProgressVerb "Reading"
        foreach ($task in $hkcu) { $ScanResults[$task.id] = Invoke-Scan -TaskId $task.id }
        Reset-HkcuBatch
    }
    Sync-CliOutput
    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    foreach ($task in $TaskSet) { Update-State $State $task.id @{ ScanResult = $ScanResults[$task.id]; LastScan = $stamp } }
}

function Get-CliStateText($Task) {
    $r = $ScanResults[$Task.id]
    if ((Get-TaskTab $Task) -eq "remove") {
        switch ($Script:RemoveState[($Task.id -replace '^remove_', '')]) {
            "installed" { return "installed" }
            "traces"    { return "not installed, traces left" }
            "clean"     { return "not on this PC" }
        }
    }
    switch ($r) { "applied" { "active" } "not-applied" { "not active" } "error" { "scan error" } default { "$r" } }
}

function Invoke-CliRun($Opts) {
    Write-Log "Command line: $($Script:CliRawArgs -join ' ')"
    $osLabel = "Windows $($Script:OsInfo.Major) (build $($Script:OsBuild))"
    Write-CliLine "AutoConfigTool command line run on $env:COMPUTERNAME ($osLabel)" "Cyan"
    if ($Script:TaskConfigInfo) { Write-CliLine $Script:TaskConfigInfo }
    foreach ($note in $Script:TaskConfigNotes) { Write-CliLine "WARNING: AutoConfigTool.ini: $note" "Yellow" }

    $legacy = @(Remove-LegacyPolicyValues)
    if ($legacy.Count) {
        Write-CliLine "Removed $($legacy.Count) policy setting(s) left by an older version of this tool:" "Yellow"
        foreach ($l in $legacy) { Write-CliLine "  - $l" }
    }

    # Pick the tasks: tab order, then each tab's mode
    $picked = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($tab in @("config", "optimize", "install", "remove")) {
        if (-not $Opts.Tabs.Contains($tab)) { continue }
        foreach ($task in $Tasks) {
            if ((Get-TaskTab $task) -ne $tab) { continue }
            if ($task.PSObject.Properties["win11Only"] -and $task.win11Only -and -not $Script:Is_Win11) { continue }
            if ($Opts.Tabs[$tab] -eq "recommended" -and (Test-CliTaskOptional $task)) { continue }
            $picked.Add($task)
        }
    }
    $desc = ($Opts.Tabs.Keys | ForEach-Object { "$($Script:CliTabTitles[$_]) ($($Opts.Tabs[$_]))" }) -join ", "
    Write-CliLine "Tabs: $desc. $($picked.Count) item(s) picked." "Cyan"
    if (-not $picked.Count) { return 0 }

    Write-CliLine ""
    Write-CliLine "Scanning..." "Cyan"
    Invoke-CliScan $picked
    $toApply = [System.Collections.Generic.List[PSCustomObject]]::new()
    $failCount = 0
    foreach ($task in $picked) {
        $tab = Get-TaskTab $task
        $r   = $ScanResults[$task.id]
        $st  = Get-CliStateText $task
        $act = $false
        if ($r -eq "error") { $failCount++ }
        elseif ($tab -eq "remove") {
            $rs  = $Script:RemoveState[($task.id -replace '^remove_', '')]
            $act = ($rs -eq "installed") -or ($rs -eq "traces" -and $Opts.Tabs["remove"] -eq "all")
        }
        elseif ($task.PSObject.Properties["noScan"] -and $task.noScan) { $act = $true; $st = "runs each time" }
        else { $act = ($r -ne "applied") }
        $line = "  [{0}] {1}: {2}{3}" -f $Script:CliTabTitles[$tab], $task.name, $st, $(if ($act -and -not $Opts.ScanOnly) { "  -> will apply" } else { "" })
        Write-CliLine $line $(if ($r -eq "error") { "Red" } elseif ($act) { "Yellow" } else { "Green" })
        if ($act) { $toApply.Add($task) }
    }
    if ($Opts.ScanOnly) {
        Save-State $State
        Write-CliLine ""
        Write-CliLine "Scan only: $($toApply.Count) item(s) would be applied, nothing changed." "Cyan"
        return $(if ($failCount) { 1 } else { 0 })
    }
    if (-not $toApply.Count) {
        Save-State $State
        Write-CliLine ""
        Write-CliLine "Nothing to do: every picked item is already in place." "Green"
        return $(if ($failCount) { 1 } else { 0 })
    }

    # Apply, with HKCU writes queued and flushed in one de-elevated process
    # like the window's Apply Changes does.
    Start-HkcuWriteDefer
    $provisional = @{}
    $okCount = 0
    $n = 0
    foreach ($task in $toApply) {
        $n++
        Write-CliLine ""
        Write-CliLine "-- Applying $n of $($toApply.Count): $($task.name) --" "Cyan"
        Write-Log "Applying: $($task.id)"
        $result = "error"
        $fn = "Apply_$($task.id)"
        if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) {
            Write-CliLine "ERROR: No Apply_ function found for: $($task.id)"
        } else {
            try {
                $Script:HkcuCurrentTaskId = $task.id
                $captured = & $fn *>&1
                $result = "success"
                foreach ($line in $captured) {
                    Sync-CliOutput
                    $s = "$line"
                    if ($s -in "success", "error") { $result = $s; continue }
                    Write-CliLine $s
                }
            } catch {
                Write-CliLine "ERROR: $($_.Exception.Message)"
                $result = "error"
            }
            $Script:HkcuCurrentTaskId = $null
        }
        Sync-CliOutput
        Write-Log "Apply [$($task.id)]: $result"
        if ($result -eq "success") {
            Update-State $State $task.id @{ LastChanged = (Get-Date -Format "yyyy-MM-dd HH:mm:ss"); LastAction = "applied" }
            $provisional[$task.id] = $task.name
            $okCount++
        } else { $failCount++ }
    }
    Stop-HkcuBatch -OutputBox $txtOutput -ProgressVerb "Applying"
    Sync-CliOutput
    foreach ($tid in @(Get-HkcuFailedTaskIds)) {
        if (-not $tid -or -not $provisional.ContainsKey($tid)) { continue }
        Write-CliLine "ERROR: $($provisional[$tid]) reported success but one or more registry changes failed (see the log)."
        Update-State $State $tid @{ LastAction = "error" }
        $okCount--; $failCount++
    }
    Reset-HkcuBatch
    Save-State $State

    Write-CliLine ""
    Write-CliLine "Verifying..." "Cyan"
    Invoke-CliScan $toApply
    foreach ($task in $toApply) {
        $r = $ScanResults[$task.id]
        $noScan = $task.PSObject.Properties["noScan"] -and $task.noScan
        $done = if ((Get-TaskTab $task) -eq "remove") { $r -eq "not-applied" } else { $noScan -or $r -eq "applied" }
        Write-CliLine ("  {0}: {1}" -f $task.name, $(if ($noScan) { "ran" } else { Get-CliStateText $task })) $(if ($done) { "Green" } else { "Yellow" })
    }
    Save-State $State
    $summary = "Done: $okCount change(s) made"
    if ($failCount) { $summary += ", $failCount failed" }
    Write-CliLine ""
    Write-CliLine $summary $(if ($failCount) { "Yellow" } else { "Green" })
    return $(if ($failCount) { 1 } else { 0 })
}

function Test-CliTaskOptional($Task) { return [bool]($Task.PSObject.Properties["optional"] -and $Task.optional) }

$Script:CliRawArgs = @($args)
$Script:CliOpts = ConvertFrom-CliArgs $Script:CliRawArgs
if ($Script:CliOpts) {
    $code = 0
    if ($Script:CliOpts.Errors.Count) {
        foreach ($e in $Script:CliOpts.Errors) { Write-Host "ERROR: $e" -ForegroundColor Red }
        Write-Host ""
        Show-CliHelp
        $code = 2
    } elseif ($Script:CliOpts.Help -or $Script:CliOpts.Tabs.Count -eq 0) {
        Show-CliHelp
        $code = $(if ($Script:CliOpts.Help) { 0 } else { 2 })
    } else {
        $txtOutput = New-Object System.Windows.Forms.RichTextBox   # never shown; see Sync-CliOutput
        try { $code = [int](@(Invoke-CliRun $Script:CliOpts)[-1]) }   # last value is the exit code
        catch { Write-CliLine "ERROR: $($_.Exception.Message)"; Write-Log "Command line run threw: $($_.Exception.Message)" "ERROR"; $code = 1 }
        Sync-CliOutput -Final
    }
    exit $code
}

# =============================================================================
# MAIN FORM
# =============================================================================
$Form = New-Object System.Windows.Forms.Form
$Form.Text            = "Auto Config Tool"
$Form.ClientSize      = New-Object System.Drawing.Size(960, 700)
$Form.MinimumSize     = New-Object System.Drawing.Size(820, 560)
$Form.BackColor       = $clrBg
$Form.ForeColor       = $clrText
$Form.Font            = $fontLabel
$Form.StartPosition   = "CenterScreen"
$Form.FormBorderStyle = "Sizable"

$root = New-Object System.Windows.Forms.TableLayoutPanel
$root.Dock        = "Fill"
$root.ColumnCount = 1
$root.RowCount    = 3
$root.BackColor   = $clrBg
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 60)))  | Out-Null
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100))) | Out-Null
$root.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 30)))  | Out-Null
$root.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100))) | Out-Null
$Form.Controls.Add($root)

# ── Header ────────────────────────────────────────────────────────────────────
$pnlHeader = New-Object System.Windows.Forms.Panel
$pnlHeader.Dock      = "Fill"
$pnlHeader.BackColor = $clrPanel
$root.Controls.Add($pnlHeader, 0, 0)

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text      = "  Auto Config Tool"
$lblTitle.Font      = $fontTitle
$lblTitle.ForeColor = $clrText
$lblTitle.Dock      = "Fill"
$lblTitle.TextAlign = "MiddleLeft"
$pnlHeader.Controls.Add($lblTitle)

$lblSubtitle = New-Object System.Windows.Forms.Label
$lblSubtitle.Text      = "Checked = active on this system  "
$lblSubtitle.Font      = $fontSmall
$lblSubtitle.ForeColor = $clrSubtext
$lblSubtitle.Dock      = "Right"
$lblSubtitle.Width     = 220
$lblSubtitle.TextAlign = "MiddleRight"
$pnlHeader.Controls.Add($lblSubtitle)

$pnlUpdate = New-Object System.Windows.Forms.Panel
$pnlUpdate.Dock    = "Right"
$pnlUpdate.Width   = 150
$pnlUpdate.Padding = New-Object System.Windows.Forms.Padding(0, 14, 12, 14)
$pnlHeader.Controls.Add($pnlUpdate)

$btnUpdate = New-Object System.Windows.Forms.Button
$btnUpdate.Text      = "Check for Updates"
$btnUpdate.Dock      = "Fill"
$btnUpdate.FlatStyle = "Flat"
$btnUpdate.FlatAppearance.BorderColor = $clrBorder
$btnUpdate.BackColor = $clrCard
$btnUpdate.ForeColor = $clrSubtext
$btnUpdate.Font      = $fontSmall
$pnlUpdate.Controls.Add($btnUpdate)

# ── Body ──────────────────────────────────────────────────────────────────────
$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock             = "Fill"
$split.Orientation      = "Vertical"
$split.SplitterDistance = 480
$split.BackColor        = $clrBorder
$split.Panel1.BackColor = $clrBg
$split.Panel2.BackColor = $clrBg
$root.Controls.Add($split, 0, 1)

# ── Status bar ────────────────────────────────────────────────────────────────
$pnlStatus = New-Object System.Windows.Forms.Panel
$pnlStatus.Dock      = "Fill"
$pnlStatus.BackColor = $clrPanel
$root.Controls.Add($pnlStatus, 0, 2)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text      = "Starting scan..."
$lblStatus.ForeColor = $clrSubtext
$lblStatus.Font      = $fontSmall
$lblStatus.Dock      = "Fill"
$lblStatus.TextAlign = "MiddleLeft"
$lblStatus.Padding   = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
$pnlStatus.Controls.Add($lblStatus)

# ── LEFT panel layout ─────────────────────────────────────────────────────────
$leftLayout = New-Object System.Windows.Forms.TableLayoutPanel
$leftLayout.Dock        = "Fill"
$leftLayout.ColumnCount = 1
$leftLayout.RowCount    = 3
$leftLayout.BackColor   = $clrBg
$leftLayout.Padding     = New-Object System.Windows.Forms.Padding(8, 6, 4, 6)
$leftLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 32)))  | Out-Null
$leftLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100))) | Out-Null
$leftLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 38)))  | Out-Null
$leftLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100))) | Out-Null
$split.Panel1.Controls.Add($leftLayout)

# Tab strip (flat buttons, so it matches the dark theme; a stock TabControl can't be recolored)
$pnlTabStrip = New-Object System.Windows.Forms.FlowLayoutPanel
$pnlTabStrip.Dock          = "Fill"
$pnlTabStrip.BackColor     = $clrBg
$pnlTabStrip.FlowDirection = "LeftToRight"
$pnlTabStrip.WrapContents  = $false
$pnlTabStrip.Margin        = New-Object System.Windows.Forms.Padding(0)
$pnlTabStrip.Padding       = New-Object System.Windows.Forms.Padding(0)
$leftLayout.Controls.Add($pnlTabStrip, 0, 0)

# Host for the per-tab scroll panels; only the selected tab's panel is visible,
# so WinForms only lays out and paints that tab's cards.
$pnlTabHost = New-Object System.Windows.Forms.Panel
$pnlTabHost.Dock      = "Fill"
$pnlTabHost.BackColor = $clrBg
$pnlTabHost.Margin    = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
$leftLayout.Controls.Add($pnlTabHost, 0, 1)

$dblBufferProp = [System.Windows.Forms.Control].GetProperty("DoubleBuffered",
                    [System.Reflection.BindingFlags]"NonPublic,Instance")
foreach ($td in $TabDefs) {
    $btnTab = New-Object System.Windows.Forms.Button
    $btnTab.Text      = $td.Title
    $btnTab.Tag       = $td.Key
    $btnTab.FlatStyle = "Flat"
    $btnTab.Font      = $fontBold
    $btnTab.Size      = New-Object System.Drawing.Size($(if ($td.Key -eq "remove") { 116 } else { 104 }), 28)
    $btnTab.Margin    = New-Object System.Windows.Forms.Padding(0, 0, 4, 0)
    $btnTab.Cursor    = "Hand"
    $btnTab.Add_Click({ param($s, $e) Select-TaskTab -Tab $s.Tag })
    $pnlTabStrip.Controls.Add($btnTab)
    $TabButtons[$td.Key] = $btnTab

    $pnlTab = New-Object System.Windows.Forms.Panel
    $pnlTab.Dock       = "Fill"
    $pnlTab.AutoScroll = $true
    $pnlTab.BackColor  = $clrBg
    # Left visible while cards are built so they get the real width; Select-TaskTab hides the others
    $dblBufferProp.SetValue($pnlTab, $true, $null)   # less flicker while scrolling
    $pnlTabHost.Controls.Add($pnlTab)
    $TabScroll[$td.Key] = $pnlTab
}

$pnlToolbar = New-Object System.Windows.Forms.Panel
$pnlToolbar.Dock      = "Fill"
$pnlToolbar.BackColor = $clrBg
$leftLayout.Controls.Add($pnlToolbar, 0, 2)

# Toolbar buttons act on the tab that is showing. "Recommended" checks every
# task except the ones flagged optional=$true, and unchecks those.
function New-ToolbarButton([string]$Text, [int]$X) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text      = $Text
    $b.FlatStyle = "Flat"
    $b.FlatAppearance.BorderColor = $clrBorder
    $b.BackColor = $clrCard
    $b.ForeColor = $clrText
    $b.Font      = $fontSmall
    $b.Size      = New-Object System.Drawing.Size(120, 26)
    $b.Location  = New-Object System.Drawing.Point($X, 5)
    $pnlToolbar.Controls.Add($b)
    return $b
}
$btnCheckRecommended = New-ToolbarButton "Check Recommended" 0
$btnSelectAll        = New-ToolbarButton "Check All"         126
$btnSelectNone       = New-ToolbarButton "Uncheck All"       252
# Remove tab only, in place of Check All (see Select-TaskTab)
$btnDeepScan         = New-ToolbarButton "Deep Scan"         126
$btnDeepScan.ForeColor = $clrWarn
$btnDeepScan.Visible   = $false

# ── RIGHT panel layout ────────────────────────────────────────────────────────
$rightLayout = New-Object System.Windows.Forms.TableLayoutPanel
$rightLayout.Dock        = "Fill"
$rightLayout.ColumnCount = 1
$rightLayout.RowCount    = 3
$rightLayout.BackColor   = $clrBg
$rightLayout.Padding     = New-Object System.Windows.Forms.Padding(4, 6, 8, 6)
$rightLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 22)))  | Out-Null
$rightLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100))) | Out-Null
$rightLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))  | Out-Null
$rightLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100))) | Out-Null
$split.Panel2.Controls.Add($rightLayout)

$lblOutput = New-Object System.Windows.Forms.Label
$lblOutput.Text      = "OUTPUT"
$lblOutput.Font      = $fontGroup
$lblOutput.ForeColor = $clrSubtext
$lblOutput.Dock      = "Fill"
$lblOutput.TextAlign = "BottomLeft"
$rightLayout.Controls.Add($lblOutput, 0, 0)

$txtOutput = New-Object System.Windows.Forms.RichTextBox
$txtOutput.Dock        = "Fill"
$txtOutput.BackColor   = [System.Drawing.Color]::FromArgb(12, 14, 22)
$txtOutput.ForeColor   = $clrText
$txtOutput.Font        = $fontMono
$txtOutput.ReadOnly    = $true
$txtOutput.BorderStyle = "None"
$txtOutput.ScrollBars  = "Vertical"
$rightLayout.Controls.Add($txtOutput, 0, 1)

$pnlButtons = New-Object System.Windows.Forms.Panel
$pnlButtons.Dock      = "Fill"
$pnlButtons.BackColor = $clrBg
$rightLayout.Controls.Add($pnlButtons, 0, 2)

$btnScan = New-Object System.Windows.Forms.Button
$btnScan.Text      = "Scan System"
$btnScan.FlatStyle = "Flat"
$btnScan.FlatAppearance.BorderColor = $clrSuccess
$btnScan.BackColor = [System.Drawing.Color]::FromArgb(30, 70, 50)
$btnScan.ForeColor = $clrSuccess
$btnScan.Font      = $fontBold
$btnScan.Size      = New-Object System.Drawing.Size(120, 32)
$btnScan.Location  = New-Object System.Drawing.Point(0, 7)
$pnlButtons.Controls.Add($btnScan)

$btnApply = New-Object System.Windows.Forms.Button
$btnApply.Text      = "Apply Changes"
$btnApply.FlatStyle = "Flat"
$btnApply.FlatAppearance.BorderColor = $clrAccent
$btnApply.BackColor = $clrAccent
$btnApply.ForeColor = [System.Drawing.Color]::White
$btnApply.Font      = $fontBold
$btnApply.Size      = New-Object System.Drawing.Size(130, 32)
$btnApply.Location  = New-Object System.Drawing.Point(128, 7)
$pnlButtons.Controls.Add($btnApply)

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text      = "Clear"
$btnClear.FlatStyle = "Flat"
$btnClear.FlatAppearance.BorderColor = $clrBorder
$btnClear.BackColor = $clrCard
$btnClear.ForeColor = $clrSubtext
$btnClear.Font      = $fontSmall
$btnClear.Size      = New-Object System.Drawing.Size(60, 32)
$btnClear.Location  = New-Object System.Drawing.Point(266, 7)
$pnlButtons.Controls.Add($btnClear)

$btnOpenLog = New-Object System.Windows.Forms.Button
$btnOpenLog.Text      = "Open Log"
$btnOpenLog.FlatStyle = "Flat"
$btnOpenLog.FlatAppearance.BorderColor = $clrBorder
$btnOpenLog.BackColor = $clrCard
$btnOpenLog.ForeColor = $clrSubtext
$btnOpenLog.Font      = $fontSmall
$btnOpenLog.Size      = New-Object System.Drawing.Size(75, 32)
$btnOpenLog.Location  = New-Object System.Drawing.Point(334, 7)
$pnlButtons.Controls.Add($btnOpenLog)

# =============================================================================
# BUILD TASK CARDS  (with collapsible group headers + group checkboxes)
# =============================================================================
$CheckBoxes   = @{}
$TabCardY     = @{}   # tabKey -> next free Y position in that tab
foreach ($td in $TabDefs) { $TabCardY[$td.Key] = 4; $TabScroll[$td.Key].SuspendLayout() }

# Pre-compute which tasks are visible on this OS so group headers can be
# suppressed when every task in a group is Win11-only and we're on Win10.
$VisibleTasks = $Tasks | Where-Object {
    $isWin11Only = $_.PSObject.Properties["win11Only"] -and $_.win11Only
    -not ($isWin11Only -and -not $Script:Is_Win11)
}
$VisibleTaskIds = @{}
foreach ($t in $VisibleTasks) { $VisibleTaskIds[$t.id] = $true }

foreach ($task in $Tasks) {
    # ── Skip Win11-only tasks entirely on Windows 10 ──────────────────────────
    $win11Only = $task.PSObject.Properties["win11Only"] -and $task.win11Only
    if ($win11Only -and -not $Script:Is_Win11) { continue }
    # ── Which tab this task lives on ──────────────────────────────────────────
    $tabKey    = Get-TaskTab $task
    $pnlScroll = $TabScroll[$tabKey]
    if (-not $pnlScroll) { $tabKey = "config"; $pnlScroll = $TabScroll[$tabKey] }
    $cardY     = $TabCardY[$tabKey]
    # ── Group header (collapsible) ────────────────────────────────────────────
    # Groups are keyed per tab, so one group name (e.g. "Software") can appear
    # on more than one tab without the two sharing a header or checkbox.
    $grpName = if ($task.PSObject.Properties["group"]) { $task.group } else { "" }
    $grp     = if ($grpName) { "$tabKey|$grpName" } else { "" }
    $TaskGroupKey[$task.id] = $grp
    if ($grp -and -not $GroupControls[$grp]) {

        # Register the group entry FIRST so item-cb handlers can reference it
        $GroupControls[$grp] = @{
            Header    = $null   # filled in below
            Checkbox  = $null
            Arrow     = $null
            Cards     = [System.Collections.Generic.List[System.Windows.Forms.Panel]]::new()
            Collapsed = $false
            Tab       = $tabKey
            Name      = $grpName
        }

        # Outer header panel
        $pnlGrpHdr = New-Object System.Windows.Forms.Panel
        $pnlGrpHdr.BackColor = $clrGroup
        $pnlGrpHdr.Size      = New-Object System.Drawing.Size(($pnlScroll.ClientSize.Width - 8), 28)
        $pnlGrpHdr.Location  = New-Object System.Drawing.Point(2, $cardY)
        $pnlGrpHdr.Anchor    = [System.Windows.Forms.AnchorStyles]::Top -bor
                               [System.Windows.Forms.AnchorStyles]::Left -bor
                               [System.Windows.Forms.AnchorStyles]::Right
        $pnlGrpHdr.Cursor    = "Hand"
        $GroupControls[$grp].Header = $pnlGrpHdr

        # Collapse arrow  (ASCII - no encoding issues)
        $lblArrow = New-Object System.Windows.Forms.Label
        $lblArrow.Text      = "[-]"
        $lblArrow.Font      = $fontGroup
        $lblArrow.ForeColor = $clrAccent
        $lblArrow.BackColor = [System.Drawing.Color]::Transparent
        $lblArrow.Size      = New-Object System.Drawing.Size(28, 28)
        $lblArrow.Location  = New-Object System.Drawing.Point(4, 0)
        $lblArrow.TextAlign = "MiddleCenter"
        $pnlGrpHdr.Controls.Add($lblArrow)
        $GroupControls[$grp].Arrow = $lblArrow

        # Group checkbox (three-state: all / mixed / none)
        $gcb = New-Object System.Windows.Forms.CheckBox
        $gcb.ThreeState  = $true
        $gcb.CheckState  = [System.Windows.Forms.CheckState]::Indeterminate
        $gcb.Size        = New-Object System.Drawing.Size(18, 18)
        $gcb.Location    = New-Object System.Drawing.Point(36, 5)
        $gcb.BackColor   = [System.Drawing.Color]::Transparent
        $gcb.Cursor      = "Hand"
        $pnlGrpHdr.Controls.Add($gcb)
        $GroupControls[$grp].Checkbox = $gcb

        # Group name label
        $lblGrpName = New-Object System.Windows.Forms.Label
        $lblGrpName.Text      = $grpName.ToUpper()
        $lblGrpName.Font      = $fontGroup
        $lblGrpName.ForeColor = $clrAccent
        $lblGrpName.BackColor = [System.Drawing.Color]::Transparent
        $lblGrpName.Location  = New-Object System.Drawing.Point(58, 0)
        $lblGrpName.Size      = New-Object System.Drawing.Size(300, 28)
        $lblGrpName.TextAlign = "MiddleLeft"
        $pnlGrpHdr.Controls.Add($lblGrpName)

        $pnlScroll.Controls.Add($pnlGrpHdr)
        $cardY += 30

        # ── Wire group checkbox: Tag holds group name; shared handler reads it ─
        $gcb.Tag = $grp
        $gcb.Add_CheckedChanged({
            param($s, $e)
            if ($s.Tag -eq "syncing") { return }
            $myGroup     = $s.Tag
            $wantChecked = ($s.CheckState -ne [System.Windows.Forms.CheckState]::Unchecked)
            foreach ($tid in ($Tasks | Where-Object { $TaskGroupKey[$_.id] -eq $myGroup } |
                    ForEach-Object { $_.id })) {
                if ($CheckBoxes[$tid] -and $CheckBoxes[$tid].Enabled) { $CheckBoxes[$tid].Checked = $wantChecked }
            }
            # Force binary state after a direct header click (skip indeterminate)
            $s.Tag = "syncing"
            $s.CheckState = if ($wantChecked) {
                [System.Windows.Forms.CheckState]::Checked
            } else {
                [System.Windows.Forms.CheckState]::Unchecked
            }
            $s.Tag = $myGroup   # restore Tag to group name
        })

        # ── Wire collapse toggle; Tag on the panel holds group name ───────────
        $pnlGrpHdr.Tag = $grp
        $toggleCollapse = {
            param($s, $e)
            # Walk up to the panel that has the group Tag
            $src = $s
            while ($src -and -not ($src -is [System.Windows.Forms.Panel] -and
                                   $src.Tag -and $src.Tag -is [string] -and
                                   $GroupControls[$src.Tag])) {
                $src = $src.Parent
            }
            if (-not $src) { return }
            $myGroup = $src.Tag
            $gc = $GroupControls[$myGroup]
            $gc.Collapsed = -not $gc.Collapsed
            $gc.Arrow.Text = if ($gc.Collapsed) { "[+]" } else { "[-]" }
            Refresh-CardPositions -Tab $gc.Tab
            $TabScroll[$gc.Tab].Refresh()
        }
        $pnlGrpHdr.Add_Click($toggleCollapse)
        $lblArrow.Add_Click($toggleCollapse)
        $lblGrpName.Add_Click($toggleCollapse)
    }

    $prop        = $State.PSObject.Properties[$task.id]
    $lastChanged = if ($prop -and $prop.Value.LastChanged) { $prop.Value.LastChanged } else { "" }
    $noScan      = $task.PSObject.Properties["noScan"] -and $task.noScan

    $card = New-Object System.Windows.Forms.Panel
    $card.BackColor = $clrCard
    $card.Size      = New-Object System.Drawing.Size(($pnlScroll.ClientSize.Width - 8), 78)
    $card.Location  = New-Object System.Drawing.Point(2, $cardY)
    $card.Anchor    = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
    $card.Cursor    = "Hand"

    $accent = New-Object System.Windows.Forms.Panel
    $accent.BackColor = $clrUnknown
    $accent.Size      = New-Object System.Drawing.Size(4, 78)
    $accent.Location  = New-Object System.Drawing.Point(0, 0)
    $card.Controls.Add($accent)

    $cb = New-Object System.Windows.Forms.CheckBox
    $cb.Size      = New-Object System.Drawing.Size(20, 20)
    $cb.Location  = New-Object System.Drawing.Point(14, 29)
    $cb.BackColor = $clrCard
    $cb.Checked   = $false
    $card.Controls.Add($cb)
    $CheckBoxes[$task.id] = $cb

    # ── Item checkbox change -> refresh the group checkbox via Tag ────────────
    if ($grp) {
        $cb.Tag = $grp
        $cb.Add_CheckedChanged({
            param($s, $e)
            if ($s.Tag -and $s.Tag -is [string] -and $GroupControls[$s.Tag]) {
                Sync-GroupCheckboxFromItems -GroupName $s.Tag
            }
        })
    }

    $lblName = New-Object System.Windows.Forms.Label
    $lblName.Text      = $task.name
    $lblName.Font      = $fontBold
    $lblName.ForeColor = $clrText
    $lblName.Location  = New-Object System.Drawing.Point(40, 8)
    $lblName.AutoSize  = $true
    $card.Controls.Add($lblName)

    $lblDesc = New-Object System.Windows.Forms.Label
    $lblDesc.Text      = $task.description
    $lblDesc.Font      = $fontSmall
    $lblDesc.ForeColor = $clrSubtext
    $lblDesc.Location  = New-Object System.Drawing.Point(40, 27)
    $lblDesc.Size      = New-Object System.Drawing.Size(($card.Width - 48), 16)
    $lblDesc.Anchor    = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
    $card.Controls.Add($lblDesc)

    $lblBadge = New-Object System.Windows.Forms.Label
    $lblBadge.Text      = if ($task.PSObject.Properties["badge"] -and $task.badge) { $task.badge }
                          elseif ($noScan) { "Install only (no scan)" } else { Get-ScanLabel "" }
    $lblBadge.Font      = $fontSmall
    $lblBadge.ForeColor = if ($noScan) { $clrSubtext } else { $clrUnknown }
    $lblBadge.Location  = New-Object System.Drawing.Point(40, 45)
    if ($tabKey -eq "remove") {
        # Long "Found: ..." text: fixed width, cut with an ellipsis
        $lblBadge.AutoSize     = $false
        $lblBadge.AutoEllipsis = $true
        $lblBadge.Size         = New-Object System.Drawing.Size(($card.Width - 48), 15)
        $lblBadge.Anchor       = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
    } else {
        $lblBadge.AutoSize = $true
    }
    $card.Controls.Add($lblBadge)

    $lblLast = New-Object System.Windows.Forms.Label
    $lblLast.Text      = if ($lastChanged) { "Last changed: $lastChanged" } else { "" }
    $lblLast.Font      = $fontSmall
    $lblLast.ForeColor = $clrSubtext
    $lblLast.Location  = New-Object System.Drawing.Point(40, 61)
    $lblLast.Size      = New-Object System.Drawing.Size(($card.Width - 48), 14)
    $card.Controls.Add($lblLast)

    $CardControls[$task.id] = @{
        Accent      = $accent
        StatusBadge = $lblBadge
        Checkbox    = $cb
        LastChanged = $lblLast
        NoScan      = $noScan
        Group       = $grp
        Tab         = $tabKey
        NameLabel   = $lblName
    }

    $cardClick = {
        param($s, $e)
        $target = if ($s -is [System.Windows.Forms.Panel]) { $s } else { $s.Parent }
        foreach ($ctrl in $target.Controls) {
            if ($ctrl -is [System.Windows.Forms.CheckBox]) { if ($ctrl.Enabled) { $ctrl.Checked = -not $ctrl.Checked }; break }
        }
    }
    $card.Add_Click($cardClick)
    foreach ($ctrl in $card.Controls) {
        if ($ctrl -isnot [System.Windows.Forms.CheckBox]) { $ctrl.Add_Click($cardClick) }
    }

    if ($grp -and $GroupControls[$grp]) { $GroupControls[$grp].Cards.Add($card) }
    $pnlScroll.Controls.Add($card)
    $cardY += 84
    $TabCardY[$tabKey] = $cardY
}

# Placeholder text for tabs with no tasks (Remove for now)
foreach ($td in $TabDefs) {
    $pnl = $TabScroll[$td.Key]
    if ($pnl.Controls.Count -eq 0) {
        $lblEmpty = New-Object System.Windows.Forms.Label
        $lblEmpty.Text      = $td.Empty
        $lblEmpty.Font      = $fontLabel
        $lblEmpty.ForeColor = $clrSubtext
        $lblEmpty.Dock      = "Fill"
        $lblEmpty.TextAlign = "MiddleCenter"
        $pnl.Controls.Add($lblEmpty)
    }
    $pnl.AutoScrollMinSize = New-Object System.Drawing.Size(0, $TabCardY[$td.Key])
    $pnl.ResumeLayout()
}
Select-TaskTab -Tab $Script:ActiveTab

# =============================================================================
# REMOVE TAB: force remove / remove from startup dialog and right-click menu
# =============================================================================
# Lists the apps (all ticked) with where each was found. Runs the chosen
# action and returns $true when anything was done.
function Show-RemoveFallbackDialog {
    param([string[]]$Ids, [string]$Intro)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text            = "Remove apps"
    $dlg.ClientSize      = New-Object System.Drawing.Size(560, 400)
    $dlg.StartPosition   = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox     = $false; $dlg.MinimizeBox = $false
    $dlg.BackColor       = $clrBg; $dlg.ForeColor = $clrText; $dlg.Font = $fontLabel

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text     = $Intro
    $lbl.Location = New-Object System.Drawing.Point(12, 10)
    $lbl.Size     = New-Object System.Drawing.Size(536, 36)
    $dlg.Controls.Add($lbl)

    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.Location     = New-Object System.Drawing.Point(12, 50)
    $clb.Size         = New-Object System.Drawing.Size(536, 170)
    $clb.BackColor    = $clrCard; $clb.ForeColor = $clrText
    $clb.BorderStyle  = "None"
    $clb.CheckOnClick = $true
    $clb.HorizontalScrollbar = $true
    foreach ($id in $Ids) {
        $t = Get-RemoveTarget $id
        $where = if ($Script:RemoveFound[$id]) { $Script:RemoveFound[$id] } else { "not found by the last scan" }
        [void]$clb.Items.Add("$($t.Name)   [$where]", $true)
    }
    $dlg.Controls.Add($clb)

    $chkForce = New-Object System.Windows.Forms.CheckBox
    $chkForce.Text      = "Force remove: close it and delete its services, startup entries, scheduled tasks, shortcuts, program folders and Programs and Features entries"
    $chkForce.Location  = New-Object System.Drawing.Point(12, 232)
    $chkForce.Size      = New-Object System.Drawing.Size(536, 36)
    $chkForce.ForeColor = $clrWarn
    $chkForce.Checked   = $true
    $dlg.Controls.Add($chkForce)

    $chkStartup = New-Object System.Windows.Forms.CheckBox
    $chkStartup.Text     = "Remove from startup only: delete its startup entries and scheduled tasks and set its services to Manual (the app stays installed)"
    $chkStartup.Location = New-Object System.Drawing.Point(12, 274)
    $chkStartup.Size     = New-Object System.Drawing.Size(536, 36)
    $dlg.Controls.Add($chkStartup)
    # The two are alternatives (force remove already clears startup)
    $chkForce.Add_CheckedChanged({ if ($chkForce.Checked) { $chkStartup.Checked = $false } })
    $chkStartup.Add_CheckedChanged({ if ($chkStartup.Checked) { $chkForce.Checked = $false } })

    $lblNote = New-Object System.Windows.Forms.Label
    $lblNote.Text      = "Force remove can't be undone. Files in use are deleted at the next restart."
    $lblNote.ForeColor = $clrSubtext; $lblNote.Font = $fontSmall
    $lblNote.Location  = New-Object System.Drawing.Point(12, 318)
    $lblNote.AutoSize  = $true
    $dlg.Controls.Add($lblNote)

    $btnGo = New-Object System.Windows.Forms.Button
    $btnGo.Text = "Run"; $btnGo.FlatStyle = "Flat"
    $btnGo.BackColor = $clrAccent; $btnGo.ForeColor = [System.Drawing.Color]::White
    $btnGo.FlatAppearance.BorderColor = $clrAccent
    $btnGo.Size = New-Object System.Drawing.Size(110, 30); $btnGo.Location = New-Object System.Drawing.Point(318, 356)
    $btnGo.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $dlg.Controls.Add($btnGo)

    $btnSkip = New-Object System.Windows.Forms.Button
    $btnSkip.Text = "Leave as is"; $btnSkip.FlatStyle = "Flat"
    $btnSkip.BackColor = $clrCard; $btnSkip.ForeColor = $clrText
    $btnSkip.FlatAppearance.BorderColor = $clrBorder
    $btnSkip.Size = New-Object System.Drawing.Size(110, 30); $btnSkip.Location = New-Object System.Drawing.Point(438, 356)
    $btnSkip.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($btnSkip)
    $dlg.AcceptButton = $btnGo; $dlg.CancelButton = $btnSkip

    $answer  = $dlg.ShowDialog($Form)
    $force   = $chkForce.Checked
    $startup = $chkStartup.Checked
    $picked  = @(); for ($i = 0; $i -lt $Ids.Count; $i++) { if ($clb.GetItemChecked($i)) { $picked += $Ids[$i] } }
    $dlg.Dispose()
    if ($answer -ne [System.Windows.Forms.DialogResult]::OK -or $picked.Count -eq 0 -or (-not $force -and -not $startup)) {
        Write-RemoveLine "Left as is." $clrSubtext
        return $false
    }
    if ($force) {
        $names = ($picked | ForEach-Object { "    - $((Get-RemoveTarget $_).Name)" }) -join "`n"
        $ok = [System.Windows.Forms.MessageBox]::Show($Form,
            "Force remove deletes these apps' files, services and entries and can't be undone:`n`n$names`n`nContinue?",
            "Force remove?", [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning, [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($ok -ne [System.Windows.Forms.DialogResult]::Yes) { Write-RemoveLine "Force remove cancelled." $clrSubtext; return $false }
    }
    foreach ($id in $picked) {
        $r = if ($force) { Remove-TargetForcibly $id } else { Remove-TargetFromStartup $id }
        Write-Log "Remove fallback [$id]: $(if ($force) { 'force' } else { 'startup' }) -> $r"
    }
    return $true
}

# Right-click any Remove card for the same options without uninstalling first
$ctxRemove = New-Object System.Windows.Forms.ContextMenuStrip
$miRemoveFallback = $ctxRemove.Items.Add("Force remove / remove from startup...")
$miRemoveFallback.Add_Click({
    $src = $ctxRemove.SourceControl
    while ($src -and -not ($src.Tag -is [string] -and $src.Tag -like "remove_*")) { $src = $src.Parent }
    if (-not $src -or $Script:ScanBusy) { return }
    $id = $src.Tag.Substring(7)
    $Script:ScanBusy = $true; $btnScan.Enabled = $false; $btnApply.Enabled = $false
    $did = Show-RemoveFallbackDialog -Ids @($id) -Intro "Force remove or take this app out of startup. To uninstall it normally, check it and click Apply Changes instead."
    if ($did) { $null = Invoke-ScanAll -OutputBox $txtOutput -Silent $true -Tabs @("remove") }
    $btnScan.Enabled = $true; $btnApply.Enabled = $true; $Script:ScanBusy = $false
})
foreach ($tid in @($CardControls.Keys)) {
    if ($tid -notlike "remove_*") { continue }
    $card = $CardControls[$tid].Accent.Parent
    $card.Tag = $tid
    $card.ContextMenuStrip = $ctxRemove
    foreach ($ctrl in $card.Controls) { $ctrl.ContextMenuStrip = $ctxRemove }
}

# =============================================================================
# SHARED: full scan pass
# =============================================================================
function Invoke-ScanAll {
    param([System.Windows.Forms.RichTextBox]$OutputBox, [bool]$Silent = $false, [string[]]$Tabs)
    $counts = [PSCustomObject]@{ Applied = 0; Pending = 0; Errors = 0 }
    # Only the listed tabs are scanned (default: every tab scanned so far plus
    # the one showing). Unopened tabs wait until the user opens them, which
    # keeps slow winget checks for Install out of startup.
    if (-not $Tabs) { $Tabs = @($Script:ScannedTabs.Keys) + $Script:ActiveTab | Select-Object -Unique }
    foreach ($tk in $Tabs) { $Script:ScannedTabs[$tk] = $true }
    if ($Tabs -contains "remove") { Clear-RemoveCaches }   # fresh installed-app read; deep scan hits are kept until the next Deep Scan
    $directHkcu = Test-HkcuDirectRead

    # Split tasks into two explicit groups instead of running everything
    # twice. Only the ~17 tasks tagged hasHkcu actually touch HKCU; running
    # HKLM/winget-only tasks through a "recording" pass was pure waste (it
    # was invoking winget list twice per install task) and gave no benefit,
    # since those tasks never queue anything.
    #   Group 1 (HKLM / winget / other): scans run once, in-process, exactly
    #     like before this batching work was ever added.
    #   Group 2 (HKCU): scans run once with reads QUEUED (not executed), then
    #     ONE de-elevated process resolves every queued read, then results
    #     are read back out of the resolved table with a second, cheap,
    #     no-process pass over just these 17 tasks (Get-RegValue returns
    #     instantly from memory on this second pass -- it does not relaunch
    #     anything).
    $hklmTasks = [System.Collections.Generic.List[PSCustomObject]]::new()
    $hkcuTasks = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($task in $Tasks) {
        if ((Get-TaskTab $task) -notin $Tabs) { continue }
        $noScan    = $task.PSObject.Properties["noScan"]    -and $task.noScan
        $win11Only = $task.PSObject.Properties["win11Only"] -and $task.win11Only
        $hasHkcu   = $task.PSObject.Properties["hasHkcu"]   -and $task.hasHkcu
        if ($win11Only -and -not $Script:Is_Win11) { $ScanResults[$task.id] = "n/a"; continue }
        if ($noScan) { $ScanResults[$task.id] = "not-applied"; continue }
        # With direct HKEY_USERS reads available, HKCU scans are as cheap as
        # HKLM ones, so they skip the batch entirely.
        if ($hasHkcu -and -not $directHkcu) { $hkcuTasks.Add($task) } else { $hklmTasks.Add($task) }
    }

    # Total count of tasks that will actually be scanned and reported below,
    # used for the "N of Total" progress prefix. This always shows -- it is
    # NOT gated by $Silent. $Silent only suppresses the header/verify banner
    # text around the scan (see callers), never the per-task progress line,
    # so the user always has visible proof the app is working, including
    # during the post-Apply "verify" pass that used to go silent.
    $totalCount = $hklmTasks.Count + $hkcuTasks.Count
    $taskNumBox = [PSCustomObject]@{ N = 0 }   # boxed so the closure below mutates the real counter, not a copy

    if ($OutputBox) {
        $OutputBox.SelectionColor = $clrSubtext
        $OutputBox.AppendText("Scanning $totalCount task(s)...`r`n")
        [System.Windows.Forms.Application]::DoEvents()
    }
    if ($lblStatus) {
        $lblStatus.Text      = "Scanning $totalCount task(s)..."
        $lblStatus.ForeColor = $clrWarn
        [System.Windows.Forms.Application]::DoEvents()
    }

    $reportScanResult = {
        param($Task, [string]$Result)
        $taskNumBox.N++
        $taskNum = $taskNumBox.N
        $ScanResults[$Task.id] = $Result
        Update-State $State $Task.id @{ ScanResult = $Result; LastScan = (Get-Date -Format "yyyy-MM-dd HH:mm:ss") }
        $prop        = $State.PSObject.Properties[$Task.id]
        $lastChanged = if ($prop -and $prop.Value.LastChanged) { $prop.Value.LastChanged } else { "" }
        Update-CardUI -TaskId $Task.id -ScanResult $Result -LastChanged $lastChanged

        # Per-task progress ALWAYS prints, with numbering, regardless of
        # $Silent -- this is what makes "Verifying state..." (which used to
        # pass Silent=$true and go completely dark) show live progress too.
        if ($OutputBox) {
            $OutputBox.SelectionColor = $clrSubtext
            $OutputBox.AppendText("$taskNum of $totalCount`: [$($Task.name)] ")
            $taskTab = Get-TaskTab $Task
            $OutputBox.SelectionColor = Get-ScanColor $Result $taskTab $Task.id
            $OutputBox.AppendText("$(Get-ScanLabel $Result $taskTab $Task.id)`r`n")
            $OutputBox.ScrollToCaret()
        }
        if ($lblStatus) {
            $lblStatus.Text = "Scanning $totalCount task(s)... ($taskNum of $totalCount`: $($Task.name))"
        }
        [System.Windows.Forms.Application]::DoEvents()

        switch ($Result) {
            "applied"     { $counts.Applied++ }
            "not-applied" { $counts.Pending++ }
            default       { $counts.Errors++  }
        }
    }.GetNewClosure()

    # ── Group 1: HKLM / winget / other -- single normal pass, unchanged cost ──
    foreach ($task in $hklmTasks) {
        $result = Invoke-Scan -TaskId $task.id
        & $reportScanResult $task $result
    }

    # ── Group 2: HKCU -- one queue pass, one de-elevated flush, one cheap replay ──
    if ($hkcuTasks.Count -gt 0) {
        Start-HkcuBatch
        foreach ($task in $hkcuTasks) { $null = Invoke-Scan -TaskId $task.id }
        Stop-HkcuBatch -OutputBox $OutputBox -StatusLabel $lblStatus -ProgressVerb "Reading"   # the ONE de-elevated process for this entire group
        foreach ($task in $hkcuTasks) {
            $result = Invoke-Scan -TaskId $task.id   # served from the resolved table, no process launched
            & $reportScanResult $task $result
        }
        Reset-HkcuBatch
    }

    # Sync group checkboxes from item checkbox states (already set by Update-CardUI above)
    foreach ($gn in $GroupControls.Keys) { Sync-GroupCheckboxFromItems -GroupName $gn }

    if ($Tabs -contains "remove") { Write-RemoveEvidence }

    Save-State $State
    return [PSCustomObject]@{ Applied = $counts.Applied; Pending = $counts.Pending; Errors = $counts.Errors }
}

# Scans the showing tab the first time it is opened. If another scan or an
# Apply is running, it waits; that work calls this again when it finishes.
function Invoke-TabScanIfNeeded {
    if ($Script:ScanBusy) { return }
    $tab = $Script:ActiveTab
    if ($Script:ScannedTabs[$tab]) { return }
    $hasTasks = @($VisibleTasks | Where-Object { (Get-TaskTab $_) -eq $tab }).Count -gt 0
    $title = ($TabDefs | Where-Object { $_.Key -eq $tab }).Title
    if (-not $hasTasks) {
        # Same first-open message as the other tabs, so every tab behaves alike
        $Script:ScannedTabs[$tab] = $true
        $txtOutput.SelectionColor = $clrSubtext
        $txtOutput.AppendText("`r`nOpened $title tab: no tasks to scan yet.`r`n")
        $txtOutput.ScrollToCaret()
        $lblStatus.Text = "$title scan: no tasks"; $lblStatus.ForeColor = $clrSubtext
        return
    }

    $Script:ScanBusy = $true
    $btnScan.Enabled = $false; $btnApply.Enabled = $false
    $txtOutput.SelectionColor = $clrSubtext
    $txtOutput.AppendText("`r`nOpened $title tab, scanning it now...`r`n")
    $counts  = Invoke-ScanAll -OutputBox $txtOutput -Silent $true -Tabs @($tab)
    $summary = "$title scan: $($counts.Applied) active, $($counts.Pending) inactive"
    if ($counts.Errors -gt 0) { $summary += ", $($counts.Errors) errors" }
    $lblStatus.Text = $summary; $lblStatus.ForeColor = $clrSuccess
    $txtOutput.SelectionColor = $clrSubtext; $txtOutput.AppendText("$summary`r`n")
    $txtOutput.ScrollToCaret()
    Write-Log $summary
    $btnScan.Enabled = $true; $btnApply.Enabled = $true
    $Script:ScanBusy = $false
    Invoke-TabScanIfNeeded   # the user may have switched tabs while this ran
}

# =============================================================================
# BUTTON EVENTS
# =============================================================================
# Check / Uncheck only affect the tab that is showing. Group checkboxes
# follow automatically through each item checkbox's CheckedChanged handler.
function Test-TaskOptional($Task) {
    return [bool]($Task.PSObject.Properties["optional"] -and $Task.optional)
}
function Set-ActiveTabChecks {
    param([bool]$Checked, [switch]$RecommendedOnly)
    foreach ($task in $VisibleTasks) {
        if ((Get-TaskTab $task) -ne $Script:ActiveTab) { continue }
        if (-not $CheckBoxes[$task.id]) { continue }
        $want = if ($RecommendedOnly) { -not (Test-TaskOptional $task) } else { $Checked }
        if (-not $CheckBoxes[$task.id].Enabled) { continue }   # greyed out (Remove tab: nothing on this PC)
        # Remove tab: Recommended ticks installed apps only (not traces)
        if ((Get-TaskTab $task) -eq "remove" -and $RecommendedOnly -and $Script:RemoveState[($task.id -replace '^remove_', '')] -ne "installed") { $want = $false }
        $CheckBoxes[$task.id].Checked = $want
    }
}
$btnCheckRecommended.Add_Click({ Set-ActiveTabChecks -Checked $true -RecommendedOnly })
$btnSelectAll.Add_Click({  Set-ActiveTabChecks -Checked $true  })
$btnSelectNone.Add_Click({ Set-ActiveTabChecks -Checked $false })
$btnDeepScan.Add_Click({
    if ($Script:ScanBusy) { return }
    $Script:ScanBusy = $true
    $btnScan.Enabled = $false; $btnApply.Enabled = $false; $btnDeepScan.Enabled = $false; $btnDeepScan.Text = "Scanning..."
    $txtOutput.Clear()
    Invoke-DeepScan
    $counts  = Invoke-ScanAll -OutputBox $txtOutput -Silent $false -Tabs @("remove")
    $summary = "Deep scan complete: $($counts.Applied) app(s) found"
    if ($counts.Errors -gt 0) { $summary += ", $($counts.Errors) errors" }
    $lblStatus.Text = $summary; $lblStatus.ForeColor = if ($counts.Applied -gt 0) { $clrWarn } else { $clrSuccess }
    $txtOutput.SelectionColor = $clrSubtext; $txtOutput.AppendText("`r`n$summary`r`n"); $txtOutput.ScrollToCaret()
    Write-Log $summary
    $btnScan.Enabled = $true; $btnApply.Enabled = $true; $btnDeepScan.Enabled = $true; $btnDeepScan.Text = "Deep Scan"
    $Script:ScanBusy = $false
    Invoke-TabScanIfNeeded
})
$btnClear.Add_Click({ $txtOutput.Clear() })
$btnOpenLog.Add_Click({
    if (Test-Path $LogFile) { Start-Process notepad.exe $LogFile }
    else { [System.Windows.Forms.MessageBox]::Show("No log file yet.", "Log", "OK", "Information") }
})

$btnScan.Add_Click({
    if ($Script:ScanBusy) { return }
    $Script:ScanBusy = $true
    $btnScan.Enabled = $false; $btnApply.Enabled = $false; $btnScan.Text = "Scanning..."
    $txtOutput.Clear()
    $lblStatus.Text = "Scanning system state..."; $lblStatus.ForeColor = $clrWarn
    $txtOutput.SelectionColor = $clrSubtext

    # Scan System re-checks only the tab that is showing
    $counts  = Invoke-ScanAll -OutputBox $txtOutput -Silent $false -Tabs @($Script:ActiveTab)
    $tabTitle = ($TabDefs | Where-Object { $_.Key -eq $Script:ActiveTab }).Title
    $summary = "$tabTitle scan complete: $($counts.Applied) active, $($counts.Pending) inactive"
    if ($counts.Errors -gt 0) { $summary += ", $($counts.Errors) errors" }
    $lblStatus.Text = $summary; $lblStatus.ForeColor = $clrSuccess
    $txtOutput.SelectionColor = $clrSubtext; $txtOutput.AppendText("`r`n$summary`r`n")
    Write-Log $summary
    $btnScan.Enabled = $true; $btnApply.Enabled = $true; $btnScan.Text = "Scan System"
    $Script:ScanBusy = $false
    Invoke-TabScanIfNeeded
})

$btnApply.Add_Click({
    $toApply  = [System.Collections.Generic.List[PSCustomObject]]::new()
    $toRevert = [System.Collections.Generic.List[PSCustomObject]]::new()
    $noChange = [System.Collections.Generic.List[string]]::new()

    foreach ($task in $Tasks) {
        # Tabs that were never opened have no scan results; leave their tasks alone
        if (-not $Script:ScannedTabs[(Get-TaskTab $task)]) { continue }
        $cbChecked  = $CheckBoxes[$task.id].Checked
        $scanResult = $ScanResults[$task.id]
        $noScan     = $task.PSObject.Properties["noScan"]    -and $task.noScan
        $win11Only  = $task.PSObject.Properties["win11Only"] -and $task.win11Only

        if ($win11Only -and -not $Script:Is_Win11) { $noChange.Add("$($task.name) (Windows 11 only - skipped)"); continue }

        # Remove tab: checked + installed -> uninstall; checked + traces -> delete them
        if ((Get-TaskTab $task) -eq "remove") {
            if (-not $cbChecked -or $scanResult -eq "error") { continue }
            if ($Script:RemoveState[($task.id -replace '^remove_', '')] -in "installed", "traces") { $toApply.Add($task) }
            continue
        }

        if ($noScan) {
            # noScan tasks: checked = user wants to install, unchecked = skip
            if ($cbChecked) { $toApply.Add($task) } else { $noChange.Add($task.name) }
            continue
        }
        if ($scanResult -eq "error") { $noChange.Add("$($task.name) (scan error - skipped)"); continue }

        $isActive = ($scanResult -eq "applied")
        if     ($cbChecked -and -not $isActive) { $toApply.Add($task)  }
        elseif (-not $cbChecked -and $isActive) { $toRevert.Add($task) }
        else                                    { $noChange.Add($task.name) }
    }

    # Unchecking an installed app on the Install tab uninstalls it, which is
    # easy to do by accident. Name the apps and ask first:
    #   Yes    -> uninstall them along with the other changes
    #   No     -> keep them installed (re-check their boxes), apply the rest
    #   Cancel -> make no changes at all
    $toUninstall = @($toRevert | Where-Object { (Get-TaskTab $_) -eq "install" })
    if ($toUninstall.Count -gt 0) {
        $appList = ($toUninstall | ForEach-Object { "    - $($_.name)" }) -join "`n"
        $others  = $toApply.Count + $toRevert.Count - $toUninstall.Count
        $msg = "The following app(s) are installed but unchecked, so Apply Changes will UNINSTALL them from this computer:`n`n$appList`n`n" +
               "Yes = uninstall them`n" +
               "No = keep them installed and re-check them" + $(if ($others -gt 0) { " ($others other change(s) still apply)" } else { "" }) + "`n" +
               "Cancel = make no changes"
        $answer = [System.Windows.Forms.MessageBox]::Show($Form, $msg, "Uninstall apps?",
            [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
            [System.Windows.Forms.MessageBoxIcon]::Warning,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)   # default to No (keep the apps)
        if ($answer -eq [System.Windows.Forms.DialogResult]::Cancel) {
            $lblStatus.Text = "Apply cancelled. No changes made."; $lblStatus.ForeColor = $clrSubtext
            return
        }
        if ($answer -eq [System.Windows.Forms.DialogResult]::No) {
            foreach ($task in $toUninstall) {
                [void]$toRevert.Remove($task)
                $CheckBoxes[$task.id].Checked = $true   # box matches the system again
                $noChange.Add("$($task.name) (kept installed)")
            }
            if ($toApply.Count -eq 0 -and $toRevert.Count -eq 0) {
                $lblStatus.Text = "Apps kept installed. No changes made."; $lblStatus.ForeColor = $clrSubtext
                return
            }
        }
    }

    # Removing apps (Remove tab) also asks first: Yes / No (skip them) / Cancel
    $toRemove = @($toApply | Where-Object { (Get-TaskTab $_) -eq "remove" })
    if ($toRemove.Count -gt 0) {
        $shortName = { param($tk) $tk.name -replace '^Remove ', '' -replace ' \(Optional\)$', '' }
        $uninst = @($toRemove | Where-Object { $Script:RemoveState[($_.id -replace '^remove_', '')] -eq "installed" })
        $clean  = @($toRemove | Where-Object { $Script:RemoveState[($_.id -replace '^remove_', '')] -eq "traces" })
        $others = $toApply.Count + $toRevert.Count - $toRemove.Count
        $msg = ""
        if ($uninst.Count) {
            $msg += "UNINSTALL with their own uninstallers:`n" + (($uninst | ForEach-Object { "    - $(& $shortName $_)" }) -join "`n") + "`n" +
                    "(If an uninstall fails you can then force remove it or take it out of startup.)`n`n"
        }
        if ($clean.Count) {
            $msg += "DELETE all leftover traces (folders and Prefetch entries) of:`n" + (($clean | ForEach-Object { "    - $(& $shortName $_)" }) -join "`n") + "`n" +
                    "WARNING: this deletes the apps' log files and the record that they ran here. Keep a copy first if you may need it as evidence.`n`n"
        }
        $msg = "Apply Changes will:`n`n" + $msg +
               "Yes = remove them`n" +
               "No = keep them" + $(if ($others -gt 0) { " ($others other change(s) still apply)" } else { "" }) + "`n" +
               "Cancel = make no changes"
        $answer = [System.Windows.Forms.MessageBox]::Show($Form, $msg, $(if ($clean.Count) { "Remove apps and delete traces?" } else { "Remove apps?" }),
            [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
            [System.Windows.Forms.MessageBoxIcon]::Warning,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button1)
        if ($answer -eq [System.Windows.Forms.DialogResult]::Cancel) {
            $lblStatus.Text = "Apply cancelled. No changes made."; $lblStatus.ForeColor = $clrSubtext
            return
        }
        if ($answer -eq [System.Windows.Forms.DialogResult]::No) {
            foreach ($task in $toRemove) {
                [void]$toApply.Remove($task)
                $noChange.Add("$($task.name) (kept)")
            }
            $toRemove = @()
            if ($toApply.Count -eq 0 -and $toRevert.Count -eq 0) {
                $lblStatus.Text = "Apps kept. No changes made."; $lblStatus.ForeColor = $clrSubtext
                return
            }
        }
    }

    if ($toApply.Count -eq 0 -and $toRevert.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "No changes detected.`n`nCheckboxes match the current system state.`nToggle a checkbox then click Apply Changes.",
            "Nothing to Do", "OK", "Information")
        return
    }

    $Script:ScanBusy = $true
    $btnApply.Enabled = $false; $btnScan.Enabled = $false
    $btnApply.Text = "Working..."; $btnApply.BackColor = [System.Drawing.Color]::FromArgb(50,90,180)
    $txtOutput.Clear()
    $successCount = 0; $failCount = 0

    # HKCU writes made by Apply_*/Revert_* below are queued (not executed
    # immediately) and flushed as ONE batch after the loop, so the whole
    # Apply pass costs at most one de-elevated process instead of one per
    # HKCU value. Non-HKCU work (HKLM, winget) still runs immediately and
    # only once, in this single pass -- nothing is run twice.
    #
    # Because writes are only placeholders until the flush, "success" as
    # reported by Invoke-Change during this loop is PROVISIONAL for any
    # task that touched HKCU. We track those provisional results, then
    # correct them (recompute counts, print a follow-up error line) once
    # the batch has actually been flushed and we know the real outcome.
    Start-HkcuWriteDefer
    $provisional = @{}   # taskId -> @{ Name; Action; Result }
    $failedRemoveIds = [System.Collections.Generic.List[string]]::new()   # Remove tab apps whose uninstall failed

    foreach ($task in $toApply) {
        $result = Invoke-Change -TaskId $task.id -TaskName $task.name -Action "apply" -OutputBox $txtOutput -StatusLabel $lblStatus
        $provisional[$task.id] = @{ Name = $task.name; Action = "applied" }
        $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        if ($result -eq "success") { Update-State $State $task.id @{ LastChanged=$ts; LastAction="applied" }; $successCount++ }
        else {
            $failCount++; $provisional.Remove($task.id)   # already a hard failure, not provisional
            if ((Get-TaskTab $task) -eq "remove") { $failedRemoveIds.Add(($task.id -replace '^remove_', '')) }
        }
    }
    foreach ($task in $toRevert) {
        $result = Invoke-Change -TaskId $task.id -TaskName $task.name -Action "revert" -OutputBox $txtOutput -StatusLabel $lblStatus
        $provisional[$task.id] = @{ Name = $task.name; Action = "reverted" }
        $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        if ($result -eq "success") { Update-State $State $task.id @{ LastChanged=$ts; LastAction="reverted" }; $successCount++ }
        else { $failCount++; $provisional.Remove($task.id) }
    }

    # Flush every queued HKCU write in one de-elevated process now.
    Stop-HkcuBatch -OutputBox $txtOutput -StatusLabel $lblStatus -ProgressVerb "Applying"
    $hkcuFailedTaskIds = Get-HkcuFailedTaskIds
    if ($hkcuFailedTaskIds) {
        $txtOutput.SelectionColor = $clrDanger
        foreach ($tid in $hkcuFailedTaskIds) {
            if (-not $provisional.ContainsKey($tid)) { continue }
            $info = $provisional[$tid]
            $txtOutput.AppendText("ERROR: $($info.Name) reported success but one or more registry changes actually failed (see details above / log).`r`n")
            $successCount--
            $failCount++
            # Undo the optimistic state write so LastAction/LastChanged reflect reality.
            Update-State $State $tid @{ LastAction = "error" }
        }
        $txtOutput.SelectionColor = $clrText
    }
    Reset-HkcuBatch

    # Uninstalls that failed: offer force remove / remove from startup
    if ($failedRemoveIds.Count -gt 0) {
        $txtOutput.SelectionColor = $clrWarn
        $txtOutput.AppendText("`r`n$($failedRemoveIds.Count) app(s) could not be uninstalled normally.`r`n")
        $did = Show-RemoveFallbackDialog -Ids @($failedRemoveIds) -Intro "These apps could not be uninstalled with their own uninstaller. Choose what to do with the ticked ones:"
        if ($did) { $txtOutput.SelectionColor = $clrSubtext; $txtOutput.AppendText("(The summary below counts the first uninstall attempt; the verify scan shows what is left.)`r`n") }
    }
    if ($noChange.Count -gt 0) {
        $txtOutput.SelectionColor = $clrSubtext
        $txtOutput.AppendText("`r`nSkipped (no change): $($noChange -join ', ')`r`n")
    }

    Save-State $State
    $summary = "Done: $successCount change(s) made"
    if ($failCount -gt 0) { $summary += ", $failCount failed" }
    $lblStatus.Text = $summary; $lblStatus.ForeColor = if ($failCount -gt 0) { $clrDanger } else { $clrSuccess }
    $txtOutput.SelectionColor = if ($failCount -gt 0) { $clrWarn } else { $clrSuccess }
    $txtOutput.AppendText("`r`n-----------------------------`r`n$summary`r`n")
    Write-Log $summary

    $txtOutput.SelectionColor = $clrSubtext; $txtOutput.AppendText("`r`nVerifying state...`r`n")
    [System.Windows.Forms.Application]::DoEvents()
    # Re-check only the tabs that had changes, not every task
    $changedTabs = @(@($toApply) + @($toRevert) | ForEach-Object { Get-TaskTab $_ } | Select-Object -Unique)
    # Removing apps can change what the Install tab shows too
    if ($changedTabs -contains "remove" -and $Script:ScannedTabs["install"] -and $changedTabs -notcontains "install") { $changedTabs += "install" }
    $counts = Invoke-ScanAll -OutputBox $txtOutput -Silent $true -Tabs $changedTabs
    $verify = "Verified: $($counts.Applied) active, $($counts.Pending) inactive"
    if ($counts.Errors -gt 0) { $verify += ", $($counts.Errors) errors" }
    $txtOutput.SelectionColor = $clrSubtext; $txtOutput.AppendText("$verify`r`n")
    $lblStatus.Text = "$summary  |  $verify"; Write-Log $verify

    $btnApply.Enabled = $true; $btnScan.Enabled = $true
    $btnApply.Text = "Apply Changes"; $btnApply.BackColor = $clrAccent
    $Script:ScanBusy = $false
    Invoke-TabScanIfNeeded
})

# =============================================================================
# CHECK FOR UPDATES  (startup + button)
# =============================================================================
function Invoke-UpdateCheck {
    # Returns $true when the tool is restarting into the new version.
    param([bool]$Silent = $false)
    if ($Script:ScanBusy -or -not $btnApply.Enabled) {
        if (-not $Silent) {
            $lblStatus.Text = "Finish the current scan or changes first."; $lblStatus.ForeColor = $clrWarn
        }
        return $false
    }

    $btnUpdate.Enabled = $false; $btnUpdate.Text = "Checking..."
    $lblStatus.Text = "Checking GitHub for updates..."; $lblStatus.ForeColor = $clrSubtext
    [System.Windows.Forms.Application]::DoEvents()
    $timeout = if ($Silent) { 5000 } else { 15000 }
    $info = Get-UpdateInfo -TimeoutMs $timeout
    $btnUpdate.Enabled = $true; $btnUpdate.Text = "Check for Updates"
    Write-Log "Update check: $($info.Status) - $($info.Message)"

    switch ($info.Status) {
        "current" {
            $lblStatus.Text = $info.Message; $lblStatus.ForeColor = $clrSuccess
            if (-not $Silent) {
                $txtOutput.SelectionColor = $clrSuccess
                $txtOutput.AppendText("$($info.Message)`r`n")
            }
            return $false
        }
        "error" {
            $lblStatus.Text = "Update check failed (see output)"; $lblStatus.ForeColor = $clrWarn
            $txtOutput.SelectionColor = $clrSubtext
            $txtOutput.AppendText("Update check: $($info.Message)`r`n")
            return $false
        }
    }

    $txtOutput.SelectionColor = $clrAccent
    $txtOutput.AppendText("$($info.Message)`r`n")
    $lblStatus.Text = "Update available"; $lblStatus.ForeColor = $clrAccent
    $answer = [System.Windows.Forms.MessageBox]::Show($Form,
        "A newer version of Auto Config Tool is available on GitHub.`n`nUpdate now and restart the tool? Checkbox changes you haven't applied yet will be lost.",
        "Update available",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Information)
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
        $txtOutput.SelectionColor = $clrSubtext
        $txtOutput.AppendText("Update skipped. Use Check for Updates to install it later.`r`n")
        return $false
    }

    if (-not (Install-Update $info)) {
        $lblStatus.Text = "Update failed (see log)"; $lblStatus.ForeColor = $clrWarn
        $txtOutput.SelectionColor = $clrWarn
        $txtOutput.AppendText("Update failed; this version was left in place. See the log for details.`r`n")
        return $false
    }
    $txtOutput.SelectionColor = $clrSuccess
    $txtOutput.AppendText("Updated. Restarting...`r`n")
    [System.Windows.Forms.Application]::DoEvents()
    Write-Log "Restarting after self-update."
    Restart-AutoConfigTool
    $Form.Close()
    return $true
}

$btnUpdate.Add_Click({ [void](Invoke-UpdateCheck -Silent $false) })

# =============================================================================
# LAUNCH
# =============================================================================
Write-Log "AutoConfigTool opened."
$Form.Add_Shown({
    $Form.Activate()
    $split.SplitterDistance = [int]($split.Width / 2)

    # Show detected OS in the output pane
    $osLabel = "Windows $($Script:OsInfo.Major) (build $($Script:OsBuild))"
    $txtOutput.SelectionColor = $clrSubtext
    $txtOutput.AppendText("Detected OS: $osLabel`r`n")
    if (-not $Script:Is_Win11) {
        $txtOutput.SelectionColor = $clrUnknown
        $txtOutput.AppendText("Windows 10 detected -- Windows 11-only tasks are disabled.`r`n")
    }
    if ($Script:TaskConfigInfo) {
        $txtOutput.SelectionColor = $clrSubtext
        $txtOutput.AppendText("$($Script:TaskConfigInfo)`r`n")
    }
    foreach ($note in $Script:TaskConfigNotes) {
        $txtOutput.SelectionColor = $clrWarn
        $txtOutput.AppendText("AutoConfigTool.ini: $note`r`n")
    }
    $txtOutput.AppendText("`r`n")

    # Offer the latest version from GitHub before doing anything else
    if (Invoke-UpdateCheck -Silent $true) { return }

    # Remove Group Policy values left by older versions of this tool
    $legacy = @(Remove-LegacyPolicyValues)
    if ($legacy.Count -gt 0) {
        $txtOutput.SelectionColor = $clrWarn
        $txtOutput.AppendText("Removed $($legacy.Count) policy setting(s) left by an older version of this tool (these caused `"managed by your organization`" messages):`r`n")
        $txtOutput.SelectionColor = $clrText
        foreach ($l in $legacy) { $txtOutput.AppendText("  - $l`r`n") }
        $txtOutput.SelectionColor = $clrSubtext
        $txtOutput.AppendText("Settings take full effect after the next sign-out or restart. Re-apply any of those tasks below to use the new method.`r`n`r`n")
    }

    # Only Configure is scanned at startup; every other tab scans the first time it is opened
    $Script:ScanBusy = $true
    $btnScan.Enabled = $false; $btnApply.Enabled = $false
    $counts  = Invoke-ScanAll -OutputBox $txtOutput -Silent $true -Tabs @("config")
    $btnScan.Enabled = $true; $btnApply.Enabled = $true
    $Script:ScanBusy = $false
    $summary = "Startup scan: $($counts.Applied) active, $($counts.Pending) inactive"
    if ($counts.Errors -gt 0) { $summary += ", $($counts.Errors) errors" }
    $lblStatus.Text = $summary; $lblStatus.ForeColor = $clrSuccess
    $txtOutput.SelectionColor = $clrSubtext
    $txtOutput.AppendText("$summary`r`nToggle checkboxes to make changes, then click Apply Changes.`r`n")
    Write-Log "$summary  [$osLabel]"
    Invoke-TabScanIfNeeded   # in case another tab was opened during the startup scan
})
[void]$Form.ShowDialog()