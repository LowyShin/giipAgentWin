# ============================================================================
# ProcessCleanup.ps1
# Purpose: startup housekeeping for giipAgent3.ps1, run AFTER the agent lock is
#          acquired:
#            1) log free commit / free RAM (WARN + top memory consumers when low)
#            2) kill leftover agent processes of THIS install folder:
#               - hung instances older than the age threshold
#               - step workers whose parent process is gone (orphans)
#
# Safety rules:
#   - A process is a candidate ONLY if it is powershell/pwsh/conhost and its
#     command line runs one of our three entry scripts with "-File <ScriptDir>\...".
#     Other installs and unrelated processes are never touched.
#   - The current process and all of its ancestors are never touched.
#   - If the WMI query is slow or fails, cleanup is skipped and the agent goes on.
#   - Nothing here kills other people's processes to free memory, or forces the
#     OS to release memory.
#
# Requires: Write-GiipLog (lib/Common.ps1) and Stop-GiipProcessTree
#           (lib/ProcessLock.ps1).
# ============================================================================

# Queries a WMI class with a CIM operation timeout. A slow or failing WMI
# service comes back as Ok=$false so the caller can skip and carry on.
# Deliberately runs in the CURRENT runspace: on a starved machine opening a new
# runspace can take as long as starting PowerShell itself (measured: a bare
# "1+1" did not finish within 600s), which would make cleanup always skip.
# -Query is only for tests.
function Invoke-GiipWmiQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ClassName,
        [int]$TimeoutSec = 30,
        [scriptblock]$Query = {
            param($Class, $Timeout)
            Get-CimInstance -ClassName $Class -OperationTimeoutSec $Timeout -ErrorAction Stop
        }
    )
    try {
        $items = @(& $Query $ClassName $TimeoutSec)
        return [pscustomobject]@{ Ok = $true; Items = $items; Error = "" }
    } catch {
        return [pscustomobject]@{ Ok = $false; Items = @(); Error = "$($_.Exception.Message)" }
    }
}

# Returns the agent entry script name this command line runs from ScriptDir,
# or $null when the process is not one of ours.
function Get-GiipAgentScriptName {
    [CmdletBinding()]
    param(
        [string]$ProcessName,
        [string]$CommandLine,
        [Parameter(Mandatory)][string]$ScriptDir
    )
    if (-not $CommandLine) { return $null }
    if ($ProcessName -notmatch '^(?i)(powershell|pwsh|conhost)(\.exe)?$') { return $null }

    $line = $CommandLine.Replace('/', '\')
    $dir = [regex]::Escape($ScriptDir.Replace('/', '\').TrimEnd('\'))
    foreach ($name in @("giipAgent3-launcher.ps1", "giipAgent3.ps1", "giipAgentWorker.ps1")) {
        $file = $dir + '\\' + [regex]::Escape($name)
        $match = [regex]::Match($line, '(?i)(?<=^|\s)-File\s+("' + $file + '"|' + $file + '(?=\s|$))')
        if ($match.Success) {
            # "-File" quoted inside an inline command is not an agent process.
            $head = $line.Substring(0, $match.Index)
            if ($head -match '(?i)\s-(c|command|e|ec|enc|encodedcommand)\s') { return $null }
            return $name
        }
    }
    return $null
}

# Returns the parent process entry, or $null when the parent is gone. A "parent"
# that was created after the child only reuses the parent's PID.
function Get-GiipLiveParent {
    param([Parameter(Mandatory)]$Process, [Parameter(Mandatory)][hashtable]$ById)
    $parent = $ById[[int]$Process.ParentProcessId]
    if (-not $parent) { return $null }
    if ([int]$parent.ProcessId -eq [int]$Process.ProcessId) { return $null }
    if ($parent.CreationDate -and $Process.CreationDate -and $parent.CreationDate -gt $Process.CreationDate) { return $null }
    return $parent
}

# Pure selection logic (no side effects) so it can be tested with fake data.
function Select-GiipLeftoverProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Processes,
        [Parameter(Mandatory)][string]$ScriptDir,
        [Parameter(Mandatory)][int]$SelfPid,
        [Parameter(Mandatory)][int]$AgeThresholdMinutes,
        [datetime]$Now = (Get-Date)
    )
    $byId = @{}
    foreach ($p in $Processes) { $byId[[int]$p.ProcessId] = $p }

    # Never touch ourselves or our ancestors (the conhost that launched us also
    # carries our script path on its command line).
    $protected = @{ $SelfPid = $true }
    $cursor = $byId[$SelfPid]
    while ($cursor) {
        $cursor = Get-GiipLiveParent -Process $cursor -ById $byId
        if (-not $cursor -or $protected.ContainsKey([int]$cursor.ProcessId)) { break }
        $protected[[int]$cursor.ProcessId] = $true
    }

    $selected = @()
    foreach ($p in $Processes) {
        $processId = [int]$p.ProcessId
        if ($protected.ContainsKey($processId)) { continue }
        $scriptName = Get-GiipAgentScriptName -ProcessName $p.Name -CommandLine $p.CommandLine -ScriptDir $ScriptDir
        if (-not $scriptName) { continue }
        if (-not $p.CreationDate) { continue }

        $ageMinutes = ($Now - $p.CreationDate).TotalMinutes
        $reason = $null
        if ($ageMinutes -ge $AgeThresholdMinutes) {
            $reason = "Stale"
        } elseif ($scriptName -eq "giipAgentWorker.ps1") {
            # A worker is a conhost wrapper plus powershell. Climb over our own
            # worker processes; if the top one has no live parent, the
            # supervisor that should reap it is gone.
            $top = $p
            $seen = @{ $processId = $true }
            while ($true) {
                $parent = Get-GiipLiveParent -Process $top -ById $byId
                if (-not $parent) { $reason = "OrphanWorker"; break }
                if ($seen.ContainsKey([int]$parent.ProcessId)) { break }
                $seen[[int]$parent.ProcessId] = $true
                $parentScript = Get-GiipAgentScriptName -ProcessName $parent.Name -CommandLine $parent.CommandLine -ScriptDir $ScriptDir
                if ($parentScript -ne "giipAgentWorker.ps1") { break }
                $top = $parent
            }
        }
        if (-not $reason) { continue }

        $selected += [pscustomobject]@{
            ProcessId    = $processId
            Name         = $p.Name
            Script       = $scriptName
            Reason       = $reason
            AgeMinutes   = [math]::Round($ageMinutes, 1)
            CreationDate = $p.CreationDate
        }
    }
    # Oldest first: parents are older than children, so tree kills start on top.
    return @($selected | Sort-Object -Property CreationDate)
}

function Invoke-GiipAgentProcessCleanup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptDir,
        [int]$AgeThresholdMinutes = 50,
        [int]$QueryTimeoutSec = 30,
        [scriptblock]$Query = $null
    )
    $wmiArgs = @{ ClassName = "Win32_Process"; TimeoutSec = $QueryTimeoutSec }
    if ($Query) { $wmiArgs.Query = $Query }
    # NOTE: PowerShell variables are case-insensitive - do not name this $query
    # (that is the [scriptblock]$Query parameter).
    $result = Invoke-GiipWmiQuery @wmiArgs
    if (-not $result.Ok -or $result.Items.Count -eq 0) {
        Write-GiipLog "WARN" "[Cleanup] Process query unavailable ($($result.Error)) - leftover process cleanup skipped."
        return
    }

    $targets = @(Select-GiipLeftoverProcess -Processes $result.Items -ScriptDir $ScriptDir -SelfPid $PID -AgeThresholdMinutes $AgeThresholdMinutes)
    if ($targets.Count -eq 0) {
        Write-GiipLog "INFO" "[Cleanup] No leftover agent processes for $ScriptDir."
        return
    }

    foreach ($t in $targets) {
        $label = "PID=$($t.ProcessId) $($t.Name) script=$($t.Script) reason=$($t.Reason) age=$($t.AgeMinutes)min"
        $live = Get-Process -Id $t.ProcessId -ErrorAction SilentlyContinue
        if (-not $live) {
            Write-GiipLog "WARN" "[Cleanup] Leftover already gone (exited or killed with its parent tree): $label"
            continue
        }
        # The query may have been slow: make sure the PID is still the same process.
        $samePid = $false
        try { $samePid = ([math]::Abs(($live.StartTime - $t.CreationDate).TotalSeconds) -lt 2) } catch { $samePid = $false }
        if (-not $samePid) {
            Write-GiipLog "WARN" "[Cleanup] PID reused or start time unreadable, not killing: $label"
            continue
        }
        try {
            Stop-GiipProcessTree -ProcessId $t.ProcessId
            Write-GiipLog "WARN" "[Cleanup] Killed leftover process tree: $label"
        } catch {
            Write-GiipLog "ERROR" "[Cleanup] Failed to kill leftover process tree: $label ($_)"
        }
    }
}

# Logs free commit / RAM. When below the threshold, lists the top memory
# consumers. Read-only: it never kills or trims anything.
function Write-GiipStartupMemoryStatus {
    [CmdletBinding()]
    param(
        $Config = $null,
        [int]$MinFreeCommitMB = 2048,
        [int]$MinFreeRamMB = 512,
        [int]$TopCount = 5,
        [int]$QueryTimeoutSec = 30
    )
    if ($Config) {
        $parsed = 0
        if ($Config['memwarn_commit_mb'] -and [int]::TryParse("$($Config['memwarn_commit_mb'])".Trim(), [ref]$parsed) -and $parsed -gt 0) { $MinFreeCommitMB = $parsed }
        $parsed = 0
        if ($Config['memwarn_ram_mb'] -and [int]::TryParse("$($Config['memwarn_ram_mb'])".Trim(), [ref]$parsed) -and $parsed -gt 0) { $MinFreeRamMB = $parsed }
    }

    $query = Invoke-GiipWmiQuery -ClassName "Win32_OperatingSystem" -TimeoutSec $QueryTimeoutSec
    $low = $true
    if ($query.Ok -and $query.Items.Count -gt 0) {
        $os = $query.Items[0]
        # Win32_OperatingSystem reports KB. "Virtual memory" here is the commit limit.
        $freeRam = [int][math]::Round($os.FreePhysicalMemory / 1KB)
        $freeCommit = [int][math]::Round($os.FreeVirtualMemory / 1KB)
        $commitLimit = [int][math]::Round($os.TotalVirtualMemorySize / 1KB)
        $text = "[Memory] freeCommit=${freeCommit}MB / commitLimit=${commitLimit}MB, freeRAM=${freeRam}MB"
        $low = ($freeCommit -lt $MinFreeCommitMB) -or ($freeRam -lt $MinFreeRamMB)
        if (-not $low) {
            Write-GiipLog "INFO" $text
            return
        }
        Write-GiipLog "WARN" "$text - below threshold (commit<${MinFreeCommitMB}MB or RAM<${MinFreeRamMB}MB). Top consumers follow."
    } else {
        Write-GiipLog "WARN" "[Memory] Memory status unavailable ($($query.Error))."
        return
    }

    $top = @(Get-Process -ErrorAction SilentlyContinue | Sort-Object -Property PrivateMemorySize64 -Descending | Select-Object -First $TopCount)
    foreach ($p in $top) {
        Write-GiipLog "WARN" "[Memory] top: name=$($p.ProcessName) PID=$($p.Id) privateBytes=$($p.PrivateMemorySize64)"
    }
}
