# PowBox shell helpers (PowerShell).
#
# Dot-source this file from your $PROFILE:
#
#     . "C:\Code\powbox\shell\powbox.ps1"
#
# $env:POWBOX_ROOT is auto-detected from the location of this file. If that
# fails, set it explicitly before dot-sourcing:
#
#     $env:POWBOX_ROOT = "C:\Code\powbox"
#     . "$env:POWBOX_ROOT\shell\powbox.ps1"
#
# Behavior toggles (set before dot-sourcing, or before calling the function):
#
#   $env:POWBOX_CD_AFTER_LAUNCH  1 (default) = Set-Location into the project
#                                dir after `cc`/`cx`/`cm` returns when an explicit
#                                path was given
#                                0           = stay in the original directory
#
# All other behavior is controlled by flags on the underlying commands.

if (-not $env:POWBOX_ROOT) {
    if ($PSScriptRoot) {
        $env:POWBOX_ROOT = Split-Path -Parent $PSScriptRoot
    }
}

if (-not $env:POWBOX_ROOT) {
    Write-Error "powbox: POWBOX_ROOT is not set and could not be auto-detected. Set `$env:POWBOX_ROOT to your checkout before dot-sourcing shell/powbox.ps1."
    return
}

function _Powbox-ShouldCd {
    $val = $env:POWBOX_CD_AFTER_LAUNCH
    if ($null -eq $val -or $val -eq '') { return $true }
    switch ($val.ToLowerInvariant()) {
        '0'     { return $false }
        'false' { return $false }
        'no'    { return $false }
        'off'   { return $false }
        default { return $true }
    }
}

function cc {
    param(
        [string]$ProjectPath = (Get-Location).Path,
        [switch]$Build,
        [switch]$Detach,
        [switch]$Shell,
        [switch]$Persist,
        [switch]$Resume,
        [switch]$Continue,
        [switch]$Volatile,
        [string[]]$Ctx = @(),
        [switch]$Isolated,
        [string]$Repo = "",
        [string]$Name = "",
        [string]$Ref = "",
        # -Fresh: documented alias for -Reclone (parity with bash --reclone | --fresh).
        [Alias("Fresh")]
        [switch]$Reclone
    )
    $launchParams = @{
        ProjectPath = $ProjectPath
        Build       = $Build
        Detach      = $Detach
        Shell       = $Shell
        Persist     = $Persist
        Resume      = $Resume
        Continue    = $Continue
        Volatile    = $Volatile
        Isolated    = $Isolated
        Repo        = $Repo
        Name        = $Name
        Ref         = $Ref
        Reclone     = $Reclone
    }
    if ($PSBoundParameters.ContainsKey('Ctx') -and @($Ctx).Count -gt 0) {
        $launchParams.Ctx = $Ctx
    }
    & "$env:POWBOX_ROOT\commands\claude-container.ps1" @launchParams
    # In self-hosted (-Isolated) mode the positional is a repo spec, not a path, so
    # never Set-Location into it.
    if ($PSBoundParameters.ContainsKey('ProjectPath') -and -not $Isolated -and $? -and (_Powbox-ShouldCd)) {
        Set-Location -LiteralPath $ProjectPath
    }
}

function cx {
    param(
        [string]$ProjectPath = (Get-Location).Path,
        [switch]$Build,
        [switch]$Detach,
        [switch]$Shell,
        [switch]$Persist,
        [switch]$Resume,
        [switch]$Continue,
        [switch]$Volatile,
        [string]$Exec = "",
        [string[]]$Ctx = @(),
        [switch]$Isolated,
        [string]$Repo = "",
        [string]$Name = "",
        [string]$Ref = "",
        # -Fresh: documented alias for -Reclone (parity with bash --reclone | --fresh).
        [Alias("Fresh")]
        [switch]$Reclone
    )
    $launchParams = @{
        ProjectPath = $ProjectPath
        Build       = $Build
        Detach      = $Detach
        Shell       = $Shell
        Persist     = $Persist
        Resume      = $Resume
        Continue    = $Continue
        Volatile    = $Volatile
        Exec        = $Exec
        Isolated    = $Isolated
        Repo        = $Repo
        Name        = $Name
        Ref         = $Ref
        Reclone     = $Reclone
    }
    if ($PSBoundParameters.ContainsKey('Ctx') -and @($Ctx).Count -gt 0) {
        $launchParams.Ctx = $Ctx
    }
    & "$env:POWBOX_ROOT\commands\codex-container.ps1" @launchParams
    # In self-hosted (-Isolated) mode the positional is a repo spec, not a path, so
    # never Set-Location into it.
    if ($PSBoundParameters.ContainsKey('ProjectPath') -and -not $Isolated -and $? -and (_Powbox-ShouldCd)) {
        Set-Location -LiteralPath $ProjectPath
    }
}

function cm {
    param(
        [string]$ProjectPath = (Get-Location).Path,
        [switch]$Build,
        [switch]$Detach,
        [switch]$Shell,
        [switch]$Persist,
        [switch]$Resume,
        [switch]$Continue,
        [switch]$Volatile,
        [string[]]$Ctx = @(),
        [switch]$Isolated,
        [string]$Repo = "",
        [string]$Name = "",
        [string]$Ref = "",
        # -Fresh: documented alias for -Reclone (parity with bash --reclone | --fresh).
        [Alias("Fresh")]
        [switch]$Reclone
    )
    $launchParams = @{
        ProjectPath = $ProjectPath
        Build       = $Build
        Detach      = $Detach
        Shell       = $Shell
        Persist     = $Persist
        Resume      = $Resume
        Continue    = $Continue
        Volatile    = $Volatile
        Isolated    = $Isolated
        Repo        = $Repo
        Name        = $Name
        Ref         = $Ref
        Reclone     = $Reclone
    }
    if ($PSBoundParameters.ContainsKey('Ctx') -and @($Ctx).Count -gt 0) {
        $launchParams.Ctx = $Ctx
    }
    & "$env:POWBOX_ROOT\commands\muse-container.ps1" @launchParams
    # In self-hosted (-Isolated) mode the positional is a repo spec, not a path, so
    # never Set-Location into it.
    if ($PSBoundParameters.ContainsKey('ProjectPath') -and -not $Isolated -and $? -and (_Powbox-ShouldCd)) {
        Set-Location -LiteralPath $ProjectPath
    }
}

function _Powbox-GetIsolatedByName {
    param(
        [string]$AgentPrefix,
        [string]$InstanceName
    )

    # Docker's name filter is a substring match, not an anchored prefix, so
    # name=claude- also matches a self-hosted codex-claude-... slug (and vice versa).
    # Post-filter to a strict prefix so cci/cxi/cmi never pick up another agent's
    # container and report a false ambiguity or resume the wrong one.
    $cand = @(docker ps -a --filter "name=$AgentPrefix" --filter "label=powbox.self-hosted=true" --format "{{.Names}}" | Where-Object { $_ -and $_.StartsWith($AgentPrefix) })
    if ($cand.Count -eq 0) { return @() }

    $sep = [char]31
    # Label names in this script's --format templates are Go raw strings (`...`),
    # not "..." ones: Windows PowerShell 5.1 strips double quotes embedded in a
    # native argument, which would leave docker an invalid template.
    $fmt = '{{.Name}}' + $sep + '{{index .Config.Labels `powbox.instance-name`}}' + $sep + '{{index .Config.Labels `powbox.repo`}}' + $sep + '{{index .Config.Labels `powbox.ref`}}' + $sep + '{{.State.Status}}'
    @(docker inspect --format $fmt @cand 2>$null | ForEach-Object {
        $parts = $_.Split($sep)
        if ($parts.Count -lt 5) { return }
        $iname = if ($parts[1] -ne '<no value>') { $parts[1] } else { '' }
        # Case-sensitive (-cne): the launcher hashes the raw -Name, so case-only
        # variants (feature vs Feature) are distinct valid instances. Matching them
        # case-insensitively would resume the wrong one or report a false ambiguity;
        # keep parity with the bash shortcut's `[ "$iname" = "$lookup_name" ]`.
        if ($iname -cne $InstanceName) { return }
        [pscustomobject]@{
            Container = $parts[0].TrimStart('/')
            Name = $iname
            Repo = if ($parts[2] -ne '<no value>') { $parts[2] } else { '' }
            Ref = if ($parts[3] -ne '<no value>') { $parts[3] } else { '' }
            Status = $parts[4]
        }
    })
}

function _Powbox-ResumeIsolatedByName {
    param(
        [string]$AgentLabel,
        [string]$AgentPrefix,
        [string]$Shortcut,
        [string]$InstanceName
    )

    # Not $matches: that is a PowerShell automatic variable populated by the -match
    # operator, so reassigning it is fragile (a later -match/switch -regex in scope
    # would clobber it).
    $found = @(_Powbox-GetIsolatedByName -AgentPrefix $AgentPrefix -InstanceName $InstanceName)
    if ($found.Count -eq 0) {
        Write-Error "No self-hosted $AgentLabel container found with -Name $(_Powbox-MarkerField $InstanceName). Use $Shortcut-list to see known instances."
        return
    }
    if ($found.Count -gt 1) {
        Write-Error "-Name $(_Powbox-MarkerField $InstanceName) matches multiple self-hosted $AgentLabel containers. Relaunch one explicitly with -Repo, or prune the stale instance."
        $found | Sort-Object Repo, Container | ForEach-Object {
            $ref = if ($_.Ref) { " -Ref $(_Powbox-MarkerField $_.Ref)" } else { "" }
            Write-Host "  $($_.Container) [$($_.Status)] repo=$(_Powbox-MarkerField $_.Repo)$ref" -ForegroundColor Yellow
        }
        return
    }

    $match = $found[0]
    if (-not $match.Repo) {
        Write-Error "Container $($match.Container) has -Name $(_Powbox-MarkerField $InstanceName) but no powbox.repo label, so $Shortcut cannot reconstruct the isolated resume command. Use: docker start -ai $($match.Container)"
        return
    }

    & $Shortcut -Isolated -Repo $match.Repo -Name $match.Name -Resume
}

function cci {
    param(
        [Parameter(Mandatory=$true, Position=0)]
        [string]$Name
    )
    _Powbox-ResumeIsolatedByName -AgentLabel "Claude" -AgentPrefix "claude-" -Shortcut "cc" -InstanceName $Name
}

function cxi {
    param(
        [Parameter(Mandatory=$true, Position=0)]
        [string]$Name
    )
    _Powbox-ResumeIsolatedByName -AgentLabel "Codex" -AgentPrefix "codex-" -Shortcut "cx" -InstanceName $Name
}

function cmi {
    param(
        [Parameter(Mandatory=$true, Position=0)]
        [string]$Name
    )
    _Powbox-ResumeIsolatedByName -AgentLabel "Muse" -AgentPrefix "muse-" -Shortcut "cm" -InstanceName $Name
}

function agent-prune-volumes {
    & "$env:POWBOX_ROOT\commands\prune-volumes.ps1" @args
}

function _Powbox-ListExited {
    param([string]$Prefix)
    # docker's name filter is a substring match; keep only true ${Prefix}* containers
    # so an unrelated user container (e.g. my-claude-tool) is never listed and the
    # other agent's slug is not swept in.
    @(docker ps -a --format "{{.Names}}" --filter "status=exited" --filter "name=$Prefix" |
        Where-Object { $_ -and $_.StartsWith($Prefix) })
}

# Every exited claude-*/codex-*/muse-* container name agent-prune-stopped would remove.
# agent-prune feeds this to the volume prune so its -WhatIf preview does not count
# those soon-to-be-removed containers' volumes as still-expected.
function _Powbox-ListExitedAgent {
    @(_Powbox-ListExited -Prefix "claude-") + @(_Powbox-ListExited -Prefix "codex-") + @(_Powbox-ListExited -Prefix "muse-")
}

function _Powbox-PruneExited {
    param([string]$Prefix, [bool]$DryRun)
    $names = @(_Powbox-ListExited -Prefix $Prefix)
    if ($names.Count -eq 0) { return }
    if ($DryRun) {
        foreach ($n in $names) { Write-Host "Would remove exited container: $n" }
    }
    else {
        docker rm $names
    }
}

function agent-prune-stopped {
    # Honor -WhatIf so `agent-prune -WhatIf` previews the stopped-container removal
    # instead of deleting exited (named self-hosted) instances before the forwarded
    # volume dry-run reports nothing was touched. Parse $args explicitly: a plain
    # `-contains '-WhatIf'` would coerce the Boolean element of any colon-switch
    # (e.g. -Confirm:$true tokenizes as '-Confirm:' followed by $true) and falsely
    # preview. -WhatIf:$true/$false tokenizes as '-WhatIf:' followed by the Boolean.
    $dryRun = $false
    for ($i = 0; $i -lt $args.Count; $i++) {
        $tok = [string]$args[$i]
        if ($tok -eq '-WhatIf') { $dryRun = $true }
        elseif ($tok -eq '-WhatIf:') { $dryRun = ($i + 1 -lt $args.Count) -and [bool]$args[$i + 1] }
    }
    _Powbox-PruneExited -Prefix "claude-" -DryRun $dryRun
    _Powbox-PruneExited -Prefix "codex-" -DryRun $dryRun
    _Powbox-PruneExited -Prefix "muse-" -DryRun $dryRun
}

function agent-prune {
    # Forward flags to both halves so -WhatIf previews the whole operation and
    # -Yes/-Confirm apply to the volume prune. The stopped-container prune removes
    # exited claude-*/codex-*/muse-* containers; capture their names first and hand them to
    # the volume prune so its orphan calculation treats them as gone. Without this a
    # -WhatIf under-reports: the exited containers are still present (the preview
    # didn't remove them), so prune-volumes counts their full-name-keyed
    # agent-ws-*/agent-podman-* volumes as expected and hides removals a real run
    # would perform after deleting the containers. The env var is process-level
    # (prune-volumes.ps1 runs in-process), so restore it in a finally to avoid
    # leaking into the user's session — mirroring the -RequireImage handling.
    $removed = (_Powbox-ListExitedAgent) -join "`n"
    agent-prune-stopped @args
    $hadVar = Test-Path Env:\POWBOX_PRUNE_REMOVED_CONTAINERS
    $prev = if ($hadVar) { $env:POWBOX_PRUNE_REMOVED_CONTAINERS } else { $null }
    $env:POWBOX_PRUNE_REMOVED_CONTAINERS = $removed
    try {
        agent-prune-volumes @args
    }
    finally {
        if ($hadVar) { $env:POWBOX_PRUNE_REMOVED_CONTAINERS = $prev }
        else { Remove-Item Env:\POWBOX_PRUNE_REMOVED_CONTAINERS -ErrorAction SilentlyContinue }
    }
}

function agent-check-updates {
    & "$env:POWBOX_ROOT\commands\check-updates.ps1" @args
}

function agent-reset-claude-history {
    & "$env:POWBOX_ROOT\commands\reset-claude-history.ps1" @args
}

# Re-seed the image-baked skills onto the claude-config/codex-config volumes,
# overriding the startup no-clobber so updated skill text in a rebuilt image
# replaces the stale copies left on the volumes. Forwards flags:
# -DryRun (preview), -Prune (drop obsolete seeds), -AdoptAll (take baked
# versions of unmarked name-collisions).
function agent-update-skills {
    & "$env:POWBOX_ROOT\commands\update-skills.ps1" @args
}

# After a successful image rebuild, offer to re-seed skills from the fresh image
# in the same flow. update-skills.ps1 itself prompts about conflicts/obsolete
# skills, so this only needs the top-level yes/no. Skipped when non-interactive.
function _Powbox-OfferReseed {
    if ([System.Console]::IsInputRedirected) { return }
    $reply = Read-Host 'Re-seed skills from the freshly built image onto the config volumes now? [y/N]'
    if ($reply -match '^(y|yes)$') {
        & "$env:POWBOX_ROOT\commands\update-skills.ps1"
    } else {
        Write-Host "Skipped skill re-seed. Run 'agent-update-skills' later to refresh."
    }
}

function _Powbox-NormLabel {
    param([string]$Value)
    if (-not $Value -or $Value -eq '<no value>') { return 'unknown' }
    return $Value
}

# Show the powbox commit that built each layer of powbox-agent:latest, plus the
# powbox working-tree HEAD so a stale image (built from an older repo state) is
# obvious even when the agent binaries themselves are current. A piecemeal build
# can carry up to four distinct commits: the base image and the layer-set image
# each have their own, and the Claude layer can rebuild without touching the
# Codex layer below it. The base and layer-set commits are read from the labels
# the agent image inherits from its parents.
function agent-image-info {
    $img = "powbox-agent:latest"
    docker image inspect $img *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Image $img not found - build it with agent-update."
        return
    }
    $fmt = '{{index .Config.Labels `powbox.commit.base`}}|{{index .Config.Labels `powbox.commit.codex`}}|{{index .Config.Labels `powbox.commit.claude`}}|{{index .Config.Labels `powbox.codex.version`}}|{{index .Config.Labels `powbox.claude.version`}}|{{index .Config.Labels `powbox.layers.set`}}|{{index .Config.Labels `powbox.layers.digest`}}|{{index .Config.Labels `powbox.commit.layers`}}|{{index .Config.Labels `powbox.muse.version`}}|{{index .Config.Labels `powbox.agy.version`}}'
    $p = (docker image inspect $img --format $fmt) -split '\|'
    Write-Host "$img - powbox commit that built each layer:"
    Write-Host ("  base:         {0}" -f (_Powbox-NormLabel $p[0]))
    if (-not $p[5] -or $p[5] -eq '<no value>') {
        Write-Host "  layers:       none (lean image)"
    } else {
        Write-Host ("  layers:       {0}  (set {1}, digest {2})" -f (_Powbox-NormLabel $p[7]), $p[5], (_Powbox-NormLabel $p[6]))
    }
    Write-Host ("  codex:        {0}  (codex {1})" -f (_Powbox-NormLabel $p[1]), (_Powbox-NormLabel $p[3]))
    Write-Host ("  claude/top:   {0}  (claude {1})" -f (_Powbox-NormLabel $p[2]), (_Powbox-NormLabel $p[4]))
    # Muse Code is an opt-in harness copied in above Claude; it has no
    # powbox commit of its own, so only the release it was built with is shown.
    $museVer = if ($p.Count -gt 8) { $p[8] } else { "" }
    if ($museVer -and $museVer -ne '<no value>' -and $museVer -ne 'none') {
        Write-Host ("  muse:         {0}  (optional harness)" -f $museVer)
    }
    # The Antigravity CLI is opt-in the same way, and peer-only.
    $agyVer = if ($p.Count -gt 9) { $p[9] } else { "" }
    if ($agyVer -and $agyVer -ne '<no value>' -and $agyVer -ne 'none') {
        Write-Host ("  agy:          {0}  (optional peer)" -f $agyVer)
    }
    $head = git -C $env:POWBOX_ROOT rev-parse --short HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $head) {
        $dirty = git -C $env:POWBOX_ROOT status --porcelain 2>$null
        if ($dirty) { $head = "$head-dirty" }
        Write-Host ("  working tree: {0}" -f $head)
    }
}

# Print image provenance, then offer the skill re-seed, after a successful build.
function _Powbox-PostBuild {
    agent-image-info 2>$null
    _Powbox-OfferReseed
}

# Read the machine-readable update table once (one container start reads both
# baked agent versions). Each row is: name<TAB>status<TAB>baked<TAB>latest.
function _Powbox-AgentPorcelain {
    & "$env:POWBOX_ROOT\commands\check-updates.ps1" -Porcelain
}

function _Powbox-InvokeBuild {
    param(
        [ValidateSet("base", "layers", "agent", "all")]
        [string]$Target,
        [string]$ClaudeVersion = "",
        [string]$CodexVersion = "",
        [string]$MuseVersion = "",
        [switch]$Pull,
        [switch]$NoCache,
        [object[]]$ExtraArgs = @()
    )
    # A caller with no extra arguments forwards its own empty
    # ValueFromRemainingArguments parameter, which binds as $null and replaces
    # the @() default; $null.Count throws under a caller's Set-StrictMode.
    if ($null -eq $ExtraArgs) { $ExtraArgs = @() }
    $buildParams = @{ Target = $Target }
    if ($ClaudeVersion) { $buildParams["ClaudeVersion"] = $ClaudeVersion }
    if ($CodexVersion)  { $buildParams["CodexVersion"] = $CodexVersion }
    if ($MuseVersion)   { $buildParams["MuseVersion"] = $MuseVersion }
    if ($Pull)          { $buildParams["Pull"] = $true }
    if ($NoCache)       { $buildParams["NoCache"] = $true }

    for ($i = 0; $i -lt $ExtraArgs.Count; $i++) {
        $arg = [string]$ExtraArgs[$i]
        switch ($arg.ToLowerInvariant()) {
            '-target' {
                if ($i + 1 -ge $ExtraArgs.Count) { throw "Missing value for -Target" }
                $i++
                $buildParams["Target"] = [string]$ExtraArgs[$i]
            }
            '-claudeversion' {
                if ($i + 1 -ge $ExtraArgs.Count) { throw "Missing value for -ClaudeVersion" }
                $i++
                $buildParams["ClaudeVersion"] = [string]$ExtraArgs[$i]
            }
            '-codexversion' {
                if ($i + 1 -ge $ExtraArgs.Count) { throw "Missing value for -CodexVersion" }
                $i++
                $buildParams["CodexVersion"] = [string]$ExtraArgs[$i]
            }
            '-museversion' {
                if ($i + 1 -ge $ExtraArgs.Count) { throw "Missing value for -MuseVersion" }
                $i++
                $buildParams["MuseVersion"] = [string]$ExtraArgs[$i]
            }
            '-agyversion' {
                if ($i + 1 -ge $ExtraArgs.Count) { throw "Missing value for -AgyVersion" }
                $i++
                $buildParams["AgyVersion"] = [string]$ExtraArgs[$i]
            }
            '-pull' {
                $buildParams["Pull"] = $true
            }
            '-nocache' {
                $buildParams["NoCache"] = $true
            }
            default {
                throw "Unsupported build argument for agent-update: $arg"
            }
        }
    }

    & "$env:POWBOX_ROOT\build.ps1" @buildParams
}

# Build the unified agent image from a porcelain table, pinning each binary so
# Docker rebuilds only the layers that actually changed.
#   -Table        porcelain table rows (array of TAB-separated strings)
#   -Force        agents to force to their latest version (array of names)
#   -Target       build target (agent|all)
#   @ExtraArgs    extra args forwarded to build.ps1
# Agents not in the force list are pinned to their currently baked version so
# Docker reuses that install layer. The image stack is Codex -> stable linters ->
# Claude -> cheap upper layers: a Claude-only update rebuilds Claude plus those
# upper layers, while a Codex update also rebuilds the linters (the accepted,
# rarer cost).
function _Powbox-BuildFromTable {
    param(
        [string[]]$Table,
        [string[]]$Force,
        [ValidateSet("agent", "all")]
        [string]$Target = "agent",
        [Parameter(ValueFromRemainingArguments = $true)]
        [object[]]$ExtraArgs
    )
    $claudeVer = ""
    $codexVer = ""
    # The muse row exists only when the update check tracks Muse Code - baked,
    # asked for, or baked with its removal requested (see check-updates.sh);
    # without one no -MuseVersion is passed and build.ps1's own default decides.
    $museVer = ""
    foreach ($row in $Table) {
        if (-not $row) { continue }
        $fields = $row -split "`t"
        $name = $fields[0]
        if (-not $name -or $name -eq 'base' -or $name -eq 'layers') { continue }
        $baked = if ($fields.Count -gt 2) { $fields[2] } else { "" }
        $latest = if ($fields.Count -gt 3) { $fields[3] } else { "" }
        # Forced: install latest. Otherwise: pin baked so Docker reuses the layer.
        $ver = if ($Force -contains $name) { $latest } else { $baked }
        # '-' is the porcelain's empty marker (unknown/missing); leave unpinned so
        # the build falls back to the `latest` tag for that binary.
        if ($ver -eq '-') { $ver = "" }
        # Muse cannot take that fallback: with no -MuseVersion the build's
        # default is `none`, so a forced rebuild whose wanted release is unknown
        # (channel unreachable) would silently uninstall an opted-in reviewer.
        # Keep the baked release instead.
        if ($name -eq 'muse' -and -not $ver -and $baked -and $baked -ne '-') { $ver = $baked }
        switch ($name) {
            'claude' { $claudeVer = $ver }
            'codex'  { $codexVer = $ver }
            'muse'   { $museVer = $ver }
        }
    }
    _Powbox-InvokeBuild -Target $Target -ClaudeVersion $claudeVer -CodexVersion $codexVer -MuseVersion $museVer -ExtraArgs $ExtraArgs
}

# What powbox-agent:latest was asked to bake for Muse Code (its
# powbox.muse.version label): a release id, or the literal `latest` for an image
# hand-built that way - like the claude and codex version labels, it records the
# build argument, not what `latest` resolved to. "" when the image is missing or
# carries no Muse. For the one rebuild that has no update table to read it from;
# that rebuild puts every binary at its latest release anyway, so either value
# keeps Muse installed, which is the point.
function _Powbox-BakedMuseVersion {
    $v = docker image inspect powbox-agent:latest --format '{{index .Config.Labels `powbox.muse.version`}}' 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $v) { return "" }
    $v = ([string]$v).Trim()
    if ($v -eq '<no value>' -or $v -eq 'none') { return "" }
    return $v
}

# Nuclear option: rebuild the entire stack - base, the layer-set image when a
# set is selected, and the agent image - from the current repo commit,
# re-pulling the upstream base and ignoring the layer cache, with both agents at
# their latest release (build.ps1 all -Pull -NoCache). For when the images are
# in an unknown state and you want a clean slate. To pick up powbox recipe
# changes without discarding cache, use the much faster `agent-update -Refresh`
# instead.
function agent-full-rebuild {
    $table = _Powbox-AgentPorcelain
    if ($LASTEXITCODE -eq 0) {
        _Powbox-BuildFromTable -Table @($table) -Force @("claude", "codex", "muse") -Target all -Pull -NoCache @args
        return
    }
    # No table to pin from, so both agents fall back to `latest`. Muse has no
    # such fallback - without -MuseVersion the build bakes none - so carry
    # forward what the current image was built with, unless the standing
    # POWBOX_MUSE_VERSION already decides.
    $museKeep = if ($env:POWBOX_MUSE_VERSION) { "" } else { _Powbox-BakedMuseVersion }
    _Powbox-InvokeBuild -Target all -Pull -NoCache -MuseVersion $museKeep -ExtraArgs $args
}

# Show the full update report, then (if anything is stale) ask for confirmation
# before rebuilding. On confirmation we re-check rather than reusing the first
# result, so an update approved in another terminal while this prompt was waiting
# is still picked up. A stale base image is upstream of everything, so it triggers
# a full -Pull -NoCache rebuild of the base, the layer-set image and the agent
# image; otherwise only the stale agents are forced to latest and the unified
# image is rebuilt with minimal layers (the unchanged binary's layer is reused).
# A stale layer set (an edited set, or a different one selected) rebuilds through
# the `agent` target from cache, which bakes the layer-set image only when it is
# not current and leaves the base alone; both binaries stay pinned to their baked
# versions unless they are stale too.
#
# -Refresh removes the nothing-stale early exit and widens the build target to
# `all`: the full stack (base, layer-set image, agent) is rebuilt from the
# current repo state (cached, no -Pull), so recipe edits under docker/ are
# picked up even when every binary is current. No -NoCache is needed - Docker
# keys each layer's cache on its instruction content, so changed layers rebuild
# and unchanged ones are reused: the base and the layer set come out of the cache
# with new labels only, and so do the agent's install layers when the previous
# build pinned the same versions. The first -Refresh after an unpinned
# `build.ps1` run (both versions at `latest`) reinstalls both agents once,
# because the version arguments change from `latest` to numbers. Binaries are
# still pinned (stale ones to latest, current ones to their baked version), so a
# pure recipe refresh never silently bumps an agent; when updates ARE pending,
# -Refresh takes them too. Extra args go to build.ps1.
function agent-update {
    $refresh = $false
    $passthru = @()
    foreach ($arg in $args) {
        if (([string]$arg).ToLowerInvariant() -in @('-refresh', '--refresh')) {
            $refresh = $true
        } else {
            $passthru += $arg
        }
    }

    # check-updates.ps1 writes its report via Write-Host (the information
    # stream); 6>&1 captures it so we can both display it and scan it for the
    # "update available" marker without a second network round-trip. Keep this
    # marker in sync with commands/check-updates.ps1.
    $report = & "$env:POWBOX_ROOT\commands\check-updates.ps1" 6>&1 | ForEach-Object { $_.ToString() }
    $checkExit = $LASTEXITCODE
    $report | ForEach-Object { Write-Host $_ }
    if ($checkExit -ne 0) {
        Write-Error "agent-update: update check failed"
        return
    }

    # Provenance: which powbox commit built the current image vs. the working
    # tree. A current binary set can still sit on an image built from an older
    # repo - this surfaces that so the user can rebuild for repo changes alone
    # (which is exactly what -Refresh does).
    agent-image-info 2>$null

    $verb = 'update'
    if (-not ($report -match 'update available')) {
        if (-not $refresh) {
            Write-Host "All agent images are up to date. (agent-update -Refresh rebuilds the stack from the current repo state anyway.)"
            return
        }
        Write-Host "No binary/base updates - the full stack will be rebuilt from the current repo state (cached, no pull)."
        $verb = 'rebuild'
    }

    $reply = Read-Host "Proceed with the ${verb}? [y/N]"
    if ($reply -notmatch '^(y|yes)$') {
        Write-Host "Cancelled."
        return
    }

    # Re-read the porcelain table on confirmation so an update applied elsewhere
    # while this prompt was waiting is still picked up.
    $table = @(_Powbox-AgentPorcelain | Where-Object { $_ -and $_.Trim() })
    if ($LASTEXITCODE -ne 0 -or $table.Count -eq 0) {
        Write-Error "agent-update: update check failed"
        return
    }

    # A stale base is upstream of the agent image: rebuild base (with -Pull,
    # -NoCache) and the agent image on top. Otherwise force only the stale
    # agents to latest and rebuild the agent image with minimal layers.
    $baseStale = $false
    $layersStale = $false
    $stale = @()
    foreach ($row in $table) {
        $fields = $row -split "`t"
        $name = $fields[0]
        $status = if ($fields.Count -gt 1) { $fields[1] } else { "" }
        if ($name -eq 'base' -and $status -eq 'stale') { $baseStale = $true }
        if ($name -eq 'layers' -and $status -eq 'stale') { $layersStale = $true }
        if (($name -eq 'claude' -or $name -eq 'codex' -or $name -eq 'muse') -and $status -eq 'stale') {
            $stale += $name
        }
    }

    if ($baseStale) {
        Write-Host "Base image is stale — rebuilding base (with -Pull) and the images on top."
        _Powbox-BuildFromTable -Table $table -Force @("claude", "codex", "muse") -Target all -Pull -NoCache @passthru
        if ($LASTEXITCODE -eq 0) { _Powbox-PostBuild }
        return
    }

    if ($stale.Count -eq 0) {
        if ($refresh) {
            Write-Host "Refreshing the full image stack (both binaries pinned to their baked versions)."
            _Powbox-BuildFromTable -Table $table -Force @() -Target all @passthru
        } elseif ($layersStale) {
            Write-Host "Layer set changed — rebuilding the layer-set and agent images from cache (both binaries pinned to their baked versions)."
            _Powbox-BuildFromTable -Table $table -Force @() -Target agent @passthru
        } else {
            Write-Host "Nothing to update — already up to date."
            return
        }
        if ($LASTEXITCODE -eq 0) { _Powbox-PostBuild }
        return
    }

    $target = if ($refresh) { 'all' } else { 'agent' }
    if ($refresh) {
        Write-Host "Updating: $($stale -join ', ') — and refreshing the full stack from the current repo state."
    } else {
        Write-Host "Updating: $($stale -join ', ') (rebuilding only the affected image layers)."
    }
    _Powbox-BuildFromTable -Table $table -Force $stale -Target $target @passthru
    if ($LASTEXITCODE -eq 0) { _Powbox-PostBuild }
}

# Print the standard 'docker ps' table for the given filters, appending a marker to each
# self-hosted (-Isolated) row so you can tell WHICH instance it is and resume it without
# an inspect:  [self-hosted name=<-Name as entered> repo=<spec> ref=<ref>]  (fields are
# omitted when empty, so an unnamed instance shows just repo/ref and an old container
# with none of the labels shows a bare [self-hosted]). The self-hosted set is resolved
# with a label FILTER (docker ps --filter label=powbox.self-hosted=true) and the per-row
# name/repo/ref come from the powbox.instance-name/repo/ref labels via `docker inspect
# --format {{index ...}}` — both portable, unlike the '{{.Label ...}}' column podman's
# docker shim rejects. The name shown is the RAW -Name (the powbox.instance-name label),
# which disambiguates two names that slugify to the same container-name shape. A field
# value containing whitespace or shell metacharacters is single-quoted (e.g.
# name='Feature A') so the marker stays unambiguous and pastes straight back into -Name;
# the raw value is preserved, so its identity hash still recomputes. The header and
# dir-mounted rows pass through unchanged, so the output is identical to before when no
# self-hosted container exists.

# Render one marker field value (see powbox.sh _powbox_marker_field): verbatim when
# "simple" (repo specs/refs with slashes, colons, @, dots stay readable), else single-
# quoted so a value with spaces/metacharacters is unambiguous and pasteable into a resume
# command. PowerShell single-quote escaping doubles an embedded quote. The raw value is
# never altered, only how it is displayed.
function _Powbox-MarkerField([string]$v) {
    if ($v -match '[^A-Za-z0-9._/@:+-]') { "'" + $v.Replace("'", "''") + "'" } else { $v }
}

function _Powbox-AgentList {
    param([string[]]$Filters)
    $cand = @(docker ps -a @Filters --filter "label=powbox.self-hosted=true" --format "{{.Names}}" | Where-Object { $_ })
    # Markers keyed by container name, read from the labels in one inspect. Fields are
    # separated by \x1f (US, [char]31), NOT a tab: a non-whitespace separator keeps an
    # empty field (an unnamed instance's blank instance-name) from being lost, matching
    # powbox.sh. .Split keeps empty entries, so columns stay positional.
    $markers = @{}
    if ($cand.Count -gt 0) {
        $sep = [char]31
        $fmt = '{{.Name}}' + $sep + '{{index .Config.Labels `powbox.instance-name`}}' + $sep + '{{index .Config.Labels `powbox.repo`}}' + $sep + '{{index .Config.Labels `powbox.ref`}}'
        docker inspect --format $fmt @cand 2>$null | ForEach-Object {
            $parts = $_.Split($sep)
            $n = $parts[0].TrimStart('/') # docker inspect's .Name is /-prefixed
            if (-not $n) { return }
            # A missing label can surface as the literal "<no value>" (Docker renders a
            # nil labels map that way for `index`), so an old/pre-label container would
            # otherwise show "name=<no value> repo=<no value> ...". Treat it as empty so
            # such a container shows a bare [self-hosted], matching the repo's other label
            # reads (commands/check-updates.ps1, build-image.ps1).
            $iname = if ($parts.Count -ge 2 -and $parts[1] -ne '<no value>') { $parts[1] } else { '' }
            $irepo = if ($parts.Count -ge 3 -and $parts[2] -ne '<no value>') { $parts[2] } else { '' }
            $iref = if ($parts.Count -ge 4 -and $parts[3] -ne '<no value>') { $parts[3] } else { '' }
            $m = " [self-hosted"
            if ($iname) { $m += " name=$(_Powbox-MarkerField $iname)" }
            if ($irepo) { $m += " repo=$(_Powbox-MarkerField $irepo)" }
            if ($iref) { $m += " ref=$(_Powbox-MarkerField $iref)" }
            $m += "]"
            $markers[$n] = $m
        }
    }
    docker ps -a @Filters --format "table {{.ID}}`t{{.Names}}`t{{.Status}}`t{{.Image}}" | ForEach-Object {
        $line = $_
        # Names is field 2 of the table (ID NAMES STATUS IMAGE), and a container name
        # never contains whitespace, so the 2nd whitespace-delimited token is the
        # row's exact name. Compare it for EQUALITY: matching the whole line by
        # substring would mislabel a row when one container name is a substring of
        # another (claude-foo vs claude-foo-bar) or appears in another column. The
        # header row's field 2 ("ID") matches no container, so it passes through.
        $rowName = ($line.TrimStart() -split '\s+', 3)[1]
        $marked = if ($markers.ContainsKey($rowName)) { $markers[$rowName] } else { "" }
        "$line$marked"
    }
}

function cc-list {
    _Powbox-AgentList -Filters @("--filter", "name=claude-")
}

function cx-list {
    _Powbox-AgentList -Filters @("--filter", "name=codex-")
}

function cm-list {
    _Powbox-AgentList -Filters @("--filter", "name=muse-")
}

function agent-list {
    _Powbox-AgentList -Filters @("--filter", "name=claude-", "--filter", "name=codex-", "--filter", "name=muse-")
}

function agent-volumes {
    docker volume ls --filter "name=claude-config" --filter "name=codex-config" --filter "name=muse-config" --filter "name=gemini-config" --filter "name=agent-" --format "table {{.Name}}`t{{.Driver}}`t{{.Mountpoint}}"
}
