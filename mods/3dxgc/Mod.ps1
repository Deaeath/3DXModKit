# 3dxGC - adaptive working-set management for 3DXChat
#
# Why adaptive rather than a timer:
#
# EmptyWorkingSet does not reduce a process's committed memory. It evicts
# resident pages to the standby list, where they are reclaimable by other
# processes but still fault back in on demand. Trimming a game that is actively
# rendering therefore buys a burst of hard faults - stutter - in exchange for
# RAM the game is about to ask for again.
#
# So the governor trims when the game is *not* the thing you are looking at
# (backgrounded, minimised, desktop idle), and escalates to system-wide purges
# only when free memory is genuinely scarce. Every action is rate-limited.
# Other apps are trimmed once you've left them and capped while they stay in
# the background, and while you're away the whole PC is swept - everything
# but the standby list, which already counts as free.
#
# Client-side only: this mod reads process counters and calls memory-management
# APIs. It never opens a handle for VM_WRITE, never touches game files, and
# never goes near the network. Nothing here is observable by the server.

@{
    Initialize = {
        param($ctx)

        $cfg = $ctx.Config

        # --- mutable state, closed over by the handlers -------------------
        $state = [pscustomobject]@{
            LastTrimAt      = [datetime]::MinValue
            LastPurgeAt     = [datetime]::MinValue
            BlurredAt       = $null
            TotalTrims      = 0
            TotalPurges     = 0
            TotalFreedMB    = 0.0
            SessionPeakWSMB = 0.0
            RamArmed        = $true
            LastRamTrimAt   = [datetime]::MinValue
            # leak watch
            LastLeakCheckAt  = [datetime]::MinValue
            HeldSamples      = New-Object System.Collections.Generic.List[psobject]
            HeldGB           = 0.0
            LastHeldWarnAt   = [datetime]::MinValue
            HeldTrimNoted    = $false
            ProcHistory      = @{}   # pid -> { Name; Samples }
            ProcWarnedAt     = @{}   # pid -> when last reported
            OptimizersWarned = @{}
            PendingLeakTest  = $null # { At; Pids } judged on a later check
            Caps             = @{}   # pid -> RAM ceiling in bytes this governor set
            CapAwaySince     = @{}   # app name -> when it left the front
            CapAnnounced     = @{}   # app name -> when its cap was last logged at Info
            CapFactor        = 1.0   # how hard caps are squeezed to reach the keep-free target
            LastCapPass      = [datetime]::MinValue
            LastSqueezeAt    = [datetime]::MinValue
            Learned          = @{}   # pid -> the ceiling it has settled at, under its allowance
            RaisedAt         = @{}   # pid -> when its ceiling was last raised for churning
            CapMovedAt       = @{}   # pid -> when its ceiling was last set or moved
            Faults           = @{}   # pid -> page faults at the last pass
            FaultsAt         = [datetime]::MinValue
            Holding          = $false # the last squeeze freed nothing - stop squeezing
            SqueezeFree      = 0.0   # free RAM (GB) when the factor last moved
            SqueezedOnce     = $false
            HoldLoggedAt     = [datetime]::MinValue
            DiskWarnedAt     = [datetime]::MinValue
            TrimAway         = @{}   # pid -> when it was first seen out of the front
            Trim             = @{}   # pid -> { At; To; Took; Wait } of its last trim
            TrimmedAt        = @{}   # pid -> when it was last trimmed, so its refaults aren't read as paging against a cap
            LastIdleSweepAt  = [datetime]::MinValue
            LastFrontPid     = 0
            LastGameTrim     = $null # { BeforeMB; AfterMB } of the game's last trim
            PeriodicSeconds  = 0     # current periodic interval, stretched while trims don't stick
            PeriodicFrom     = [datetime]::MinValue
            IdleArmed        = $true  # one idle trim per spell away
            FaultLoggedAt    = @{}    # error text -> when it was last logged
            StartedAt        = Get-Date
        }

        # One part of the tick failing must not stop the rest: a throw in the
        # cap pass used to end the whole tick, so trims, the idle sweep and
        # leak watch all stopped with it - 1,396 times on 2026-12-06 alone.
        # The same fault is logged once every ten minutes, not every tick.
        $noteFault = {
            param([string]$part, $err)
            $msg  = "$part failed: $($err.Exception.Message)"
            # Numbers left out of the key, so a fault quoting a growing value
            # is still one fault.
            $key  = $msg -replace '\d[\d.,]*(E[+-]?\d+)?', '#'
            $last = $state.FaultLoggedAt[$key]
            if (-not $last -or ((Get-Date) - $last).TotalMinutes -ge 10) {
                $state.FaultLoggedAt[$key] = Get-Date
                $ctx.LogError($msg)
            }
        }.GetNewClosure()

        # ------------------------------------------------------------------
        # helpers
        # ------------------------------------------------------------------

        $shouldSkip = {
            param($reason, $ignoreFocus = $false)

            if (-not $cfg.enabled) { return 'mod disabled' }
            if ($ctx.GetGamePid() -le 0) { return 'game not running' }

            if (-not $ignoreFocus -and
                $cfg.safety.neverTrimWhenForeground -and $ctx.IsGameForeground()) {
                # Minimised-but-foreground is not a real state; if it is
                # minimised we always allow the trim through.
                if (-not $ctx.IsGameMinimized()) { return 'game has focus' }
            }

            $since = ((Get-Date) - $state.LastTrimAt).TotalSeconds
            if ($since -lt $cfg.thresholds.minSecondsBetweenTrims) {
                return ('rate-limited ({0:N0}s since last trim)' -f $since)
            }

            $mem = $ctx.GetProcessMemory($ctx.GetGamePid())
            if ($null -eq $mem) { return 'cannot read process memory' }
            if ($mem.WorkingSetMB -lt $cfg.thresholds.minWorkingSetMB) {
                return ('working set already low ({0} MB)' -f $mem.WorkingSetMB)
            }

            return $null
        }.GetNewClosure()

        # Each helper is closed over as it is defined, so the one defined next
        # captures the finished version of the previous. Without this the
        # handlers below would capture only their own locals and lose these.
        $doTrim = {
            param($reason, $ignoreFocus = $false)

            $skip = & $shouldSkip $reason $ignoreFocus
            if ($skip) {
                # Always visible at Debug - "nothing happened" is otherwise
                # indistinguishable from a broken trigger. logEverySkip only
                # escalates the same message to Info.
                $ctx.LogDebug("skip [$reason]: $skip")
                if ($cfg.safety.logEverySkip) { $ctx.Log("skip [$reason]: $skip") }
                return
            }

            $gamePid = $ctx.GetGamePid()
            $before  = $ctx.GetProcessMemory($gamePid)
            if ($before.WorkingSetMB -gt $state.SessionPeakWSMB) {
                $state.SessionPeakWSMB = $before.WorkingSetMB
            }

            $result = $ctx.TrimGame()
            Start-Sleep -Milliseconds 200
            $after = $ctx.GetProcessMemory($gamePid)

            if ($null -eq $result -or -not $result.Success) {
                $err = if ($result) { $result.Error } else { 'no result' }
                $ctx.LogWarn("trim failed [$reason]: $err")
                return
            }

            $delta = [math]::Round($before.WorkingSetMB - $after.WorkingSetMB, 1)
            $state.LastTrimAt   = Get-Date
            $state.TotalTrims   = $state.TotalTrims + 1
            $state.TotalFreedMB = $state.TotalFreedMB + $delta
            $state.LastGameTrim = [pscustomobject]@{ BeforeMB = $before.WorkingSetMB; AfterMB = $after.WorkingSetMB }

            $ctx.Log(("trim [{0}] {1} MB -> {2} MB  (-{3} MB, {4} ms)" -f `
                $reason, $before.WorkingSetMB, $after.WorkingSetMB, $delta, $result.DurationMs))

            # Companion processes (launcher) get the same treatment.
            if ($cfg.companions.trimLauncher) {
                foreach ($name in $cfg.companions.processNames) {
                    $r = $ctx.TrimByName($name)
                    if ($r.Success -and $r.AffectedProcesses -gt 0) {
                        $ctx.LogDebug("trimmed companion '$name' ($($r.AffectedProcesses) proc)")
                    }
                }
            }
        }.GetNewClosure()

        $doSystemPurge = {
            param($reason, $availPercent)

            if (-not $cfg.systemWide.enabled) { return }

            if (-not $ctx.IsElevated()) {
                $ctx.LogWarn("system purge [$reason] needs Administrator - skipped (per-process trim still applied)")
                return
            }

            if ($cfg.systemWide.onlyWhenCritical -and
                $availPercent -gt $cfg.thresholds.criticalMemoryPercent) {
                $ctx.LogDebug("system purge [$reason] withheld: ${availPercent}% free is above critical")
                return
            }

            $since = ((Get-Date) - $state.LastPurgeAt).TotalSeconds
            if ($since -lt $cfg.systemWide.minSecondsBetweenPurges) {
                $ctx.LogDebug(('system purge rate-limited ({0:N0}s)' -f $since))
                return
            }

            $before = $ctx.GetSystemMemory()
            $ops = @()

            if ($cfg.systemWide.flushModifiedList)       { $ops += $ctx.FlushModifiedPageList() }
            if ($cfg.systemWide.purgeLowPriorityStandby) { $ops += $ctx.PurgeLowPriorityStandby() }
            if ($cfg.systemWide.purgeStandby)            { $ops += $ctx.PurgeStandbyList() }
            if ($cfg.systemWide.emptySystemWorkingSet)   { $ops += $ctx.EmptySystemWorkingSet() }

            Start-Sleep -Milliseconds 300
            $after = $ctx.GetSystemMemory()
            $freed = [math]::Round(($after.AvailPhysBytes - $before.AvailPhysBytes)/1MB, 1)

            $state.LastPurgeAt  = Get-Date
            $state.TotalPurges  = $state.TotalPurges + 1

            $failed = @($ops | Where-Object { -not $_.Success })
            if ($failed.Count -gt 0) {
                foreach ($f in $failed) { $ctx.LogWarn("$($f.Operation): $($f.Error)") }
            }

            $ctx.Log(("system purge [{0}] {1} GB -> {2} GB free (+{3} MB)" -f `
                $reason, $before.AvailPhysGB, $after.AvailPhysGB, $freed))
        }.GetNewClosure()

        # ------------------------------------------------------------------
        # leak watch
        # ------------------------------------------------------------------
        # Trimming moves pages between lists; it cannot return memory that
        # something else is leaking. The PC this was written on sat at 0.1 GB
        # free with a driver holding every exited process (18 GB pinned) and
        # Armoury Crate on 100k+ handles, while each trim only made the game
        # fault its pages back in. Leak watch names those causes instead.

        $checkLeaks = {
            $lw  = $cfg.leakWatch
            $now = Get-Date

            # 1. Exited processes the kernel is still holding.
            $held = $lw.heldProcesses
            if ($held -and $held.enabled) {
                $k = $ctx.GetKernelLeak()
                if ($k.Error) {
                    $ctx.LogDebug("leak watch: cannot read kernel counters: $($k.Error)")
                } else {
                    $state.HeldGB = $k.HeldGB
                    $state.HeldSamples.Add([pscustomobject]@{ At = $now; Count = $k.HeldExited })
                    while ($state.HeldSamples.Count -gt 13) { $state.HeldSamples.RemoveAt(0) }

                    $test = $state.PendingLeakTest
                    $testMinutes = if ($held.leakTestMinutes) { $held.leakTestMinutes } else { 4 }
                    if ($test -and ($now - $test.At).TotalMinutes -ge $testMinutes) {
                        $state.PendingLeakTest = $null
                        $n = $test.Pids.Count
                        $stuck = $ctx.CountHeld($test.Pids)
                        if ($stuck -gt 0) {
                            $ctx.LogWarn(("leak test: {0} of {1} test processes are still held {2:N0} minutes after exiting - the leak is active. Usual suspects are kernel drivers that watch every process (AMD Radeon iGPU drivers older than 32.0.21045, antivirus, VPN split tunnelling, input remappers): updating the one to blame stops it." -f `
                                $stuck, $n, ($now - $test.At).TotalMinutes))
                        } else {
                            $ctx.Log("leak test: all $n test processes were let go - not leaking now. The ones already held stay until Windows next restarts, whenever that is.")
                        }
                    }

                    if ($k.HeldExited -ge $held.warnAbove -and
                        ($now - $state.LastHeldWarnAt).TotalMinutes -ge $held.warnEveryMinutes) {
                        $state.LastHeldWarnAt = $now
                        $first = $state.HeldSamples[0]
                        $hours = ($now - $first.At).TotalHours
                        $rate  = if ($hours -gt 0.05) { ' growing {0:N0}/h,' -f (($k.HeldExited - $first.Count) / $hours) } else { '' }
                        $ctx.LogWarn(("{0:N0} exited processes are still held by the kernel (~{1} GB no process owns,{2} {3:N0} running). A driver is keeping them alive - no trim or purge frees this; updating that driver stops it growing." -f `
                            $k.HeldExited, $k.HeldGB, $rate, $k.RunningProcesses))

                        # Started now, judged on a later check: some watchers
                        # hold every new process for a minute or two and then
                        # let go, which is not a leak.
                        if ($held.leakTest -and $null -eq $state.PendingLeakTest) {
                            $state.PendingLeakTest = [pscustomobject]@{ At = $now; Pids = $ctx.StartLeakTest(6) }
                        }
                    }
                }
            }

            $optimizers = @($lw.competingOptimizers | Where-Object { $_ })
            $pw = $lw.processes
            $ra = $lw.askToRestart
            $sample = @()
            if (($pw -and $pw.enabled) -or $optimizers.Count -gt 0 -or ($ra -and $ra.enabled)) {
                $sample = $ctx.GetProcessSample()
            }

            # 2. Processes that only ever grow.
            if ($pw -and $pw.enabled) {
                $ignore = @($pw.ignore)
                $seen = @{}
                foreach ($p in $sample) {
                    if ($ignore -contains $p.Name) { continue }
                    $seen[$p.Id] = $true

                    $hist = $state.ProcHistory[$p.Id]
                    if ($null -eq $hist -or $hist.Name -ne $p.Name) {
                        $hist = [pscustomobject]@{ Name = $p.Name; Samples = New-Object System.Collections.Generic.List[psobject] }
                        $state.ProcHistory[$p.Id] = $hist
                    }
                    $hist.Samples.Add([pscustomobject]@{ At = $now; Priv = $p.PrivateBytes; Handles = $p.Handles })
                    while ($hist.Samples.Count -gt $pw.windowSamples) { $hist.Samples.RemoveAt(0) }
                    if ($hist.Samples.Count -lt $pw.windowSamples) { continue }

                    $warned = $state.ProcWarnedAt[$p.Id]
                    if ($warned -and ($now - $warned).TotalMinutes -lt $pw.warnEveryMinutes) { continue }

                    $s     = $hist.Samples
                    $last  = $s[$s.Count - 1]
                    $hours = ($last.At - $s[0].At).TotalHours
                    if ($hours -le 0) { continue }

                    # Rising at (nearly) every sample, not just overall: a cache
                    # that fills and then plateaus is not a leak.
                    $privUp = 0; $handlesUp = 0
                    for ($i = 1; $i -lt $s.Count; $i++) {
                        if ($s[$i].Priv -gt $s[$i - 1].Priv) { $privUp++ }
                        if ($s[$i].Handles -gt $s[$i - 1].Handles) { $handlesUp++ }
                    }
                    $steps      = $s.Count - 1
                    $privMB     = $last.Priv / 1MB
                    $privPerHr  = ($last.Priv - $s[0].Priv) / 1MB / $hours
                    $handlesPerHr = ($last.Handles - $s[0].Handles) / $hours

                    $why = @()
                    if ($privUp -ge $steps - 1 -and $privMB -ge $pw.minPrivateMB -and $privPerHr -ge $pw.privateMBPerHour) {
                        $why += ('memory +{0:N0} MB/h (now {1:N0} MB)' -f $privPerHr, $privMB)
                    }
                    if ($handlesUp -ge $steps - 1 -and $last.Handles -ge $pw.minHandles -and $handlesPerHr -ge $pw.handlesPerHour) {
                        $why += ('handles +{0:N0}/h (now {1:N0})' -f $handlesPerHr, $last.Handles)
                    }
                    if ($why.Count -gt 0) {
                        $state.ProcWarnedAt[$p.Id] = $now
                        $ctx.LogWarn(("leak suspect: {0} (pid {1}) {2}" -f $p.Name, $p.Id, ($why -join ', ')))
                    }
                }
                foreach ($id in @($state.ProcHistory.Keys)) {
                    if (-not $seen.ContainsKey($id)) { $state.ProcHistory.Remove($id); $state.ProcWarnedAt.Remove($id) }
                }
            }

            # 3. Background apps are held under their RAM caps by the cap pass,
            #    which runs on the tick (see below) so a cap lifts within seconds
            #    of the app coming to the front.

            # 4. Apps and services that have grown past their line: maybe ask.
            #    A restart is the only thing that gives an app's leaked memory
            #    itself back, and it is always your call - this only writes the
            #    question; the control panel shows it as its prompt card and
            #    restarts nothing unless you press Restart. Trimming already
            #    takes the RAM back, so an app is only asked about when that is
            #    not enough (RAM or commit really short), at most once a day,
            #    never in the first half hour, never on a call, and not at all
            #    while snoozed from the card. When it last asked and what you
            #    snoozed live in config\, so restarting 3dxGC doesn't ask again.
            if ($ra -and $ra.enabled -and ($now - $state.StartedAt).TotalMinutes -ge $ra.notInFirstMinutes) {
                $sys = $ctx.GetSystemMemory()
                $commitPct = if ($sys.TotalPageFileBytes) { 100 - 100.0 * $sys.AvailPageFileBytes / $sys.TotalPageFileBytes } else { 0 }
                $short = ($sys.AvailPercent -lt $ra.whenFreeBelowPercent) -or ($commitPct -gt $ra.whenCommitAbovePercent)
                $every = if ($ra.everyMinutes) { $ra.everyMinutes } else { 1440 }

                $saved = $ctx.LoadState()
                if (-not $saved) { $saved = @{} }
                if (-not $saved.askedAt) { $saved.askedAt = @{} }
                $snoozed = if ($saved.snoozedUntil) { $saved.snoozedUntil } else { @{} }
                $mayAsk = {
                    param($key)
                    $until = $snoozed[$key]
                    if ($until -and [datetime]$until -gt $now) { return $false }
                    $last = $saved.askedAt[$key]
                    return -not ($last -and ($now - [datetime]$last).TotalMinutes -lt $every)
                }
                $asked = $false

                if ($short) {
                    foreach ($app in @($ra.apps | Where-Object { $_ -and $_.name })) {
                        $name = $app.name
                        # Summed by hand: Measure-Object -Property on nothing (an
                        # app that isn't running) has no Sum, which strict mode
                        # refuses to read.
                        $mb = 0.0
                        foreach ($s in $sample) { if ($s.Name -eq $name) { $mb += [double]$s.PrivateBytes } }
                        $mb = $mb / 1MB
                        if (-not $mb -or $mb -lt $app.aboveMB) { continue }
                        if (-not (& $mayAsk $name)) { continue }
                        $act = $ctx.GetAppActivity($name)
                        if ($act.Microphone -or $act.Camera) { continue }
                        $saved.askedAt[$name] = $now.ToString('o'); $asked = $true
                        $ctx.Log(("{0} has grown to {1:N0} MB - asking whether to restart it" -f $name, $mb))
                    }
                }
                # A handle leak is a leak whatever the RAM says.
                foreach ($svc in @($ra.services | Where-Object { $_ -and $_.name })) {
                    $name = $svc.name
                    $handles = $ctx.GetServiceHandles($name)
                    if ($handles -lt $svc.aboveHandles) { continue }
                    if (-not (& $mayAsk $name)) { continue }
                    $saved.askedAt[$name] = $now.ToString('o'); $asked = $true
                    $ctx.Log(("{0} service is leaking ({1:N0} handles) - asking whether to restart it" -f $name, $handles))
                }
                if ($asked) { $ctx.SaveState($saved) }
            }

            # 5. The system drive running out. When memory is committed past
            #    RAM, Windows grows the page file there - and a full system
            #    drive can take Windows down with it.
            $diskLine = if ($lw.diskWarnBelowGB) { [double]$lw.diskWarnBelowGB } else { 5.0 }
            try {
                $drive = New-Object System.IO.DriveInfo($env:SystemDrive)
                $diskFree = $drive.AvailableFreeSpace / 1GB
                if ($diskFree -lt $diskLine -and ($now - $state.DiskWarnedAt).TotalMinutes -ge 60) {
                    $state.DiskWarnedAt = $now
                    $ctx.LogWarn(("only {0:N1} GB left on {1} - Windows grows the page file there when memory is committed past your RAM, and a full system drive can crash Windows. Free some space." -f $diskFree, $env:SystemDrive))
                }
            } catch { }

            # 6. Another optimiser emptying working sets alongside this one.
            foreach ($name in $optimizers) {
                if ($state.OptimizersWarned.ContainsKey($name)) { continue }
                if (@($sample | Where-Object { $_.Name -eq $name }).Count -gt 0) {
                    $state.OptimizersWarned[$name] = $true
                    $ctx.LogWarn("$name is also emptying working sets. Two optimisers fight - each trim makes the other's pages fault back in. Close one of them.")
                }
            }
        }.GetNewClosure()

        # ------------------------------------------------------------------
        # caps
        # ------------------------------------------------------------------
        # Background apps get a RAM allowance and Windows holds them to it: a
        # hard working-set ceiling they can't pull memory back past, plus low
        # memory priority so theirs is the first RAM taken when anything needs
        # it. Trimming only asks; a cap insists. The app in front - and
        # everything it started - is never capped, nor are the game and 3dxGC.
        #
        # Each process's ceiling finds its own level under its allowance. A
        # cap below what a process actively uses frees nothing - its pages
        # just bounce through the standby list, which Windows counts as free
        # anyway - and burns CPU on page faults. So a process faulting hard
        # against its cap gets room; one sitting quietly at its cap is pushed
        # a step lower, to see whether idle memory goes with it. Every app ends
        # up holding what it uses and nothing more.
        #
        # The keep-free target squeezes every allowance a step at a time while
        # that frees RAM, holds when a step freed nothing (what's left is in
        # use), and backs off when capped apps churn. Settings are re-read on
        # every pass, so the control panel's Caps tab applies without a restart.

        # One look at your session per pass, shared by caps and trims: every
        # process, how fast each is page-faulting since the last pass, and
        # which are the app in front - every process with its name and all
        # they started, except when that's the shell, which started nearly
        # everything.
        $scanSession = {
            $now   = Get-Date
            $procs = @($ctx.GetSessionProcesses())
            if ($procs.Count -eq 0) { return $null }
            $byId = @{}
            foreach ($p in $procs) { $byId[$p.Id] = $p }

            $rate = @{}
            $dt = ($now - $state.FaultsAt).TotalSeconds
            if ($dt -gt 0 -and $dt -lt 300) {
                foreach ($p in $procs) {
                    if ($state.Faults.ContainsKey($p.Id)) { $rate[$p.Id] = ([double]$p.PageFaults - [double]$state.Faults[$p.Id]) / $dt }
                }
            }
            $state.Faults.Clear()
            foreach ($p in $procs) { $state.Faults[$p.Id] = $p.PageFaults }
            $state.FaultsAt = $now

            $frontPid  = $ctx.GetForegroundPid()
            $frontName = ($procs | Where-Object { $_.Id -eq $frontPid } | Select-Object -First 1).Name
            $withTree  = $frontName -and $frontName -ne 'explorer'
            $children  = @{}
            foreach ($p in $procs) {
                if (-not $children.ContainsKey($p.ParentId)) { $children[$p.ParentId] = New-Object System.Collections.Generic.List[int] }
                $children[$p.ParentId].Add($p.Id)
            }
            $front = @{}
            $queue = New-Object System.Collections.Generic.Queue[int]
            foreach ($p in $procs) { if ($frontName -and $p.Name -eq $frontName) { $queue.Enqueue($p.Id) } }
            while ($queue.Count -gt 0) {
                $id = $queue.Dequeue()
                if ($front.ContainsKey($id)) { continue }
                $front[$id] = $true
                if ($withTree -and $children.ContainsKey($id)) { foreach ($c in $children[$id]) { $queue.Enqueue($c) } }
            }
            return [pscustomobject]@{ At = $now; Procs = $procs; ById = $byId; Rate = $rate; Front = $front }
        }.GetNewClosure()

        $capPass = {
            param($scan)
            $ca = $cfg.leakWatch.capApps
            if (-not $ca -or -not $ca.enabled) {
                if ($state.Caps.Count -gt 0) {
                    [void]$ctx.ReleaseAllCaps(); $state.Caps.Clear(); $state.Learned.Clear()
                    $ctx.Log('caps off - every cap lifted')
                }
                $ctx.WriteStatus(@{ at = (Get-Date).ToString('o'); enabled = $false })
                return
            }
            $now   = $scan.At
            $procs = $scan.Procs
            $byId  = $scan.ById
            $rate  = $scan.Rate
            $front = $scan.Front
            $step  = if ($ca.everySeconds) { $ca.everySeconds } else { 15 }

            # How hard capped processes are paging against their caps. A
            # process just trimmed is faulting back what it uses, not paging,
            # and one well under its ceiling is faulting because it is busy -
            # its cap isn't what it hits. Counting those (a browser at 985 MB
            # under a ceiling of terabytes) kept the caps "stepping back"
            # for nothing.
            $churn = 0.0
            foreach ($id in $state.Caps.Keys) {
                if ($state.TrimmedAt.ContainsKey($id) -and ($now - $state.TrimmedAt[$id]).TotalSeconds -lt $step) { continue }
                if (-not $byId.ContainsKey($id) -or [double]$byId[$id].WorkingSet -lt 0.85 * [double]$state.Caps[$id]) { continue }
                if ($rate.ContainsKey($id) -and $rate[$id] -gt 0) { $churn += $rate[$id] }
            }

            # Keep-free target. One step per interval, however often app switches
            # trigger a pass. Back off when capped apps churn; hold when the last
            # squeeze freed nothing (and try again only once free RAM drops
            # further); squeeze only while caps are actually biting.
            $sys    = $ctx.GetSystemMemory()
            $free   = $sys.AvailPhysBytes / 1GB
            $target = if ($ca.keepFreeGB -gt 0) { [double]$ca.keepFreeGB } elseif ($ca.keepFreePercent -gt 0) { $sys.TotalPhysGB * $ca.keepFreePercent / 100 } else { 0.0 }
            $was    = $state.CapFactor
            $churnLimit = if ($ca.churnLimit) { [double]$ca.churnLimit } else { 20000.0 }
            if ($target -le 0) {
                $state.CapFactor = 1.0; $state.Holding = $false
            } elseif (($now - $state.LastSqueezeAt).TotalSeconds -ge $step) {
                $state.LastSqueezeAt = $now
                $minFactor = if ($ca.minFactor) { [double]$ca.minFactor } else { 0.1 }
                if ($churn -gt $churnLimit) {
                    $state.CapFactor = [math]::Min(1.0, $state.CapFactor / 0.85)
                    if (-not $state.Holding) {
                        $ctx.Log(("capped apps are paging {0:N0} times a second against their caps - that costs CPU and frees nothing, so caps step back to {1:P0}" -f $churn, $state.CapFactor))
                    }
                    $state.Holding = $true; $state.SqueezeFree = $free
                } elseif ($free -lt $target) {
                    if ($state.Holding -and $free -lt $state.SqueezeFree - 0.5) { $state.Holding = $false }
                    if (-not $state.Holding -and $state.SqueezedOnce -and ($free - $state.SqueezeFree) -lt 0.125) {
                        $state.Holding = $true
                        $msg = "free RAM {0:N1} GB is under the {1:N1} GB target, but the last squeeze freed nothing - what's left is in use (the game, Windows, drivers, apps' active memory). Holding caps at {2:P0}." -f $free, $target, $state.CapFactor
                        if (($now - $state.HoldLoggedAt).TotalMinutes -ge 10) { $state.HoldLoggedAt = $now; $ctx.Log($msg) } else { $ctx.LogDebug($msg) }
                    }
                    if (-not $state.Holding -and $state.Caps.Count -gt 0 -and $state.CapFactor -gt $minFactor) {
                        $state.CapFactor = [math]::Max($minFactor, $state.CapFactor * 0.85)
                        $state.SqueezeFree = $free; $state.SqueezedOnce = $true
                    }
                } elseif ($free -gt $target + 2) {
                    $state.CapFactor = [math]::Min(1.0, $state.CapFactor / 0.85)
                    $state.Holding = $false; $state.SqueezedOnce = $false
                }
            }
            if ([math]::Floor($was * 10) -ne [math]::Floor($state.CapFactor * 10)) {
                $ctx.Log(("free RAM {0:N1} GB against a {1:N1} GB target - caps at {2:P0} of their allowance" -f $free, $target, $state.CapFactor))
            }
            $factor = $state.CapFactor

            $budgets = @{}
            foreach ($a in @($ca.apps | Where-Object { $_ -and $_.name })) { $budgets[$a.name] = [double]$a.backgroundMB }
            $never     = @(@($ca.protect) + @($ca.never) | Where-Object { $_ })
            $gamePid   = $ctx.GetGamePid()
            $grace     = if ($null -ne $ca.graceMinutes) { $ca.graceMinutes } else { 2 }
            $churnPer  = if ($ca.churnPerProcess) { [double]$ca.churnPerProcess } else { 300.0 }
            $floor     = [double]16MB
            # No ceiling is ever set above the PC's RAM. A process that kept
            # faulting was raised half again every pass with nothing to stop
            # it, from megabytes to 6 trillion MB, until the number no longer
            # fit and every tick threw (2026-12-06 19:41).
            $ceilingMax = [math]::Max($floor, [double]$sys.TotalPhysBytes)
            $appState  = @{}   # app name -> what's happening to it, for the control panel

            # Background apps, by name.
            $groups = @{}
            foreach ($p in $procs) {
                if ($p.Id -eq $gamePid) { continue }
                if ($front.ContainsKey($p.Id)) { $appState[$p.Name] = 'front'; continue }
                $spared = $false
                foreach ($pat in $never) { if ($p.Name -like $pat) { $spared = $true; break } }
                if ($spared) { $appState[$p.Name] = 'never'; continue }
                if (-not $groups.ContainsKey($p.Name)) { $groups[$p.Name] = New-Object System.Collections.Generic.List[psobject] }
                $groups[$p.Name].Add($p)
            }
            foreach ($name in @($state.CapAwaySince.Keys)) { if (-not $groups.ContainsKey($name)) { $state.CapAwaySince.Remove($name) } }

            $wanted = @{}   # pid -> ceiling in bytes
            foreach ($name in $groups.Keys) {
                $g = $groups[$name]
                # Allowance per process: the app's (a first cap shares it by how
                # much each process holds), or the "any other app" one for a
                # process over that line. Squeezed by the keep-free factor.
                $budget = 0.0
                $allow = @{}
                if ($budgets.ContainsKey($name)) {
                    $budget = $budgets[$name] * 1MB * $factor
                    $total  = [math]::Max(1.0, [double](($g | Measure-Object WorkingSet -Sum).Sum))
                    foreach ($p in $g) { $allow[$p.Id] = [math]::Max($floor, $budget * [double]$p.WorkingSet / $total) }
                } elseif ($ca.everyoneElseMB -gt 0) {
                    $line = [double]$ca.everyoneElseMB * 1MB
                    foreach ($p in $g) {
                        if ([double]$p.WorkingSet -gt $line -or $state.Caps.ContainsKey($p.Id)) { $allow[$p.Id] = [math]::Max($floor, $line * $factor) }
                    }
                }
                if ($allow.Count -eq 0) { $appState[$name] = 'under'; continue }

                if (-not $state.CapAwaySince.ContainsKey($name)) { $state.CapAwaySince[$name] = $now }
                $waited = ($now - $state.CapAwaySince[$name]).TotalMinutes
                if ($waited -lt $grace) { $appState[$name] = 'waiting:{0:N0}' -f (($grace - $waited) * 60); continue }
                if ($ca.spareWhilePlaying) {
                    $act = $ctx.GetAppActivity($name)
                    if ($act.Sound -or $act.Microphone -or $act.Camera) { $appState[$name] = 'spared'; continue }
                }
                $appState[$name] = 'capped'

                # Where each ceiling wants to go: room for a process paging hard
                # against it (squeezing it frees nothing), a step lower for one
                # sitting quietly at it, and slowly lower for one long well under
                # it - often one that was trimmed - so its share goes where it's
                # used.
                $want = @{}
                $needsRoom = @{}   # pid -> paging hard at its ceiling: the allowance does not hold it down
                foreach ($id in $allow.Keys) {
                    $l  = if ($state.Learned.ContainsKey($id)) { [math]::Min($ceilingMax, [double]$state.Learned[$id]) } else { $allow[$id] }
                    $ws = [double]$byId[$id].WorkingSet
                    # Judge only a ceiling that has held for a whole interval - the
                    # first moments after a cap moves (or a trim) always fault,
                    # while Windows finds out which pages are actually in use.
                    $held = if ($state.CapMovedAt.ContainsKey($id)) { ($now - $state.CapMovedAt[$id]).TotalSeconds } else { 0 }
                    if ($state.Caps.ContainsKey($id) -and $rate.ContainsKey($id) -and $held -ge $step) {
                        $calm = -not $state.RaisedAt.ContainsKey($id) -or ($now - $state.RaisedAt[$id]).TotalSeconds -ge 60
                        # Room goes to a process paging AT its ceiling, half
                        # again over what it holds. One faulting well under its
                        # ceiling is just busy: more room changes nothing, and
                        # raising it anyway is what ran away.
                        $atCap = $ws -ge 0.85 * [double]$state.Caps[$id]
                        if ($rate[$id] -ge $churnPer -and $atCap) {
                            $l = [math]::Min($ceilingMax, [math]::Max($l, $ws * 1.5))
                            $state.RaisedAt[$id] = $now
                        } elseif ($rate[$id] -lt 20 -and $calm -and ($ws -ge 0.9 * $l -or ($ws -lt 0.5 * $l -and $held -ge 60))) {
                            $l = $l * 0.85
                        }
                    }
                    $want[$id] = $l
                    # Raised in the last ten minutes: it stops paging because it
                    # has the room, so it keeps the room rather than being scaled
                    # back into the budget on the next pass and paging again.
                    if ($state.RaisedAt.ContainsKey($id) -and ($now - $state.RaisedAt[$id]).TotalMinutes -lt 10) { $needsRoom[$id] = $true }
                }

                # An app's processes share its allowance by what they want, so
                # one that needs room takes it from siblings that don't - a share
                # by how much each holds would pin a capped process to its cap.
                # The "any other app" allowance is each process's own.
                #
                # A process paging hard against its ceiling gets the room it
                # asked for, over the allowance if need be: squeezing it frees
                # nothing and costs CPU on every page it touches. Scaling it back
                # into the budget, or clamping it to the "any other app" line,
                # pinned it there for good - an app of forty processes, each at
                # the 16 MB floor, already over its 256 MB budget, kept a busy
                # server at 16 MB paging 300,000 times a second for hours while
                # the caps "stepped back to 100%" (2026-12-05).
                $scale = 1.0
                if ($budget -gt 0) {
                    $sum = [double](($want.Keys | Where-Object { -not $needsRoom.ContainsKey($_) } | ForEach-Object { $want[$_] } | Measure-Object -Sum).Sum)
                    $room = $budget - [double](($want.Keys | Where-Object { $needsRoom.ContainsKey($_) } | ForEach-Object { $want[$_] } | Measure-Object -Sum).Sum)
                    # When the ones that need room take the whole budget, the
                    # rest still share a quarter of it rather than nothing:
                    # squeezed to the 16 MB floor, each of them pages, gets
                    # raised in turn, and the app thrashes on the way there.
                    $room = [math]::Max($room, $budget * 0.25)
                    if ($sum -gt 0 -and $sum -gt $room) { $scale = $room / $sum }
                }
                foreach ($id in $want.Keys) {
                    if ($needsRoom.ContainsKey($id)) {
                        $l = $want[$id]
                    } else {
                        $l = $want[$id] * $scale
                        if ($budget -le 0) { $l = [math]::Min($allow[$id], $l) }
                    }
                    $l = [math]::Min($ceilingMax, [math]::Max($floor, $l))
                    $state.Learned[$id] = $l
                    $wanted[$id] = [long]$l
                }
            }
            foreach ($id in @($state.Learned.Keys)) {
                if (-not $wanted.ContainsKey($id)) { $state.Learned.Remove($id); $state.RaisedAt.Remove($id); $state.CapMovedAt.Remove($id) }
            }

            # Lift what's no longer wanted: came to the front, quit, or set to never.
            foreach ($id in @($state.Caps.Keys)) {
                if ($wanted.ContainsKey($id)) { continue }
                [void]$ctx.UncapProcess($id)
                if ($ca.lowPriority) { [void]$ctx.SetMemoryPriority($id, 5) }
                $state.Caps.Remove($id)
            }

            # Apply new caps; move existing ones only when the squeeze changed them over 5%.
            $news = @{}   # app name -> @(RAM before, cap)
            foreach ($id in @($wanted.Keys)) {
                $max = $wanted[$id]
                $old = $state.Caps[$id]
                if ($old -and [math]::Abs($old - $max) -le $old * 0.05) { continue }
                $r = $ctx.CapProcess($id, $max)
                if (-not $r -or -not $r.Success) {
                    $ctx.LogDebug("could not cap pid ${id}: $(if ($r) { $r.Error } else { 'refused' })")
                    continue
                }
                $state.CapMovedAt[$id] = $now
                if (-not $old) {
                    if ($ca.lowPriority) { [void]$ctx.SetMemoryPriority($id, 2) }
                    $p = $procs | Where-Object { $_.Id -eq $id } | Select-Object -First 1
                    if (-not $news.ContainsKey($p.Name)) { $news[$p.Name] = @(0.0, 0.0) }
                    $news[$p.Name] = @(($news[$p.Name][0] + $p.WorkingSet), ($news[$p.Name][1] + $max))
                }
                $state.Caps[$id] = $max
            }
            foreach ($name in $news.Keys) {
                $msg  = "capped {0} in the background at {2:N0} MB of RAM (it was using {1:N0} MB)" -f $name, ($news[$name][0] / 1MB), ($news[$name][1] / 1MB)
                $last = $state.CapAnnounced[$name]
                if (-not $last -or ($now - $last).TotalMinutes -ge 30) { $state.CapAnnounced[$name] = $now; $ctx.Log($msg) } else { $ctx.LogDebug($msg) }
            }

            # For the control panel's Caps tab: what's happening to each app.
            $apps = @{}
            foreach ($p in $procs) {
                $st = $appState[$p.Name]
                if (-not $st) { continue }
                if (-not $apps.ContainsKey($p.Name)) { $apps[$p.Name] = @{ state = $st; usingMB = 0.0; capMB = 0.0; faults = 0.0 } }
                $e = $apps[$p.Name]
                $e.usingMB += [double]$p.WorkingSet / 1MB
                if ($state.Caps.ContainsKey($p.Id)) { $e.capMB += [double]$state.Caps[$p.Id] / 1MB }
                if ($rate.ContainsKey($p.Id) -and $rate[$p.Id] -gt 0) { $e.faults += $rate[$p.Id] }
            }
            foreach ($name in @($apps.Keys)) {
                $e = $apps[$name]
                if ($e.usingMB -lt 50 -and $e.capMB -eq 0) { $apps.Remove($name); continue }
                $e.usingMB = [math]::Round($e.usingMB); $e.capMB = [math]::Round($e.capMB); $e.faults = [math]::Round($e.faults)
            }
            $ctx.WriteStatus(@{
                at = $now.ToString('o'); enabled = $true; freeGB = [math]::Round($free, 2); targetGB = [math]::Round($target, 1)
                factor = [math]::Round($factor, 2); holding = [bool]$state.Holding; churn = [math]::Round($churn); apps = $apps
            })
            $state.LastCapPass = $now
        }.GetNewClosure()

        # Apps you've left give back what they aren't using. afterSeconds
        # after an app leaves the front, each of its processes is trimmed: its
        # pages go to the standby list, so free RAM goes up at once, and what
        # it touches again comes straight back from RAM, not disk. It's trimmed
        # again once it has grown back by againAfterMB - unless it took most of
        # the last trim straight back, which means it's using that memory: then
        # it waits twice as long before the next try, up to maxWaitMinutes. The
        # app in front, the game, 3dxGC and the protected list are never
        # trimmed, nor is a process paging hard (it's using all it has).
        $trimPass = {
            param($scan)
            $ta = $cfg.leakWatch.trimApps
            if (-not $ta -or -not $ta.enabled) { return }
            $ca      = $cfg.leakWatch.capApps
            $now     = $scan.At
            $after   = if ($null -ne $ta.afterSeconds) { [double]$ta.afterSeconds } else { 30.0 }
            $again   = $(if ($ta.againAfterMB) { [double]$ta.againAfterMB } else { 64.0 }) * 1MB
            $minWs   = $(if ($ta.aboveMB) { [double]$ta.aboveMB } else { 32.0 }) * 1MB
            $maxWait = $(if ($ta.maxWaitMinutes) { [double]$ta.maxWaitMinutes } else { 30.0 }) * 60
            $churnPer = if ($ca -and $ca.churnPerProcess) { [double]$ca.churnPerProcess } else { 300.0 }
            $never   = @(@($ca.protect) + @($ca.never) | Where-Object { $_ })
            $gamePid = $ctx.GetGamePid()

            # With spareWhilePlaying, an app playing or recording sound is left
            # whole. Unknown counts as playing.
            $sounding = @{}
            if ($ca -and $ca.spareWhilePlaying) {
                $pids = $ctx.GetSoundPids()
                foreach ($p in $scan.Procs) {
                    if ($null -eq $pids -or $pids -contains $p.Id) { $sounding[$p.Name] = $true }
                }
            }

            foreach ($id in @($state.TrimAway.Keys)) { if (-not $scan.ById.ContainsKey($id)) { $state.TrimAway.Remove($id); $state.Trim.Remove($id); $state.TrimmedAt.Remove($id) } }

            $gave = @{}   # app name -> @(processes, bytes)
            foreach ($p in $scan.Procs) {
                if ($scan.Front.ContainsKey($p.Id)) { $state.TrimAway.Remove($p.Id); $state.Trim.Remove($p.Id); continue }
                if (-not $state.TrimAway.ContainsKey($p.Id)) { $state.TrimAway[$p.Id] = $now; continue }
                if (($now - $state.TrimAway[$p.Id]).TotalSeconds -lt $after) { continue }
                if ($p.Id -eq $gamePid -or $sounding.ContainsKey($p.Name)) { continue }
                $spared = $false
                foreach ($pat in $never) { if ($p.Name -like $pat) { $spared = $true; break } }
                if ($spared) { continue }
                $ws = [double]$p.WorkingSet
                if ($ws -lt $minWs) { continue }
                if ($scan.Rate.ContainsKey($p.Id) -and $scan.Rate[$p.Id] -ge $churnPer) { continue }

                $wait = $after
                $t = $state.Trim[$p.Id]
                if ($t) {
                    $grown = $ws - $t.To
                    if ($grown -lt $again -or ($now - $t.At).TotalSeconds -lt $t.Wait) { continue }
                    $back = if ($t.Took -gt 0) { $grown / $t.Took } else { 1.0 }
                    if ($back -ge 0.6) {
                        # Most of the last trim came straight back: it's using it.
                        if ($t.Wait -lt $maxWait) { $t.Wait = [math]::Min($maxWait, $t.Wait * 2); $t.At = $now; continue }
                        $wait = $maxWait
                    } else {
                        $wait = [math]::Max($after, $t.Wait / 2)
                    }
                }

                $r = $ctx.TrimApp($p.Id)
                if (-not $r -or -not $r.Success) { continue }
                $m  = $ctx.GetProcessMemory($p.Id)
                $to = if ($m) { [double]$m.WorkingSetBytes } else { 0.0 }
                $state.Trim[$p.Id] = [pscustomobject]@{ At = $now; To = $to; Took = [math]::Max(0.0, $ws - $to); Wait = $wait }
                $state.TrimmedAt[$p.Id] = $now
                if ($state.Caps.ContainsKey($p.Id)) { $state.CapMovedAt[$p.Id] = $now }
                if (-not $gave.ContainsKey($p.Name)) { $gave[$p.Name] = @(0, 0.0) }
                $gave[$p.Name] = @(($gave[$p.Name][0] + 1), ($gave[$p.Name][1] + [math]::Max(0.0, $ws - $to)))
            }

            if ($gave.Count -gt 0) {
                $total = 0.0
                $names = foreach ($n in ($gave.Keys | Sort-Object { -$gave[$_][1] })) {
                    $total += $gave[$n][1]
                    if ($gave[$n][0] -gt 1) { '{0} ({1})' -f $n, $gave[$n][0] } else { $n }
                }
                $msg = 'trim [apps you left] {0} - gave back {1:N0} MB' -f ($names -join ', '), ($total / 1MB)
                if ($total -ge 64MB) { $ctx.Log($msg) } else { $ctx.LogDebug($msg) }
            }
        }.GetNewClosure()

        # While you're away: what Trim All does, except emptying the standby
        # list - every working set, Windows' file cache, the modified list
        # written out. All of it lands on standby, which is free RAM that still
        # holds what it held, so whatever is needed again comes back from RAM
        # rather than disk. Emptying standby on top frees nothing more (it is
        # already free) and only throws those copies away, so that stays for
        # real memory pressure unless whenIdle.purgeStandby says otherwise.
        # While the game is on screen, or with spareWhilePlaying anything
        # plays sound, those apps are skipped and the rest trimmed one by one.
        $idleSweep = {
            param($idleSeconds)
            $wi = $cfg.systemWide.whenIdle
            $ca = $cfg.leakWatch.capApps
            $before = $ctx.GetSystemMemory()
            $ops = @()
            if ($wi.emptyWorkingSets) {
                $gamePid  = $ctx.GetGamePid()
                $onScreen = $gamePid -gt 0 -and $ctx.IsGameForeground() -and -not $ctx.IsGameMinimized()
                $pids     = [int[]]@()
                if ($ca -and $ca.spareWhilePlaying) { $pids = $ctx.GetSoundPids() }
                # The apps set to never and the protected ones (dwm, audio, the
                # shell) are spared here too. Emptying every working set at once
                # took them along: each came back paging in everything it had,
                # the moment you returned (2026-12-05).
                $never = @(@($ca.protect) + @($ca.never) | Where-Object { $_ })
                if ($null -eq $pids) {
                    $ctx.LogDebug('idle sweep: could not tell what is playing sound - working sets left alone')
                } elseif ($onScreen -or $pids.Count -gt 0 -or $never.Count -gt 0) {
                    $skipNames = @{}
                    $procs = @($ctx.GetSessionProcesses())
                    foreach ($p in $procs) { if ($pids -contains $p.Id) { $skipNames[$p.Name] = $true } }
                    foreach ($p in $procs) {
                        if ($p.Id -eq $gamePid -or $skipNames.ContainsKey($p.Name) -or $p.WorkingSet -lt 16MB) { continue }
                        $spared = $false
                        foreach ($pat in $never) { if ($p.Name -like $pat) { $spared = $true; break } }
                        if ($spared) { continue }
                        [void]$ctx.TrimApp($p.Id)
                    }
                } else {
                    $ops += $ctx.EmptyAllWorkingSets()
                }
            }
            if ($wi.emptySystemWorkingSet)   { $ops += $ctx.EmptySystemWorkingSet() }
            if ($wi.flushModifiedList)       { $ops += $ctx.FlushModifiedPageList() }
            if ($wi.purgeLowPriorityStandby) { $ops += $ctx.PurgeLowPriorityStandby() }
            if ($wi.purgeStandby)            { $ops += $ctx.PurgeStandbyList() }
            Start-Sleep -Milliseconds 300
            $after = $ctx.GetSystemMemory()

            foreach ($f in @($ops | Where-Object { $_ -and -not $_.Success })) { $ctx.LogDebug("idle sweep: $($f.Operation): $($f.Error)") }
            $ctx.Log(("trim [away {0:N0} min] whole PC {1} GB -> {2} GB free ({3:+#,0;-#,0;0} MB)" -f `
                ($idleSeconds / 60), $before.AvailPhysGB, $after.AvailPhysGB, (([double]$after.AvailPhysBytes - [double]$before.AvailPhysBytes) / 1MB)))
        }.GetNewClosure()

        # A killed governor can't lift its caps; this start lifts any it left.
        if ($cfg.leakWatch -and $cfg.leakWatch.capApps) { [void]$ctx.ReleaseAllCaps() }

        # ------------------------------------------------------------------
        # event wiring
        # ------------------------------------------------------------------

        $ctx.On('game.started', {
            param($e)
            $mem = $ctx.GetProcessMemory($e.Pid)
            $ctx.Log("governing pid $($e.Pid) (working set $($mem.WorkingSetMB) MB)")
            $state.BlurredAt = $null
            $state.RamArmed  = $true
        }.GetNewClosure())

        $ctx.On('game.stopped', {
            param($e)
            $ctx.Log(("session totals: {0} trims, {1} purges, {2} MB reclaimed, peak WS {3} MB" -f `
                $state.TotalTrims, $state.TotalPurges,
                [math]::Round($state.TotalFreedMB,1), $state.SessionPeakWSMB))
            $state.BlurredAt = $null
        }.GetNewClosure())

        if ($cfg.triggers.onMinimize.enabled) {
            $ctx.On('game.minimized', {
                param($e)
                Start-Sleep -Seconds $cfg.triggers.onMinimize.delaySeconds
                & $doTrim 'minimized'
            }.GetNewClosure())
        }

        if ($cfg.triggers.onBlur.enabled) {
            # Blur is debounced: alt-tabbing out and straight back should not
            # cost a trim. The timestamp is recorded here and checked on tick.
            $ctx.On('game.blurred', {
                param($e)
                $state.BlurredAt = Get-Date
                $ctx.LogDebug("lost focus - trim armed in $($cfg.triggers.onBlur.delaySeconds)s")
            }.GetNewClosure())

            $ctx.On('game.focused', {
                param($e)
                $state.BlurredAt = $null
                $ctx.LogDebug('regained focus - trim disarmed')
            }.GetNewClosure())
        }

        # The idle trim is checked on the tick (below), not on the host's
        # system.idle event: that fires once, at the host's own 120 s, and an
        # idleSeconds over that (the default profile's 180) never matched it,
        # so no idle trim ran from 2026-11-11 on.

        if ($cfg.triggers.onLowMemory.enabled) {
            $ctx.On('system.lowmemory', {
                param($e)
                $ctx.LogWarn("memory pressure: $($e.AvailPercent)% free ($($e.AvailGB) GB)")
                & $doTrim ('low memory {0}%' -f $e.AvailPercent)
                & $doSystemPurge ('low memory {0}%' -f $e.AvailPercent) $e.AvailPercent
            }.GetNewClosure())
        }

        # Tick drives leak watch, the debounced blur trim, the RAM-amount
        # trigger and the periodic sweep.
        $ctx.On('tick', {
            param($e)

            $lw = $cfg.leakWatch

            # Caps and trims: a pass every everySeconds, and at once when the
            # app in front changes - a cap lifts within a tick of you switching
            # to the app. Runs even while they're off, so switching them on (or
            # off) from the control panel takes effect live.
            if ($lw -and $lw.capApps) {
                $fg    = $ctx.GetForegroundPid()
                $every = if ($lw.capApps.everySeconds) { $lw.capApps.everySeconds } else { 15 }
                if ($fg -ne $state.LastFrontPid -or ((Get-Date) - $state.LastCapPass).TotalSeconds -ge $every) {
                    $state.LastFrontPid = $fg
                    $state.LastCapPass  = Get-Date
                    $fresh = $ctx.ReloadConfig()
                    if ($fresh -and $fresh.leakWatch) {
                        if ($fresh.leakWatch.capApps)  { $cfg.leakWatch.capApps  = $fresh.leakWatch.capApps }
                        if ($fresh.leakWatch.trimApps) { $cfg.leakWatch.trimApps = $fresh.leakWatch.trimApps }
                    }
                    $scan = $null
                    try { $scan = & $scanSession } catch { & $noteFault 'reading the process list' $_ }
                    if ($scan) {
                        try { & $capPass $scan } catch { & $noteFault 'cap pass' $_ }
                        try { & $trimPass $scan } catch { & $noteFault 'trimming apps you left' $_ }
                    }
                }
            }

            # Idle sweep: once you've been away idleSeconds, then every
            # everyMinutes while you stay away.
            try {
                $wi = if ($cfg.systemWide.enabled) { $cfg.systemWide.whenIdle } else { $null }
                if ($wi -and $wi.enabled -and $ctx.IsElevated()) {
                    $idle = $ctx.GetIdleSeconds()
                    if ($idle -lt $wi.idleSeconds) {
                        $state.LastIdleSweepAt = [datetime]::MinValue
                    } elseif (((Get-Date) - $state.LastIdleSweepAt).TotalMinutes -ge $wi.everyMinutes) {
                        $state.LastIdleSweepAt = Get-Date
                        & $idleSweep $idle
                    }
                }
            } catch { & $noteFault 'idle sweep' $_ }

            # Idle trim of the game: once per spell away, when you've been
            # idle idleSeconds.
            try {
                $oi = $cfg.triggers.onIdle
                if ($oi -and $oi.enabled) {
                    $idle = $ctx.GetIdleSeconds()
                    if ($idle -lt $oi.idleSeconds) {
                        $state.IdleArmed = $true
                    } elseif ($state.IdleArmed) {
                        $state.IdleArmed = $false
                        & $doTrim ('idle {0:N0}s' -f $idle)
                    }
                }
            } catch { & $noteFault 'idle trim' $_ }

            try {
                if ($lw -and $lw.enabled -and
                    ((Get-Date) - $state.LastLeakCheckAt).TotalSeconds -ge $lw.everySeconds) {
                    $state.LastLeakCheckAt = Get-Date
                    & $checkLeaks
                }
            } catch { & $noteFault 'leak watch' $_ }

            try {
                if ($null -ne $state.BlurredAt) {
                    $elapsed = ((Get-Date) - $state.BlurredAt).TotalSeconds
                    if ($elapsed -ge $cfg.triggers.onBlur.delaySeconds) {
                        $state.BlurredAt = $null
                        & $doTrim ('backgrounded {0:N0}s' -f $elapsed)
                    }
                }
            } catch { & $noteFault 'background trim' $_ }

            # RAM amount: fires on how much memory is in use rather than on
            # time or focus. Edge-triggered - one trim per climb past the
            # line, re-armed once the reading drops back under it - so a game
            # that genuinely needs the memory is not re-trimmed every tick it
            # stays high. cooldownSeconds bounds how often a climb can fire.
            try {
            $ram = $cfg.triggers.onRamAmount
            if ($ram -and $ram.enabled -and $ctx.GetGamePid() -gt 0) {
                $over   = $null
                $sysLow = $false

                $mem = $ctx.GetProcessMemory($ctx.GetGamePid())
                if ($ram.gameAboveMB -gt 0 -and $null -ne $mem -and
                    $mem.WorkingSetMB -ge $ram.gameAboveMB) {
                    $over = 'game {0} MB >= {1} MB' -f $mem.WorkingSetMB, $ram.gameAboveMB
                }

                $sys    = $ctx.GetSystemMemory()
                $freeMB = [math]::Round($sys.AvailPhysBytes / 1MB, 0)
                if ($ram.systemFreeBelowMB -gt 0 -and $freeMB -lt $ram.systemFreeBelowMB) {
                    $sysLow = $true
                    if (-not $over) {
                        $over = 'system free {0} MB < {1} MB' -f $freeMB, $ram.systemFreeBelowMB
                    }
                }

                if (-not $over) {
                    $state.RamArmed = $true
                } elseif ($state.RamArmed) {
                    $since = ((Get-Date) - $state.LastRamTrimAt).TotalSeconds
                    if ($since -ge $ram.cooldownSeconds) {
                        # Only a trim that actually landed disarms; a skipped
                        # one (rate limit, focus) stays armed and retries.
                        # Free RAM eaten by memory the kernel is holding is not
                        # the game's to give back; trimming it while you play
                        # would only buy stutter.
                        $focusOk = [bool]$ram.whileFocused
                        $held = if ($lw) { $lw.heldProcesses } else { $null }
                        if ($focusOk -and $sysLow -and $over -notlike 'game*' -and
                            $held -and $held.skipFocusedTrimAboveGB -gt 0 -and
                            $state.HeldGB -ge $held.skipFocusedTrimAboveGB) {
                            $focusOk = $false
                            if (-not $state.HeldTrimNoted) {
                                $state.HeldTrimNoted = $true
                                $ctx.Log("free RAM is low because the kernel is holding ~$($state.HeldGB) GB - not trimming the game while it has focus")
                            }
                        }

                        $trimsBefore = $state.TotalTrims
                        & $doTrim "ram: $over" $focusOk
                        if ($state.TotalTrims -gt $trimsBefore) {
                            $state.RamArmed      = $false
                            $state.LastRamTrimAt = Get-Date
                        }
                        if ($sysLow) { & $doSystemPurge "ram: $over" $sys.AvailPercent }
                    }
                }
            }
            } catch { & $noteFault 'RAM trigger' $_ }

            # Periodic sweep, adaptive. If the game pulled most of the last
            # trim straight back, it is using that memory and trimming it again
            # only makes it page - stutter - so wait twice as long next time,
            # up to maxEverySeconds, then trim once more to re-check. If what
            # was trimmed stayed out, back towards the normal interval.
            # Last in the tick: its returns end the tick.
            $per = $cfg.triggers.periodic
            if ($per -and $per.enabled) {
                if ($state.PeriodicSeconds -le 0) { $state.PeriodicSeconds = $per.everySeconds }
                $from = if ($state.PeriodicFrom -gt $state.LastTrimAt) { $state.PeriodicFrom } else { $state.LastTrimAt }
                if (((Get-Date) - $from).TotalSeconds -ge $state.PeriodicSeconds) {
                    if ($per.onlyWhenBackgrounded -and $ctx.IsGameForeground()) {
                        return
                    }
                    $max    = if ($per.maxEverySeconds) { $per.maxEverySeconds } else { 3600 }
                    $inUse  = $(if ($per.inUseIfBackPercent) { $per.inUseIfBackPercent } else { 60 }) / 100
                    $last   = $state.LastGameTrim
                    $nowMem = $ctx.GetProcessMemory($ctx.GetGamePid())
                    if ($last -and $nowMem) {
                        $back = ($nowMem.WorkingSetMB - $last.AfterMB) / [math]::Max(1.0, [double]($last.BeforeMB - $last.AfterMB))
                        if ($back -ge $inUse) {
                            if ($state.PeriodicSeconds -lt $max) {
                                $state.PeriodicSeconds = [math]::Min($max, $state.PeriodicSeconds * 2)
                                $state.PeriodicFrom = Get-Date
                                $msg = "periodic: the game took {0:P0} of its last trim straight back - it is using that memory; next sweep in {1:N0} min" -f `
                                    [math]::Min(1, $back), ($state.PeriodicSeconds / 60)
                                if ($state.PeriodicSeconds -ge $max) { $ctx.Log($msg) } else { $ctx.LogDebug($msg) }
                                return
                            }
                        } else {
                            $state.PeriodicSeconds = [math]::Max($per.everySeconds, $state.PeriodicSeconds / 2)
                        }
                    }
                    $state.PeriodicFrom = Get-Date
                    try { & $doTrim 'periodic' } catch { & $noteFault 'periodic trim' $_ }
                }
            }
        }.GetNewClosure())

        $ctx.Log("ready - triggers: blur=$($cfg.triggers.onBlur.enabled) minimize=$($cfg.triggers.onMinimize.enabled) idle=$($cfg.triggers.onIdle.enabled) lowmem=$($cfg.triggers.onLowMemory.enabled) ram=$(if ($cfg.triggers.onRamAmount) { $cfg.triggers.onRamAmount.enabled } else { $false }) leakwatch=$(if ($cfg.leakWatch) { $cfg.leakWatch.enabled } else { $false })")
        if (-not $ctx.IsElevated()) {
            $ctx.LogWarn('unelevated: per-process trimming active, system-wide purges unavailable')
        }
    }

    Shutdown = {
        param($ctx)
        # Nothing stays capped once the governor is gone.
        if ($ctx.PSObject.Methods['ReleaseAllCaps']) { [void]$ctx.ReleaseAllCaps() }
        $ctx.Log('governor stopped')
    }
}
