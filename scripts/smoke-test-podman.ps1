param(
  [string]$Image = "powbox-agent:latest"
)

# Smoke-test the rootless-Podman support a layer set bakes into the agent image
# (the full set's Podman block). This is the automated guard
# docs/rootless-podman.md's manual validation prompt asked for: run it after a
# Podman bump so engine regressions (a dropped containers.conf drop-in, a
# Podman that lost the `compose` subcommand, a nested run that no longer starts)
# surface here instead of the next time someone needs a nested container.
#
# The image is exercised as a throwaway `docker run`. The agent entrypoint is
# bypassed (--entrypoint /bin/sh, like the other smoke stages), so the launch-time
# wiring the launcher normally supplies via the compose overlays is replicated on
# the command line here: /dev/net/tun (compose.netdev.yml, nested networking),
# /dev/fuse (compose.fuse.yml, overlay storage; vfs fallback otherwise), and
# seccomp/apparmor/systempaths=unconfined + SYS_ADMIN/NET_ADMIN/NET_RAW
# (compose.shared.yml) - without which crun/netavark EPERM and nothing runs.
#
# The probe has two halves. The engine-wiring checks (podman present, the
# containers.conf drop-in, `podman info`, the `podman compose` subcommand) need no
# devices and run on EVERY host. The nested-run + published-port + Compose
# exec-form-health-check checks need
# /dev/net/tun, so they self-skip when it is absent (e.g. Docker Desktop's VM under
# `auto`, where the Windows host cannot see the device) - a host that cannot do
# nested networking still validates the baked engine wiring instead of skipping
# blind, and is not treated as a regression. Device selection mirrors the launcher's
# POWBOX_PODMAN gate (POWBOX_FUSE is the deprecated alias): `on` forces both
# devices, `off` skips the whole stage, `auto` (default) attaches what the host
# exposes.
#
# Engine presence is not this stage's job in the umbrella run. On an image built
# from a layer set that installs Podman (full), a missing engine fails Stage 1b
# through the set's `command -v podman` presence probe; on the lean image and the
# `browser` image Podman is absent by design, and commands/smoke-test.ps1
# reports this stage as not applicable, running it only on an image that has
# podman on its PATH. The in-container `command -v podman` check below stays
# because this script can be run directly, where nothing else asserts presence.
# A broken engine on an image that has one - a missing podman-compose, a dropped
# drop-in, a `podman info` that fails - still FAILS this stage rather than
# skipping, on any host.

$ErrorActionPreference = "Stop"

$podmanRequest = if ($env:POWBOX_PODMAN) { $env:POWBOX_PODMAN } elseif ($env:POWBOX_FUSE) { $env:POWBOX_FUSE } else { "auto" }
$haveFuse = $false
$haveTun = $false
switch ($podmanRequest) {
  "on" { $haveFuse = $true; $haveTun = $true }
  "off" {
    Write-Host "Skipping Podman smoke test (POWBOX_PODMAN=off)."
    return
  }
  default {
    if (Test-Path "/dev/fuse") { $haveFuse = $true }
    if (Test-Path "/dev/net/tun") { $haveTun = $true }
  }
}

# The storage + networking devices the host exposes. The engine-wiring checks need
# neither; only the nested-run + published-port checks need /dev/net/tun, and they
# self-skip inside the container when it is absent.
$runArgs = @(
  "run", "--rm",
  "--cap-add", "SYS_ADMIN",
  "--cap-add", "NET_ADMIN",
  "--cap-add", "NET_RAW",
  "--security-opt", "seccomp=unconfined",
  "--security-opt", "apparmor=unconfined",
  "--security-opt", "systempaths=unconfined"
)
$fuseNote = "vfs storage (no /dev/fuse)"
if ($haveFuse) {
  $runArgs += @("--device", "/dev/fuse:/dev/fuse")
  $fuseNote = "overlay storage (/dev/fuse)"
}
if ($haveTun) {
  $runArgs += @("--device", "/dev/net/tun:/dev/net/tun")
  $tunNote = "/dev/net/tun"
}
else {
  $tunNote = "no /dev/net/tun (nested-run checks will be skipped)"
}

Write-Host "Podman smoke test against $Image - $tunNote, $fuseNote."

# The in-container probe, built with explicit LF joins (single-quoted lines so
# PowerShell leaves the shell $vars alone; a here-string would inherit this file's
# CRLF endings and the stray ^M would break /bin/sh -lc). A non-zero exit is a
# failure: there is no skip sentinel. Its `command -v podman` check covers a direct
# run of this script, where a missing engine must still fail; the umbrella runs
# this stage only on an image with podman on its PATH. The lines must contain no
# single quotes.
$script = @(
  'set -eu'
  'fail() { echo "FAIL: $*" >&2; exit 1; }'
  'command -v podman >/dev/null 2>&1 || fail "podman is not installed in this image"'
  '_xdg="${XDG_RUNTIME_DIR:-/home/node/.local/run}"'
  'mkdir -p "$_xdg" && chmod 700 "$_xdg"'
  'export XDG_RUNTIME_DIR="$_xdg"'
  'if [ "${SMOKE_HAVE_FUSE:-false}" != true ]; then'
  '  mkdir -p "$HOME/.config/containers"'
  '  printf "[storage]\ndriver = \"vfs\"\n" >"$HOME/.config/containers/storage.conf"'
  'fi'
  '[ "$(id -u)" -eq 1000 ] || fail "not running as uid 1000 (node)"'
  'command -v podman-compose >/dev/null 2>&1 || fail "podman-compose missing"'
  'command -v docker >/dev/null 2>&1 || fail "docker shim missing"'
  'grep -q "^node:" /etc/subuid || fail "no node: range in /etc/subuid"'
  'grep -q "^node:" /etc/subgid || fail "no node: range in /etc/subgid"'
  'info=$(podman info --format "{{.Host.Security.Rootless}}|{{.Host.CgroupManager}}|{{.Host.NetworkBackend}}" 2>/dev/null) || fail "podman info failed"'
  '[ "$info" = "true|cgroupfs|netavark" ] || fail "podman info = [$info], want [true|cgroupfs|netavark]"'
  'grep -Eqr "firewall_driver.*iptables" /etc/containers/containers.conf.d/ || fail "firewall_driver=iptables drop-in missing (netavark would try nft)"'
  '# The drop-in routes conmon through the wrapper that keeps its oom markers out'
  '# of the directory a container was started from (conmon-wrapper.sh).'
  'conmon_path=$(podman info --format "{{.Host.Conmon.Path}}" 2>/dev/null) || fail "podman info (conmon path) failed"'
  '[ "$conmon_path" = /usr/local/libexec/powbox-conmon ] || fail "podman uses conmon [$conmon_path], want the /usr/local/libexec/powbox-conmon wrapper"'
  '# Unqualified image names resolve against Docker Hub alone (the registries.conf drop-in).'
  'search=$(podman info --format "{{json .Registries.search}}" 2>/dev/null) || fail "podman info (search registries) failed"'
  '[ "$search" = "[\"docker.io\"]" ] || fail "unqualified-search registries are $search, want [\"docker.io\"] (registries.conf drop-in missing or another registry added?)"'
  'podman compose version >/dev/null 2>&1 || fail "podman compose subcommand missing (Podman < 4.7?)"'
  'if [ "${SMOKE_HAVE_TUN:-false}" != true ]; then'
  '  echo "Podman engine wiring OK (static checks). Skipping nested-run + published-port + short-name pull + restart + Compose exec-form health-check checks: /dev/net/tun was not attached on this host."'
  '  exit 0'
  'fi'
  'out=$(podman run --quiet --rm docker.io/library/alpine echo nested_ok 2>&1) || fail "podman run on the default network failed: $out"'
  'printf "%s" "$out" | grep -qx nested_ok || fail "unexpected nested-run output: $out"'
  'podman network create smoke-net >/dev/null || fail "podman network create failed"'
  'cid=""'
  'compose_dir=""'
  'compose_proj=""'
  '# Best-effort teardown: drop errexit for the whole trap so no failing teardown'
  '# command (e.g. the rm -rf tail) can abort it early and leak the rest.'
  'cleanup() { set +e; [ -n "$cid" ] && podman rm -f "$cid" >/dev/null 2>&1; podman network rm smoke-net >/dev/null 2>&1; if [ -n "$compose_proj" ]; then [ -n "$compose_dir" ] && docker compose -f "$compose_dir/docker-compose.yml" -p "$compose_proj" down -v >/dev/null 2>&1; for c in $(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" 2>/dev/null); do podman rm -f "$c" >/dev/null 2>&1; done; podman network rm "${compose_proj}_default" >/dev/null 2>&1; fi; [ -n "$compose_dir" ] && rm -rf "$compose_dir"; return 0; }'
  'trap cleanup EXIT'
  'cid=$(podman run --quiet -d --network smoke-net -p 127.0.0.1:8099:8099 docker.io/library/alpine sleep 30) || fail "podman run -d -p on a bridge network failed (netavark firewall_driver / route_localnet regression?)"'
  'sleep 2'
  'podman ps --filter "id=$cid" --filter status=running -q | grep -q . || fail "published-port container did not stay running: $(podman logs "$cid" 2>&1 | tail -3)"'
  '# A running conmon sits in the persist directory, not in the directory of the shell'
  '# that started it, so an oom marker it writes cannot land in a checkout.'
  'conmon_pid=$(podman inspect --format "{{.State.ConmonPid}}" "$cid") || fail "podman inspect (conmon pid) failed"'
  'conmon_cwd=$(readlink "/proc/$conmon_pid/cwd") || fail "cannot read the cwd of conmon pid $conmon_pid"'
  'case "$conmon_cwd" in */persist/"$cid") ;; *) fail "conmon runs in [$conmon_cwd], want the container persist directory (conmon wrapper not applied?)" ;; esac'
  '# Compose exec-form health check (mirror of scripts/smoke-test-podman.sh section 4).'
  '# "hc" (/bin/true) must reach healthy, the negative control "bad" (/bin/false) must be'
  '# driven to unhealthy, and "distroless" repeats the exec-form check on an image without a'
  '# shell. Exercised via "docker compose" (the shim spelling agents use).'
  'compose_dir=$(mktemp -d) || fail "mktemp -d for the compose health-check fixture failed"'
  'chmod 700 "$compose_dir"'
  'compose_proj="smokehc$(od -An -N6 -tx1 /dev/urandom 2>/dev/null | tr -d " \n")"'
  '[ "$compose_proj" = smokehc ] && compose_proj="smokehc$$"'
  '# Pre-pull the shell-less image, so a registry outage is a visible skip of that one service.'
  'distroless_image="registry.k8s.io/pause:3.9"'
  'distroless_ok=false'
  'if podman pull -q "$distroless_image" >/dev/null 2>&1; then'
  '  distroless_ok=true'
  'else'
  '  echo "SKIP [DISTROLESS]: could not pull ${distroless_image} (registry unreachable) -- the shell-less Compose health-check service is skipped; the alpine services still run."'
  'fi'
  'cat >"$compose_dir/docker-compose.yml" <<"SMOKE_COMPOSE_YAML"'
  'services:'
  '  hc:'
  '    image: docker.io/library/alpine'
  '    command: ["sleep", "120"]'
  '    healthcheck:'
  '      test: ["CMD", "/bin/true"]'
  '      interval: 2s'
  '      timeout: 2s'
  '      retries: 3'
  '      start_period: 1s'
  '  bad:'
  '    image: docker.io/library/alpine'
  '    command: ["sleep", "120"]'
  '    healthcheck:'
  '      test: ["CMD", "/bin/false"]'
  '      interval: 2s'
  '      timeout: 2s'
  '      retries: 3'
  '      start_period: 1s'
  'SMOKE_COMPOSE_YAML'
  '# Append the shell-less service only when its image pulled. Quoted heredoc'
  '# delimiter -> no expansion; the image literal matches $distroless_image above.'
  'if [ "$distroless_ok" = true ]; then'
  '  cat >>"$compose_dir/docker-compose.yml" <<"SMOKE_COMPOSE_DISTROLESS"'
  '  distroless:'
  '    image: registry.k8s.io/pause:3.9'
  '    healthcheck:'
  '      test: ["CMD", "/pause"]'
  '      interval: 2s'
  '      timeout: 2s'
  '      retries: 3'
  '      start_period: 1s'
  'SMOKE_COMPOSE_DISTROLESS'
  'fi'
  'up_out=$(docker compose -f "$compose_dir/docker-compose.yml" -p "$compose_proj" up -d 2>&1) || fail "docker compose up on the exec-form health-check fixture failed: $up_out"'
  'hc_cid=$(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" --filter "label=com.docker.compose.service=hc" 2>/dev/null | head -n1)'
  '[ -n "$hc_cid" ] || fail "compose service container not found for project $compose_proj (compose up did not create it)"'
  'bad_cid=$(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" --filter "label=com.docker.compose.service=bad" 2>/dev/null | head -n1)'
  '[ -n "$bad_cid" ] || fail "compose negative-control container not found for project $compose_proj (compose up did not create it)"'
  '# 4a. The exec form must arrive on the container unchanged. The health outcome cannot tell a'
  '# preserved check from a shell-wrapped one: alpine has a shell, and /pause never exits.'
  'assert_exec_form() {'
  '  _test=$(podman inspect --format "{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Test}}{{end}}" "$1") || fail "podman inspect (health check) failed for $1"'
  '  [ "$_test" = "[\"CMD\",\"$2\"]" ] || fail "compose wired the exec-form health check [\"CMD\",\"$2\"] as ${_test:-nothing} -- see docs/rootless-podman.md Compose health-check behavior"'
  '}'
  'assert_exec_form "$hc_cid" /bin/true'
  'assert_exec_form "$bad_cid" /bin/false'
  'if [ "$distroless_ok" = true ]; then'
  '  dl_cid=$(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" --filter "label=com.docker.compose.service=distroless" 2>/dev/null | head -n1)'
  '  [ -n "$dl_cid" ] || fail "distroless compose service container not found for project $compose_proj (compose up did not create it)"'
  '  assert_exec_form "$dl_cid" /pause'
  'fi'
  '# 4b. Propagation, with a negative control: no systemd here, so the periodic timer never fires'
  '# and the check is driven with "podman healthcheck run". "bad" must reach unhealthy, not merely'
  '# fail to reach healthy, so a check that never ran cannot pass as the control.'
  'drive_health() { _n=0; _h=""; while [ "$_n" -lt "$2" ]; do podman healthcheck run "$1" >/dev/null 2>&1 || true; _h=$(podman inspect --format "{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}" "$1" 2>/dev/null || true); [ "$_h" = healthy ] && break; _n=$((_n + 1)); sleep 1; done; printf "%s" "${_h:-unknown}"; }'
  'hc_health=$(drive_health "$hc_cid" 15)'
  '[ "$hc_health" = healthy ] || fail "compose exec-form health check never reached healthy (last state: ${hc_health}); a service stuck at starting/unhealthy fails here -- see docs/rootless-podman.md Compose health-check behavior"'
  'bad_health=$(drive_health "$bad_cid" 8)'
  '[ "$bad_health" = unhealthy ] || fail "negative control did not become unhealthy after driven failures (last state: ${bad_health}); the check did not run, so the healthy result above proves nothing"'
  'echo "Negative control OK: the never-succeeding /bin/false service was driven to unhealthy as expected (last state: ${bad_health})."'
  '# 5. Unqualified image names through podman, the docker shim and docker compose (mirror of'
  '# scripts/smoke-test-podman.sh section 5). The image is not in the alias list and the graphroot'
  '# starts empty; the image is removed before the next spelling, because a short name matching a'
  '# local image skips the search registries.'
  'short_image="traefik/whoami:v1.11.0"'
  'short_ref="docker.io/traefik/whoami:v1.11.0"'
  'printf "services:\n  short:\n    image: %s\n" "$short_image" >"$compose_dir/short-name.yml"'
  'for spelling in podman docker compose; do'
  '  case "$spelling" in'
  '  podman) pull_out=$(podman pull -q "$short_image" 2>&1) || fail "podman pull $short_image failed: $pull_out" ;;'
  '  docker) pull_out=$(docker pull -q "$short_image" 2>&1) || fail "docker pull $short_image (shim) failed: $pull_out" ;;'
  '  compose) pull_out=$(docker compose -f "$compose_dir/short-name.yml" -p "${compose_proj}sn" pull 2>&1) || fail "docker compose pull $short_image failed: $pull_out" ;;'
  '  esac'
  '  podman image exists "$short_ref" || fail "$spelling did not resolve the short name $short_image to $short_ref: $pull_out"'
  '  podman rmi -f "$short_ref" >/dev/null 2>&1 || fail "podman rmi $short_ref failed"'
  'done'
  'echo "Podman engine OK: rootless nested run, bridge published port, the compose subcommand, Compose exec-form health checks (wired unchanged, driven to healthy and unhealthy), and short-name pulls through podman, docker and docker compose all work."'
) -join "`n"

$baseArgCount = $runArgs.Count
$runArgs += @(
  "-e", "SMOKE_HAVE_FUSE=$($haveFuse.ToString().ToLower())",
  "-e", "SMOKE_HAVE_TUN=$($haveTun.ToString().ToLower())",
  "--entrypoint", "/bin/sh", $Image, "-lc", $script
)

# Tee the probe output to a log so we can detect the ONE self-skip the probe emits --
# the distroless (shell-less) Compose service when its image cannot be pulled -- and
# surface it in the umbrella banner via the parent's marker. This script runs as the
# host user (it can write the marker); the nested container's rootless userns cannot.
# Tee-Object is a cmdlet, so $LASTEXITCODE still reflects docker's exit after the pipe.
$probeLog = New-TemporaryFile
docker @runArgs 2>&1 | Tee-Object -FilePath $probeLog.FullName
$rc = $LASTEXITCODE

if ($env:POWBOX_SMOKE_SKIP_MARKER -and (Select-String -LiteralPath $probeLog.FullName -SimpleMatch 'SKIP [DISTROLESS]' -Quiet)) {
  Set-Content -LiteralPath $env:POWBOX_SMOKE_SKIP_MARKER -Value 'rootless Podman distroless Compose health check (shell-less image could not be pulled)'
}
Remove-Item -LiteralPath $probeLog.FullName -ErrorAction SilentlyContinue

if ($rc -ne 0) {
  throw "Podman smoke test failed (exit $rc). See container output above."
}

# 6. A start with leftover runtime state (mirror of scripts/smoke-test-podman.sh
# section 6). Boots the real entrypoint-core.sh the way the launcher's image-store
# writer does, with --init as compose.shared.yml sets it, runs the shared phases in
# scripts/smoke-test-podman-restart.bash, and SIGKILLs the outer container between
# them, like a host crash. Needs /dev/net/tun like the nested half. It gets a network
# of its own because the default bridge hands the container the host's resolver, which
# the firewall blocks when it is a private or tailnet address (see the Bash twin).
if (-not $haveTun) {
  Write-Host "Skipping the Podman restart probe: /dev/net/tun was not attached on this host."
  Write-Host "Smoke test (podman) passed."
  return
}
$restartScriptPath = Join-Path $PSScriptRoot 'smoke-test-podman-restart.bash'
$restartScript = (Get-Content -Raw -Encoding UTF8 -LiteralPath $restartScriptPath) -replace "`r`n", "`n"
if ([string]::IsNullOrWhiteSpace($restartScript)) {
  throw "Podman smoke test failed: $restartScriptPath is empty or unreadable."
}
$restartName = "powbox-smoke-podman-restart-$PID-$(Get-Random)"
$restartArgs = @($runArgs | Select-Object -First $baseArgCount | Where-Object { $_ -ne "run" -and $_ -ne "--rm" })

function Exit-RestartProbe([string]$Reason) {
  Write-Host "--- logs of $restartName ---"
  docker logs $restartName 2>&1 | Write-Host
  throw "Podman smoke test failed (restart probe): $Reason"
}

# Waits until the container has printed its ready line $Want times, one per start.
function Wait-RestartReady([int]$Want) {
  for ($n = 0; $n -lt 120; $n++) {
    $logs = (docker logs $restartName 2>&1 | Out-String)
    $count = ([regex]::Matches($logs, '(?m)^powbox-smoke-ready\r?$')).Count
    if ($count -ge $Want) { return }
    $running = (docker inspect --format '{{.State.Running}}' $restartName 2>$null | Out-String).Trim()
    if ($running -ne "true") { Exit-RestartProbe "the container stopped before its entrypoint finished (start $Want)" }
    Start-Sleep -Seconds 1
  }
  Exit-RestartProbe "the entrypoint did not finish within 120s (start $Want)"
}

try {
  Write-Host "Podman restart probe: booting entrypoint-core.sh in $restartName."
  docker network create $restartName | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Podman smoke test failed (restart probe): docker network create failed" }
  docker run -d --init --name $restartName --network $restartName @restartArgs `
    --entrypoint /usr/local/bin/entrypoint-core.sh `
    -e AGENT_CONFIG_DIR=/tmp/powbox-smoke-agent `
    -e AGENT_SETUP_HOOK= `
    -e POWBOX_PLUGIN_WAIT=0 `
    $Image sh -c 'echo powbox-smoke-ready; exec sleep infinity' | Out-Null
  if ($LASTEXITCODE -ne 0) { Exit-RestartProbe "docker run of the restart container failed" }
  Wait-RestartReady 1
  $beforeOut = (docker exec $restartName bash -c $restartScript powbox-podman-restart before 2>&1 | Out-String)
  if ($LASTEXITCODE -ne 0) { Exit-RestartProbe "phase before: $beforeOut" }
  $startMatch = [regex]::Match($beforeOut, '(?m)^START=(\S+)')
  if (-not $startMatch.Success) { Exit-RestartProbe "phase before printed no START= line: $beforeOut" }
  $startBefore = $startMatch.Groups[1].Value
  docker kill $restartName | Out-Null
  if ($LASTEXITCODE -ne 0) { Exit-RestartProbe "docker kill failed" }
  docker start $restartName | Out-Null
  if ($LASTEXITCODE -ne 0) { Exit-RestartProbe "docker start after the kill failed" }
  Wait-RestartReady 2
  # Without the entrypoint's announcement the phase below could pass on a Podman
  # that happened to tolerate the stale state, proving nothing about the reset.
  $restartLogs = (docker logs $restartName 2>&1 | Out-String)
  if (-not $restartLogs.Contains("Note: cleared the Podman runtime state")) {
    Exit-RestartProbe "the restarted entrypoint did not report clearing stale Podman runtime state"
  }
  $afterOut = (docker exec $restartName bash -c $restartScript powbox-podman-restart after $startBefore 2>&1 | Out-String)
  if ($LASTEXITCODE -ne 0) { Exit-RestartProbe "phase after: $afterOut" }
  Write-Host $afterOut.TrimEnd()
}
finally {
  docker rm -f $restartName 2>&1 | Out-Null
  docker network rm $restartName 2>&1 | Out-Null
}
Write-Host "Smoke test (podman) passed."
