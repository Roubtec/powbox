#!/usr/bin/env bash
set -euo pipefail

# Smoke-test the rootless-Podman support a layer set bakes into the agent image
# (the full set's Podman block). This is the automated guard
# docs/rootless-podman.md's manual validation prompt asked for: run it after a
# Podman bump so engine regressions (a dropped containers.conf drop-in, a
# Podman that lost the `compose` subcommand, a nested run that no longer starts)
# surface here instead of the next time someone needs a nested container.
#
# The image is exercised as a throwaway `docker run`. The agent entrypoint is
# bypassed (--entrypoint /bin/sh, like the other smoke stages), so the launch-time
# wiring the launcher normally supplies via the compose overlays must be replicated
# on the command line here:
#   * /dev/net/tun  (compose.netdev.yml) — slirp4netns/pasta need it for EVERY run
#   * /dev/fuse     (compose.fuse.yml)   — overlay storage driver; vfs fallback else
#   * seccomp/apparmor/systempaths=unconfined + SYS_ADMIN/NET_ADMIN/NET_RAW
#       (compose.shared.yml) — without these crun/netavark EPERM and nothing runs.
#
# The probe has two halves. The engine-wiring checks (podman present, the
# containers.conf drop-in, `podman info`, the `podman compose` subcommand) need no
# devices and run on EVERY host. The nested-run + published-port + Compose
# exec-form-health-check checks need
# /dev/net/tun, so they self-skip when it is absent (e.g. Docker Desktop's VM under
# `auto`, where the device is not exposed) — a host that cannot do nested
# networking still validates the baked engine wiring instead of skipping blind, and
# is not treated as a regression. Device selection mirrors the launcher's
# POWBOX_PODMAN gate (POWBOX_FUSE is the deprecated alias): `on` forces both
# devices, `off` skips the whole stage, `auto` (default) attaches what the host
# exposes.
#
# Engine presence is not this stage's job in the umbrella run. On an image built
# from a layer set that installs Podman (full), a missing engine fails Stage 1b
# through the set's `command -v podman` presence probe; on the lean image and the
# `browser` image Podman is absent by design, and commands/smoke-test.sh
# reports this stage as not applicable, running it only on an image that has
# podman on its PATH. The in-container `command -v podman` check below stays
# because this script can be run directly, where nothing else asserts presence.
# A broken engine on an image that has one - a missing podman-compose, a dropped
# drop-in, a `podman info` that fails - still FAILS this stage rather than
# skipping, on any host.

IMAGE="${1:-powbox-agent:latest}"

have_fuse=false
have_tun=false
case "${POWBOX_PODMAN:-${POWBOX_FUSE:-auto}}" in
on)
	have_fuse=true
	have_tun=true
	;;
off)
	echo "Skipping Podman smoke test (POWBOX_PODMAN=off)."
	exit 0
	;;
*)
	[ -e /dev/fuse ] && have_fuse=true
	[ -e /dev/net/tun ] && have_tun=true
	;;
esac

run_args=(
	--rm
	--cap-add SYS_ADMIN
	--cap-add NET_ADMIN
	--cap-add NET_RAW
	--security-opt seccomp=unconfined
	--security-opt apparmor=unconfined
	--security-opt systempaths=unconfined
)
# Attach the storage + networking devices the host exposes. The engine-wiring
# checks need neither; only the nested-run + published-port checks need
# /dev/net/tun, and they self-skip inside the container when it is absent.
fuse_note="vfs storage (no /dev/fuse)"
if [ "$have_fuse" = true ]; then
	run_args+=(--device /dev/fuse:/dev/fuse)
	fuse_note="overlay storage (/dev/fuse)"
fi
if [ "$have_tun" = true ]; then
	run_args+=(--device /dev/net/tun:/dev/net/tun)
	tun_note="/dev/net/tun"
else
	tun_note="no /dev/net/tun (nested-run checks will be skipped)"
fi

echo "Podman smoke test against $IMAGE — ${tun_note}, ${fuse_note}."

# The in-container probe. Single-quoted so the host shell leaves its $vars alone;
# it must therefore contain no single quotes. A non-zero exit is a failure: there
# is no whole-stage skip sentinel. Its `command -v podman` check covers a direct
# run of this script, where a missing engine must still fail; the umbrella runs
# this stage only on an image with podman on its PATH. The output is tee'd to a log so the outer script can detect the ONE self-skip the probe
# can emit — the distroless (shell-less) Compose service when its image cannot be
# pulled — and surface it in the umbrella banner (this file runs as the host user, so
# it can write the parent's marker; the nested container's rootless userns cannot).
probe_log=$(mktemp "${TMPDIR:-/tmp}/powbox-smoke-podman-probe.XXXXXX")
set +e
docker run "${run_args[@]}" \
	-e SMOKE_HAVE_FUSE="$have_fuse" \
	-e SMOKE_HAVE_TUN="$have_tun" \
	--entrypoint /bin/sh "$IMAGE" -lc '
set -eu

fail() { echo "FAIL: $*" >&2; exit 1; }

# The umbrella runs this stage only on an image with podman on its PATH; this check
# covers a direct run of the script, where a missing engine must still FAIL.
command -v podman >/dev/null 2>&1 || fail "podman is not installed in this image"

# Entrypoint prep we bypass with --entrypoint: mirror the two things
# entrypoint-core.sh does for Podman — a private runtime dir (created, locked to
# 700, and exported), and (only when /dev/fuse is absent) a vfs storage.conf, since
# the overlay default needs fuse-overlayfs. No shared image store is mounted into
# this throwaway container, so the graphroot starts empty and the
# additionalimagestores wiring in entrypoint-core.sh is irrelevant here.
_xdg="${XDG_RUNTIME_DIR:-/home/node/.local/run}"
mkdir -p "$_xdg" && chmod 700 "$_xdg"
export XDG_RUNTIME_DIR="$_xdg"
if [ "${SMOKE_HAVE_FUSE:-false}" != true ]; then
	mkdir -p "$HOME/.config/containers"
	printf "[storage]\ndriver = \"vfs\"\n" >"$HOME/.config/containers/storage.conf"
fi

# 1. Engine sanity + static wiring (no network — runs on every host, including one
# that cannot expose /dev/net/tun). The cgroup manager + network backend come from
# the baked containers.conf drop-in; a base bump that drops or overrides it changes
# these. Rootless must be true.
[ "$(id -u)" -eq 1000 ] || fail "not running as uid 1000 (node)"
command -v podman-compose >/dev/null 2>&1 || fail "podman-compose missing"
command -v docker >/dev/null 2>&1 || fail "docker shim missing"
grep -q "^node:" /etc/subuid || fail "no node: range in /etc/subuid"
grep -q "^node:" /etc/subgid || fail "no node: range in /etc/subgid"

info=$(podman info --format "{{.Host.Security.Rootless}}|{{.Host.CgroupManager}}|{{.Host.NetworkBackend}}" 2>/dev/null) || fail "podman info failed"
[ "$info" = "true|cgroupfs|netavark" ] || fail "podman info = [$info], want [true|cgroupfs|netavark]"

# netavark has no nft binary in this image, so the drop-in pins the iptables
# firewall driver; without it every bridge network / published port dies at start.
grep -Eqr "firewall_driver.*iptables" /etc/containers/containers.conf.d/ || fail "firewall_driver=iptables drop-in missing (netavark would try nft)"

# The drop-in routes conmon through the wrapper that keeps its `oom` markers out
# of the directory a container was started from (conmon-wrapper.sh).
conmon_path=$(podman info --format "{{.Host.Conmon.Path}}" 2>/dev/null) || fail "podman info (conmon path) failed"
[ "$conmon_path" = /usr/local/libexec/powbox-conmon ] || fail "podman uses conmon [$conmon_path], want the /usr/local/libexec/powbox-conmon wrapper"

# Unqualified image names resolve against Docker Hub alone, as they do for Docker
# (the registries.conf drop-in). A second search registry would make every short
# name ambiguous, which fails without a terminal and prompts with one.
search=$(podman info --format "{{json .Registries.search}}" 2>/dev/null) || fail "podman info (search registries) failed"
[ "$search" = "[\"docker.io\"]" ] || fail "unqualified-search registries are $search, want [\"docker.io\"] (registries.conf drop-in missing or another registry added?)"

# The compose subcommand (the reason for the trixie/Podman-5 base bump; absent on
# Podman < 4.7) must exist, or "podman compose" / "docker compose" both break.
podman compose version >/dev/null 2>&1 || fail "podman compose subcommand missing (Podman < 4.7?)"

# The remaining checks start nested containers, which need /dev/net/tun. When it was
# not attached (the host could not expose it), skip just these — the engine wiring
# above is already validated — rather than fail on an environment limitation.
if [ "${SMOKE_HAVE_TUN:-false}" != true ]; then
	echo "Podman engine wiring OK (static checks). Skipping nested-run + published-port + short-name pull + restart + Compose exec-form health-check checks: /dev/net/tun was not attached on this host."
	exit 0
fi

# 2. Nested run on the default network. This alone proves the seccomp/apparmor
# profile (crun keyring + pivot_root), /dev/net/tun (slirp4netns/pasta), and the
# ping_group_range sysctl write (systempaths=unconfined) all work — if any were
# missing the run would not start. --quiet suppresses the image-pull progress
# (this throwaway container has an empty graphroot, so Alpine is pulled on first
# use) so it cannot pollute the output the exact-match grep below checks; a real
# run error still reaches stderr and is captured by 2>&1 for the failure message.
out=$(podman run --quiet --rm docker.io/library/alpine echo nested_ok 2>&1) || fail "podman run on the default network failed: $out"
printf "%s" "$out" | grep -qx nested_ok || fail "unexpected nested-run output: $out"

# 3. Bridge network + published port. A user-defined network is a netavark bridge;
# publishing a port on it exercises the iptables firewall driver and the
# route_localnet sysctl write that systempaths=unconfined unblocks — exactly the
# regressions the drop-in and compose flags exist to prevent. Both fail at container
# *start*, so a still-running container is the pass signal.
podman network create smoke-net >/dev/null || fail "podman network create failed"
cid=""
compose_dir=""
compose_proj=""
cleanup() {
	# Best-effort teardown: drop errexit for the whole trap so no failing teardown
	# command (e.g. the rm -rf tail) can abort it early and leak the rest.
	set +e
	[ -n "$cid" ] && podman rm -f "$cid" >/dev/null 2>&1
	podman network rm smoke-net >/dev/null 2>&1
	if [ -n "$compose_proj" ]; then
		[ -n "$compose_dir" ] && docker compose -f "$compose_dir/docker-compose.yml" -p "$compose_proj" down -v >/dev/null 2>&1
		for c in $(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" 2>/dev/null); do
			podman rm -f "$c" >/dev/null 2>&1
		done
		podman network rm "${compose_proj}_default" >/dev/null 2>&1
	fi
	[ -n "$compose_dir" ] && rm -rf "$compose_dir"
	return 0
}
trap cleanup EXIT
cid=$(podman run --quiet -d --network smoke-net -p 127.0.0.1:8099:8099 docker.io/library/alpine sleep 30) || fail "podman run -d -p on a bridge network failed (netavark firewall_driver / route_localnet regression?)"
sleep 2
podman ps --filter "id=$cid" --filter status=running -q | grep -q . || fail "published-port container did not stay running: $(podman logs "$cid" 2>&1 | tail -3)"

# A running conmon sits in the persist directory, not in the directory of the shell
# that started it, so an `oom` marker it writes cannot land in a checkout.
conmon_pid=$(podman inspect --format "{{.State.ConmonPid}}" "$cid") || fail "podman inspect (conmon pid) failed"
conmon_cwd=$(readlink "/proc/$conmon_pid/cwd") || fail "cannot read the cwd of conmon pid $conmon_pid"
case "$conmon_cwd" in
*/persist/"$cid") ;;
*) fail "conmon runs in [$conmon_cwd], want the container persist directory (conmon wrapper not applied?)" ;;
esac

# 4. Compose exec-form health check. An exec-form check that arrives as a shell command
# can never pass on an image without /bin/sh. Two things can turn it into one: the
# podman-compose version, and Podman itself for a check of a single word. The
# fixture has three services: "hc" (/bin/true) must reach healthy, the negative control
# "bad" (/bin/false) must be driven to unhealthy, and "distroless" repeats the
# exec-form check on an image that has no shell.
# Exercised through "docker compose" (the shim spelling agents use); it routes to
# "podman compose" -> the podman-compose provider, so both spellings share one path.
# See docs/rootless-podman.md "Compose health-check behavior" for the full contract.
compose_dir=$(mktemp -d) || fail "mktemp -d for the compose health-check fixture failed"
chmod 700 "$compose_dir"
compose_proj="smokehc$(od -An -N6 -tx1 /dev/urandom 2>/dev/null | tr -d " \n")"
[ "$compose_proj" = smokehc ] && compose_proj="smokehc$$"

# Pre-pull the shell-less image, so that a registry outage becomes a visible skip of
# that one service instead of failing the whole fixture. registry.k8s.io/pause is a
# tiny stock image whose /pause entrypoint keeps the container alive.
distroless_image="registry.k8s.io/pause:3.9"
distroless_ok=false
if podman pull -q "$distroless_image" >/dev/null 2>&1; then
	distroless_ok=true
else
	# SENTINEL (SKIP [DISTROLESS]): the outer script greps this to surface the
	# partial coverage in the umbrella banner; keep the marker text stable.
	echo "SKIP [DISTROLESS]: could not pull ${distroless_image} (registry unreachable) — the shell-less Compose health-check service is skipped; the alpine services still run."
fi

cat >"$compose_dir/docker-compose.yml" <<"SMOKE_COMPOSE_YAML"
services:
  hc:
    image: docker.io/library/alpine
    command: ["sleep", "120"]
    healthcheck:
      test: ["CMD", "/bin/true"]
      interval: 2s
      timeout: 2s
      retries: 3
      start_period: 1s
  bad:
    image: docker.io/library/alpine
    command: ["sleep", "120"]
    healthcheck:
      test: ["CMD", "/bin/false"]
      interval: 2s
      timeout: 2s
      retries: 3
      start_period: 1s
SMOKE_COMPOSE_YAML
# Append the shell-less service only when its image pulled. Quoted heredoc
# delimiter -> no expansion; the image is a literal kept in sync with $distroless_image
# above (the invariant test locks that they match).
if [ "$distroless_ok" = true ]; then
	cat >>"$compose_dir/docker-compose.yml" <<"SMOKE_COMPOSE_DISTROLESS"
  distroless:
    image: registry.k8s.io/pause:3.9
    healthcheck:
      test: ["CMD", "/pause"]
      interval: 2s
      timeout: 2s
      retries: 3
      start_period: 1s
SMOKE_COMPOSE_DISTROLESS
fi
up_out=$(docker compose -f "$compose_dir/docker-compose.yml" -p "$compose_proj" up -d 2>&1) || fail "docker compose up on the exec-form health-check fixture failed: $up_out"
hc_cid=$(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" --filter "label=com.docker.compose.service=hc" 2>/dev/null | head -n1)
[ -n "$hc_cid" ] || fail "compose service container not found for project $compose_proj (compose up did not create it)"
bad_cid=$(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" --filter "label=com.docker.compose.service=bad" 2>/dev/null | head -n1)
[ -n "$bad_cid" ] || fail "compose negative-control container not found for project $compose_proj (compose up did not create it)"

# 4a. The exec form must arrive on the container unchanged. This inspection, and not
# the health outcome, is what tells a preserved check from a shell-wrapped one: alpine
# has a shell, so a wrapped check still reaches healthy there, and /pause never exits,
# so the distroless service never becomes healthy either way.
assert_exec_form() { # $1=container $2=check binary
	_test=$(podman inspect --format "{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Test}}{{end}}" "$1") || fail "podman inspect (health check) failed for $1"
	[ "$_test" = "[\"CMD\",\"$2\"]" ] || fail "compose wired the exec-form health check [\"CMD\",\"$2\"] as ${_test:-nothing} — see docs/rootless-podman.md Compose health-check behavior"
}
assert_exec_form "$hc_cid" /bin/true
assert_exec_form "$bad_cid" /bin/false
if [ "$distroless_ok" = true ]; then
	dl_cid=$(podman ps -aq --filter "label=com.docker.compose.project=$compose_proj" --filter "label=com.docker.compose.service=distroless" 2>/dev/null | head -n1)
	[ -n "$dl_cid" ] || fail "distroless compose service container not found for project $compose_proj (compose up did not create it)"
	assert_exec_form "$dl_cid" /pause
fi

# 4b. Health-state propagation, with a negative control. There is no systemd in this
# container, so Podman never fires the periodic health-check timer and a service would
# stay at "starting" forever on its own, whether Compose or a plain "podman run
# --health-cmd" started it. The supported trigger is "podman healthcheck run", which
# executes the wired command once and propagates the result; drive_health does that in
# a bounded loop and echoes the final state. "bad" must reach unhealthy rather than
# merely not reach healthy: Podman gets there only after start_period and `retries`
# consecutive failures, so a check that never ran cannot pass as the control.
drive_health() { # $1=container $2=max-iterations; echoes final health, always rc 0
	_n=0
	_h=""
	while [ "$_n" -lt "$2" ]; do
		podman healthcheck run "$1" >/dev/null 2>&1 || true
		_h=$(podman inspect --format "{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}" "$1" 2>/dev/null || true)
		[ "$_h" = healthy ] && break
		_n=$((_n + 1))
		sleep 1
	done
	printf "%s" "${_h:-unknown}"
}
hc_health=$(drive_health "$hc_cid" 15)
[ "$hc_health" = healthy ] || fail "compose exec-form health check never reached healthy (last state: ${hc_health}); a service stuck at starting/unhealthy fails here — see docs/rootless-podman.md Compose health-check behavior"
# 8 iterations clears the 1s start_period AND the 3 retries with margin (observed:
# unhealthy by iteration 4). drive_health never breaks early for a never-succeeding
# check, so it runs the full count and returns the terminal state.
bad_health=$(drive_health "$bad_cid" 8)
[ "$bad_health" = unhealthy ] || fail "negative control did not become unhealthy after driven failures (last state: ${bad_health}); the check did not run, so the healthy result above proves nothing"
echo "Negative control OK: the never-succeeding /bin/false service was driven to unhealthy as expected (last state: ${bad_health})."

# 5. Unqualified image names, through all three spellings. The compose file of a
# project often names a public image without a registry, and it must resolve to
# Docker Hub as it would for Docker. The image is not in the containers-common
# alias list, so only the search registry can resolve it, and this throwaway
# graphroot starts empty, so nothing is pre-cached. The image is removed before the
# next spelling, because a pull of a short name that matches a local image skips the
# search registries.
short_image="traefik/whoami:v1.11.0"
short_ref="docker.io/traefik/whoami:v1.11.0"
printf "services:\n  short:\n    image: %s\n" "$short_image" >"$compose_dir/short-name.yml"
for spelling in podman docker compose; do
	case "$spelling" in
	podman) pull_out=$(podman pull -q "$short_image" 2>&1) || fail "podman pull $short_image failed: $pull_out" ;;
	docker) pull_out=$(docker pull -q "$short_image" 2>&1) || fail "docker pull $short_image (shim) failed: $pull_out" ;;
	compose) pull_out=$(docker compose -f "$compose_dir/short-name.yml" -p "${compose_proj}sn" pull 2>&1) || fail "docker compose pull $short_image failed: $pull_out" ;;
	esac
	podman image exists "$short_ref" || fail "$spelling did not resolve the short name $short_image to $short_ref: $pull_out"
	podman rmi -f "$short_ref" >/dev/null 2>&1 || fail "podman rmi $short_ref failed"
done

echo "Podman engine OK: rootless nested run, bridge published port, the compose subcommand, Compose exec-form health checks (wired unchanged, driven to healthy and unhealthy), and short-name pulls through podman, docker and docker compose all work."
' 2>&1 | tee "$probe_log"
rc=${PIPESTATUS[0]}
set -e

# Surface the distroless self-skip (image could not be pulled) in the umbrella banner
# via the parent-provided marker. This is the only condition the probe self-skips.
if [ -n "${POWBOX_SMOKE_SKIP_MARKER:-}" ] && grep -q "SKIP \[DISTROLESS\]" "$probe_log"; then
	printf '%s\n' "rootless Podman distroless Compose health check (shell-less image could not be pulled)" >"$POWBOX_SMOKE_SKIP_MARKER"
fi
rm -f "$probe_log"

if [ "$rc" -ne 0 ]; then
	echo "Podman smoke test FAILED (exit $rc). See container output above." >&2
	exit "$rc"
fi

# 6. A start with leftover runtime state. Podman's runtime state lives on the
# container's writable layer and so outlives a restart; entrypoint-core.sh clears
# it once per container start. This probe therefore boots the real
# entrypoint-core.sh rather than bypassing it, the way the launcher's image-store
# writer does (AGENT_CONFIG_DIR pointed at a throwaway path, no agent hook), with
# --init as compose.shared.yml sets it. The in-container phases live in
# scripts/smoke-test-podman-restart.bash, shared with the PowerShell mirror. The
# outer container is SIGKILLed between them, like a host crash, so nothing gets to
# shut Podman down cleanly. It starts nested containers, so it needs /dev/net/tun
# like the nested half above, and it pulls Alpine into its own empty graphroot.
#
# It gets a network of its own, as a Compose launch does, for the sake of DNS. On
# Docker's default bridge a container is handed the host's resolver address, and the
# firewall this probe boots blocks a private or tailnet one (Tailscale's
# 100.100.100.100). On a user-defined network it asks Docker's embedded resolver on
# loopback instead, which the firewall allows.
if [ "$have_tun" != true ]; then
	echo "Skipping the Podman restart probe: /dev/net/tun was not attached on this host."
	echo "Smoke test (podman) passed."
	exit 0
fi
restart_script_file="$(cd "$(dirname "$0")" && pwd)/smoke-test-podman-restart.bash"
restart_script="$(cat "$restart_script_file")"
[ -n "$restart_script" ] || {
	echo "Podman smoke test FAILED: $restart_script_file is empty or unreadable." >&2
	exit 1
}
restart_name="powbox-smoke-podman-restart-$$-${RANDOM}"
restart_args=()
for a in "${run_args[@]}"; do
	[ "$a" = --rm ] || restart_args+=("$a")
done
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup_restart() {
	docker rm -f "$restart_name" >/dev/null 2>&1 || true
	docker network rm "$restart_name" >/dev/null 2>&1 || true
}
trap cleanup_restart EXIT
restart_fail() {
	echo "Podman smoke test FAILED (restart probe): $*" >&2
	echo "--- logs of $restart_name ---" >&2
	docker logs "$restart_name" >&2 2>&1 || true
	exit 1
}
# Waits until the container has printed its ready line $1 times, one per start.
wait_ready() {
	local want="$1" n=0 logs count
	while [ "$n" -lt 120 ]; do
		logs="$(docker logs "$restart_name" 2>&1 || true)"
		count="$(grep -c '^powbox-smoke-ready$' <<<"$logs" || true)"
		[ "${count:-0}" -ge "$want" ] && return 0
		[ "$(docker inspect --format '{{.State.Running}}' "$restart_name" 2>/dev/null || true)" = true ] ||
			restart_fail "the container stopped before its entrypoint finished (start $want)"
		n=$((n + 1))
		sleep 1
	done
	restart_fail "the entrypoint did not finish within 120s (start $want)"
}

echo "Podman restart probe: booting entrypoint-core.sh in $restart_name."
docker network create "$restart_name" >/dev/null || {
	echo "Podman smoke test FAILED (restart probe): docker network create failed" >&2
	exit 1
}
docker run -d --init --name "$restart_name" --network "$restart_name" "${restart_args[@]}" \
	--entrypoint /usr/local/bin/entrypoint-core.sh \
	-e AGENT_CONFIG_DIR=/tmp/powbox-smoke-agent \
	-e AGENT_SETUP_HOOK= \
	-e POWBOX_PLUGIN_WAIT=0 \
	"$IMAGE" sh -c 'echo powbox-smoke-ready; exec sleep infinity' >/dev/null ||
	restart_fail "docker run of the restart container failed"
wait_ready 1
before_out="$(docker exec "$restart_name" bash -c "$restart_script" powbox-podman-restart before 2>&1)" ||
	restart_fail "phase before: $before_out"
start_before="$(sed -n 's/^START=//p' <<<"$before_out")"
[ -n "$start_before" ] || restart_fail "phase before printed no START= line: $before_out"
docker kill "$restart_name" >/dev/null || restart_fail "docker kill failed"
docker start "$restart_name" >/dev/null || restart_fail "docker start after the kill failed"
wait_ready 2
# The entrypoint announces a clear; without it the phase below could pass on a
# Podman that happened to tolerate the stale state, proving nothing about the reset.
restart_logs="$(docker logs "$restart_name" 2>&1 || true)"
[[ $restart_logs == *"Note: cleared the Podman runtime state"* ]] ||
	restart_fail "the restarted entrypoint did not report clearing stale Podman runtime state"
after_out="$(docker exec "$restart_name" bash -c "$restart_script" powbox-podman-restart after "$start_before" 2>&1)" ||
	restart_fail "phase after: $after_out"
printf '%s\n' "$after_out"
echo "Smoke test (podman) passed."
