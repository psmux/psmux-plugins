#!/usr/bin/env pwsh
# psmux-resurrect: Restore saved environment
# Restores: sessions, windows, panes, layouts, active pane per window,
#           zoomed panes, pane titles, running processes (configurable),
#           window flags, active window selection
param([string]$InitialSession = '')
$ErrorActionPreference = 'Continue'

# psmux refuses `new-session` when PSMUX_SESSION/PSMUX_ACTIVE is set
# (psmux/src/main.rs:627), even with -d which cannot nest a UI. This
# script only issues detached new-session calls, so opt out of the guard
# via the documented override (psmux/src/main.rs:3120). Preserves
# PSMUX_TARGET_SESSION (server routing) and tool-detection signals.
$env:PSMUX_ALLOW_NESTING = '1'

function Get-PsmuxBin {
    foreach ($n in @('psmux','pmux','tmux')) {
        $b = Get-Command $n -ErrorAction SilentlyContinue
        if ($b) { return $b.Source }
    }
    return 'psmux'
}

$PSMUX = Get-PsmuxBin

# Plugin root (this file lives in <plugin>/scripts/)
$PLUGIN_DIR = Split-Path $PSScriptRoot -Parent

# Strategy mechanism: load helper for per-program restore strategies
. (Join-Path $PSScriptRoot 'strategy.ps1')

# --- Progress indicator helpers ---
# A persistent message is exposed via the @resurrect-status user option so
# users can render it in status-right with #{@resurrect-status}. We also
# push the same string via display-message so users without that integration
# still see it as a toast.
#
# NOTE: psmux interprets `display-message -d 0` as "0ms = never show" (the
# guard in server/mod.rs reads `if elapsed < display_time`, so 0 always
# fails). tmux treats 0 as "indefinite"; psmux does not. We use a large
# duration (60s) instead so the toast stays put long enough to outlast a
# normal restore loop; each successive Show-Progress call refreshes it.
$BAR_WIDTH = 14
$PROGRESS_TOAST_MS = 60000
$SUMMARY_TOAST_MS = 5000

function Set-ResurrectStatus([string]$msg) {
    & $PSMUX set-option -g '@resurrect-status' $msg 2>&1 | Out-Null
}

function Clear-ResurrectStatus {
    & $PSMUX set-option -gu '@resurrect-status' 2>&1 | Out-Null
}

function Format-ProgressBar([int]$current, [int]$total) {
    if ($total -le 0) { $total = 1 }
    $filled = [int]([math]::Floor(($current / $total) * $BAR_WIDTH))
    if ($filled -lt 0) { $filled = 0 }
    if ($filled -gt $BAR_WIDTH) { $filled = $BAR_WIDTH }
    $empty = $BAR_WIDTH - $filled
    return ('[' + ('#' * $filled) + ('-' * $empty) + ']')
}

function Show-Progress([int]$current, [int]$total, [string]$sessionName) {
    $bar = Format-ProgressBar -current $current -total $total
    $msg = "psmux-resurrect: restoring $bar $current/$total  $sessionName"
    Set-ResurrectStatus $msg
    & $PSMUX display-message -d $PROGRESS_TOAST_MS $msg 2>&1 | Out-Null
}

# Resolve save directory (support @resurrect-dir option)
$RESURRECT_DIR = Join-Path $env:USERPROFILE '.psmux\resurrect'
try {
    $customDir = (& $PSMUX show-options -gv '@resurrect-dir' 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and $customDir -and $customDir -ne '' -and $customDir -notmatch 'unknown option|error|no server|not found|refused') {
        $customDir = $customDir -replace '^~', $env:USERPROFILE
        $customDir = $customDir -replace '\$HOME', $env:USERPROFILE
        $RESURRECT_DIR = $customDir
    }
} catch {}
$lastFile = Join-Path $RESURRECT_DIR 'last'

if (-not (Test-Path $lastFile)) {
    & $PSMUX display-message "No saved environment found!" 2>&1 | Out-Null
    Write-Host "psmux-resurrect: No save file found" -ForegroundColor Red
    exit 1
}

$saveFile = (Get-Content $lastFile -Raw).Trim()
if (-not (Test-Path $saveFile)) {
    & $PSMUX display-message "Save file not found: $saveFile" 2>&1 | Out-Null
    exit 1
}

# Share one lock across this user's sessions, terminal windows and Continuum hooks.
$userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$restoreMutex = [Threading.Mutex]::new($false, "Global\psmux-resurrect-restore-$userSid")
$ownsRestoreMutex = $false
try {
    try { $ownsRestoreMutex = $restoreMutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $ownsRestoreMutex = $true }
    if (-not $ownsRestoreMutex) {
        Write-Host 'psmux-resurrect: another restore is in progress; skipping this request.'
        exit 0
    }
    $env_data = Get-Content $saveFile -Raw | ConvertFrom-Json

    # --- Build process restore list ---
    # Default processes to restore (Windows equivalents of tmux defaults)
    $defaultProcesses = @('python','python3','node','npm','ssh','wsl','htop','vim','nvim','less','more','tail')

    # Check user configured process list
    $userProcs = ''
    try {
        $userProcs = (& $PSMUX show-options -gv '@resurrect-processes' 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) { $userProcs = '' }
    } catch { $userProcs = '' }
    $restoreProcesses = $true
    $restoreAllProcesses = $false
    $processList = @()

    if ($userProcs -eq 'false') {
        $restoreProcesses = $false
    } elseif ($userProcs -eq ':all:') {
        $restoreAllProcesses = $true
    } elseif ($userProcs -and $userProcs -notmatch 'unknown option|error|no server|not found|refused') {
        # Combine default + user processes
        $processList = $defaultProcesses + ($userProcs -split '\s+' | Where-Object { $_ })
    } else {
        $processList = $defaultProcesses
    }

    function Should-RestoreProcess {
        param([string]$Command)
        if (-not $restoreProcesses) { return $false }
        if ($restoreAllProcesses) { return $true }
        if ([string]::IsNullOrWhiteSpace($Command)) { return $false }
        $cmdBase = ($Command -split '[\\/]' | Select-Object -Last 1) -replace '\.exe$',''
        foreach ($proc in $processList) {
            $procClean = $proc.Trim().Trim('"').Trim("'")
            if ($procClean.StartsWith('~')) {
                # Tilde match: command contains the string anywhere
                $match = $procClean.Substring(1)
                if ($Command -match [regex]::Escape($match)) { return $true }
            } else {
                # Exact base name match
                if ($cmdBase -eq $procClean) { return $true }
            }
        }
        return $false
    }

    # Check @resurrect-overwrite option. Default off: a running session is
    # kept and only the saved windows it is missing (by window index, the way
    # tmux-resurrect's window_exists works) are added to it. When 'on', a
    # session with the same saved name is killed and recreated from the save.
    $overwriteExisting = $false
    try {
        $overwriteOpt = (& $PSMUX show-options -gv '@resurrect-overwrite' 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $overwriteOpt -eq 'on') { $overwriteExisting = $true }
    } catch {}

    # Continuum passes the session that triggered startup. Resolve its short
    # name through psmux, since the hook's routing name can include a namespace.
    $initialSessionName = $null
    if ($InitialSession -and -not $overwriteExisting) {
        $names = @(& $PSMUX display-message -p -t "${InitialSession}:" '#{session_name}' 2>$null)
        if ($LASTEXITCODE -eq 0 -and $names.Count -eq 1) { $initialSessionName = $names[0] }
    }

    $totalSessions = $env_data.sessions.Count
    $startTime = Get-Date

    # Everything written to stdout here ends up in the run-shell popup when
    # restore is bound to a key, so keep it to a few lines: a header naming
    # the save, one line per restored session, one line for all skips.
    Write-Host "psmux-resurrect: restoring $totalSessions sessions from $(Split-Path $saveFile -Leaf)" -ForegroundColor DarkGray
    $restoredCount = 0
    $overwrittenCount = 0
    $skipped = @()          # running and already complete: left alone
    $reused = @()           # running, missing windows were added (name (N windows))
    $reusedWindows = 0
    $failed = @()
    $totalWindows = 0

    # Return the first whole-line pane id (%N) in $raw, or $null. Match whole
    # lines only: stderr is merged in, so other output can contain a stray %N.
    function Get-PaneId([object]$raw) {
        foreach ($line in @($raw)) {
            $t = "$line".Trim()
            if ($t -match '^%\d+$') { return $t }
        }
        return $null
    }

    # Restore a window's panes.
    function Restore-WindowPanes {
        param($win, [string]$initialPaneId, [string]$WindowTarget = '')

        # Without the initial pane's id we can't target this window, so skip it.
        if (-not $initialPaneId) { return }

        # split-window and select-layout are routed by recency when given a bare
        # %id, so with a second session alive they can land on the wrong server
        # (psmux 3.3.8; fixed in core after this). A caller that knows the
        # window's session:index passes it and those two commands use it; the
        # per-pane commands below resolve %id owners correctly and keep it.
        $splitTarget = if ($WindowTarget) { $WindowTarget } else { $initialPaneId }

        # Ordered pane ids for this window: initial pane, then one per split,
        # in creation order (1:1 with $win.panes). Split entries may be $null.
        $paneIds = @($initialPaneId)
        if ($win.panes.Count -gt 1) {
            for ($p = 1; $p -lt $win.panes.Count; $p++) {
                $pDir = if ($win.panes[$p].directory) { $win.panes[$p].directory } else { $env:USERPROFILE }
                $paneIds += Get-PaneId (& $PSMUX split-window -t $splitTarget -c $pDir -P -F '#{pane_id}' 2>&1)
            }
        }

        # Replay the saved layout so split orientations and sizes match the original
        if ($win.layout) {
            & $PSMUX select-layout -t $splitTarget $win.layout 2>&1 | Out-Null
        }

        # Select the active pane last: select-pane -T and send-keys, used
        # below, both move the active pane.
        $activePaneId = $null
        for ($ti = 0; $ti -lt $win.panes.Count; $ti++) {
            $paneId = $paneIds[$ti]
            if (-not $paneId) { continue }
            $pane = $win.panes[$ti]
            if ($pane.title) {
                & $PSMUX select-pane -t $paneId -T $pane.title 2>&1 | Out-Null
            }
            if ($pane.active -eq $true) { $activePaneId = $paneId }
            if ($restoreProcesses -and $pane.command -and (Should-RestoreProcess $pane.command)) {
                # A per-program strategy (@resurrect-strategy-<prog>) may swap the
                # saved command for a better one; on any failure it hands back the
                # original, so this can never block the restore.
                $paneDir = if ($pane.directory) { $pane.directory } else { $env:USERPROFILE }
                $sendCmd = Get-StrategyCommand `
                    -OriginalCommand $pane.command `
                    -Directory $paneDir `
                    -PsmuxBin $PSMUX `
                    -PluginDir $PLUGIN_DIR
                & $PSMUX send-keys -t $paneId $sendCmd Enter 2>&1 | Out-Null
                Start-Sleep -Milliseconds 200
            }
        }
        if ($activePaneId) {
            & $PSMUX select-pane -t $activePaneId 2>&1 | Out-Null
        }

        # Re-zoom the active pane (the pane that was zoomed).
        if ($win.zoomed -eq $true -and $win.panes.Count -gt 1 -and $activePaneId) {
            & $PSMUX resize-pane -Z -t $activePaneId 2>&1 | Out-Null
        }

        # Report this window's real active pane id back to the caller: the
        # end-of-session "select active window" step below targets a window by
        # one of its pane ids, and psmux's target resolution for select-window
        # also re-activates that specific pane as a side effect (confirmed
        # against the real binary: `select-window -t <pane-id>` makes that exact
        # pane active). Without this, selecting the active window can silently
        # clobber the active-pane choice made above whenever the active pane
        # isn't the window's first pane.
        return $activePaneId
    }


    for ($si = 0; $si -lt $totalSessions; $si++) {
        $session = $env_data.sessions[$si]
        $sessionName = $session.name

        Show-Progress -current ($si + 1) -total $totalSessions -sessionName $sessionName

        # Check if session already exists
        $null = & $PSMUX has-session -t $sessionName 2>&1
        if ($LASTEXITCODE -eq 0) {
            if (-not $overwriteExisting) {
                # Keep the running session and add only the saved windows it no
                # longer has. Windows are matched by their saved index, which is
                # stable across the save and the live server; names are not (an
                # unnamed window is called after whatever runs in it, and several
                # windows commonly share 'pwsh'). Windows already present are not
                # touched, and the session's active window is left where it is,
                # except for Continuum's sole initial pane during startup.
                $startupWindow = $null
                $startupPane = $null
                if ($sessionName -ceq $initialSessionName) {
                    $rows = @(& $PSMUX list-panes -s -t $InitialSession -F '#{window_index}|#{pane_index}' 2>$null)
                    if ($LASTEXITCODE -eq 0 -and $rows.Count -eq 1 -and "$($rows[0])" -match '^(\d+)\|(\d+)$') {
                        $startupWindow = [int]$Matches[1]
                        $startupPane = "${sessionName}:$startupWindow.$($Matches[2])"
                    }
                }
                $liveIndexes = @{}
                $activeBefore = $null
                foreach ($line in @(& $PSMUX list-windows -t $sessionName -F '#{window_index}|#{window_active}' 2>&1)) {
                    if ("$line" -match '^\s*(\d+)\|(\d)') {
                        $liveIndexes[[int]$Matches[1]] = $true
                        if ($Matches[2] -eq '1') { $activeBefore = [int]$Matches[1] }
                    }
                }
                $added = 0
                $startupRestored = $false
                $savedActivePane = $null
                foreach ($win in @($session.windows)) {
                    $winDir = if ($win.panes -and $win.panes[0].directory) { $win.panes[0].directory } else { $env:USERPROFILE }
                    if ($liveIndexes.ContainsKey([int]$win.index)) {
                        if ($null -eq $startupWindow -or [int]$win.index -ne $startupWindow) { continue }
                        # Startup owns this pane until restore finishes. Use a
                        # qualified target: pane ids repeat across servers.
                        & $PSMUX respawn-pane -k -t $startupPane -c $winDir 2>&1 | Out-Null
                        if ($LASTEXITCODE -ne 0) { throw "Could not restart startup pane $startupPane" }
                        if ($win.name) { & $PSMUX rename-window -t "${sessionName}:$($win.index)" $win.name 2>&1 | Out-Null }
                        $winPaneId = $startupPane
                        $startupRestored = $true
                    } else {
                        # psmux's new-window cannot create at a free index directly
                        # (tmux can), so create detached at the next free slot and
                        # move the window to its saved index afterwards.
                        $newWinArgs = @('-d', '-t', "${sessionName}:", '-c', $winDir)
                        if ($win.name) { $newWinArgs += @('-n', $win.name) }
                        $winPaneId = Get-PaneId (& $PSMUX new-window @newWinArgs -P -F '#{pane_id}' 2>&1)
                        if (-not $winPaneId) { continue }
                        $gotIndex = (& $PSMUX display-message -p -t $winPaneId '#{window_index}' 2>&1 | Out-String).Trim()
                        if ($gotIndex -match '^\d+$' -and [int]$gotIndex -ne [int]$win.index) {
                            & $PSMUX move-window -s "${sessionName}:$gotIndex" -t "${sessionName}:$($win.index)" 2>&1 | Out-Null
                        }
                        $added++
                    }
                    $activePane = Restore-WindowPanes -win $win -initialPaneId $winPaneId -WindowTarget "${sessionName}:$($win.index)"
                    if ($win.active -eq $true) { $savedActivePane = $activePane }
                }
                if ($startupRestored -and $savedActivePane) {
                    & $PSMUX select-window -t $savedActivePane 2>&1 | Out-Null
                    & $PSMUX select-pane -t $savedActivePane 2>&1 | Out-Null
                } elseif ($added -gt 0 -and $null -ne $activeBefore) {
                    # new-window -d and move-window can still shift focus; put the
                    # running session back on the window its user had selected.
                    & $PSMUX select-window -t "${sessionName}:$activeBefore" 2>&1 | Out-Null
                }
                if ($startupRestored) {
                    $restoredCount++
                    $totalWindows += $added + 1
                    Write-Host "  Restored startup session: $sessionName ($($added + 1) windows)" -ForegroundColor Green
                } elseif ($added -gt 0) {
                    $reused += "$sessionName ($added windows)"
                    $reusedWindows += $added
                    Write-Host "  Kept running session: $sessionName ($added missing windows added)" -ForegroundColor Green
                } else {
                    $skipped += $sessionName
                }
                continue
            }

            Write-Host "  Session '$sessionName' already exists, overwriting (@resurrect-overwrite on)" -ForegroundColor Yellow
            & $PSMUX kill-session -t $sessionName 2>&1 | Out-Null

            # Wait for the kill to land before recreating; a session name that's
            # still tearing down would make the new-session below silently no-op.
            $killed = $false
            for ($k = 0; $k -lt 20; $k++) {
                Start-Sleep -Milliseconds 100
                $null = & $PSMUX has-session -t $sessionName 2>&1
                if ($LASTEXITCODE -ne 0) { $killed = $true; break }
            }
            if (-not $killed) {
                Write-Host "  Failed to kill existing session '$sessionName' for overwrite" -ForegroundColor Red
                $failed += $sessionName
                continue
            }
            $overwrittenCount++
        }

        # Create session with first window
        $firstWindow = $session.windows | Select-Object -First 1
        $firstDir = if ($firstWindow.panes -and $firstWindow.panes[0].directory) {
            $firstWindow.panes[0].directory
        } else {
            $env:USERPROFILE
        }

        # Create the session's first window (named from the save) and capture its pane id.
        $nameArg = if ($firstWindow.name) { @('-n', $firstWindow.name) } else { @() }
        $out = & $PSMUX new-session -d -s $sessionName -c $firstDir @nameArg -P -F '#{pane_id}' 2>&1
        $firstPaneId = Get-PaneId $out

        # Wait for session to be ready
        $ready = $false
        for ($w = 0; $w -lt 40; $w++) {
            Start-Sleep -Milliseconds 250
            $null = & $PSMUX has-session -t $sessionName 2>&1
            if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        }
        if (-not $ready) {
            Write-Host "  Failed to create session '$sessionName'" -ForegroundColor Red
            $failed += $sessionName
            continue
        }

        # Restore first window
        $windowPaneIds = @($firstPaneId)
        $windowActivePaneIds = @(Restore-WindowPanes -win $firstWindow -initialPaneId $firstPaneId)

        # Create and restore remaining windows
        $remainingWindows = $session.windows | Select-Object -Skip 1
        foreach ($win in $remainingWindows) {
            $winDir = if ($win.panes -and $win.panes[0].directory) {
                $win.panes[0].directory
            } else {
                $env:USERPROFILE
            }

            $newWinArgs = @("-t", "${sessionName}:", "-c", $winDir)
            if ($win.name) {
                $newWinArgs = @("-t", "${sessionName}:", "-n", $win.name, "-c", $winDir)
            }
            $winPaneId = Get-PaneId (& $PSMUX new-window @newWinArgs -P -F '#{pane_id}' 2>&1)
            $windowPaneIds += $winPaneId
            $windowActivePaneIds += (Restore-WindowPanes -win $win -initialPaneId $winPaneId)
        }

        # Select the active window (do this last so it sticks).
        $savedWindows = @($session.windows)
        for ($i = 0; $i -lt $savedWindows.Count; $i++) {
            if ($savedWindows[$i].active -eq $true) {
                if ($i -lt $windowPaneIds.Count -and $windowPaneIds[$i]) {
                    & $PSMUX select-window -t $windowPaneIds[$i] 2>&1 | Out-Null
                    # select-window with a pane-id target also re-activates that
                    # specific pane, which can be the wrong one within this window
                    # (see comment in Restore-WindowPanes). Re-assert the window's
                    # real active pane now that the window itself is selected.
                    if ($i -lt $windowActivePaneIds.Count -and $windowActivePaneIds[$i]) {
                        & $PSMUX select-pane -t $windowActivePaneIds[$i] 2>&1 | Out-Null
                    }
                }
                break
            }
        }

        $restoredCount++
        $totalWindows += $session.windows.Count
        Write-Host "  Restored session: $sessionName ($($session.windows.Count) windows)" -ForegroundColor Green
    }

    if ($skipped.Count -gt 0) {
        # A saved session that is still running with every saved window present
        # is left alone. Collapse the whole list into one line: a save made from
        # a server that outlived its terminal window can hold dozens (issue #35).
        $shown = @($skipped | Select-Object -First 8)
        $more = if ($skipped.Count -gt $shown.Count) { " and $($skipped.Count - $shown.Count) more" } else { '' }
        Write-Host "  Still running and complete, left alone: $($shown -join ', ')$more" -ForegroundColor Yellow
        Write-Host "  (attach with 'psmux attach -t <name>', or set @resurrect-overwrite 'on' to recreate them from the save)" -ForegroundColor DarkGray
    }

    $elapsed = ((Get-Date) - $startTime).TotalSeconds
    $elapsedStr = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, "{0:F1}s", $elapsed)

    $summary = "psmux-resurrect: restored $restoredCount sessions, $totalWindows windows in $elapsedStr"
    if ($overwrittenCount -gt 0) {
        $summary += " ($overwrittenCount overwritten)"
    }
    if ($reused.Count -gt 0) {
        $summary += " ($reusedWindows windows added to $($reused.Count) running sessions)"
    }
    if ($skipped.Count -gt 0) {
        $summary = "psmux-resurrect: restored $restoredCount/$totalSessions, skipped $($skipped.Count) (already running)"
        if ($reused.Count -gt 0) {
            $summary = "psmux-resurrect: restored $restoredCount/$totalSessions, added $reusedWindows windows to $($reused.Count) running, left $($skipped.Count) alone"
        } elseif ($restoredCount -eq 0) {
            # Nothing came back because nothing had gone away: the sessions in
            # the save are all still alive on the server (psmux ls shows them).
            $summary = "psmux-resurrect: nothing to restore, all $($skipped.Count) saved sessions are still running (psmux ls to see them, @resurrect-overwrite 'on' to recreate)"
        }
    }
    if ($failed.Count -gt 0) {
        $summary += " - failed: $($failed -join ', ')"
    }

    # The summary goes to stdout too, so the run-shell popup and a terminal
    # run both end with the same line the toast shows.
    Write-Host $summary -ForegroundColor $(if ($restoredCount -gt 0 -or $reused.Count -gt 0) { 'Green' } else { 'Yellow' })
    Set-ResurrectStatus $summary
    & $PSMUX display-message -d $SUMMARY_TOAST_MS $summary 2>&1 | Out-Null
    & $PSMUX refresh-client -S 2>&1 | Out-Null

    # Keep the persistent status visible for the same window as the toast, then clear
    Start-Sleep -Milliseconds $SUMMARY_TOAST_MS
}
finally {
    try {
        if ($ownsRestoreMutex) {
            Clear-ResurrectStatus
            & $PSMUX refresh-client -S 2>&1 | Out-Null
        }
    } finally {
        if ($ownsRestoreMutex) { $restoreMutex.ReleaseMutex() }
        $restoreMutex.Dispose()
    }
}
