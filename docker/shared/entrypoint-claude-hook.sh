#!/usr/bin/env bash
set -euo pipefail

AGENT_CONFIG_DIR="${AGENT_CONFIG_DIR:?AGENT_CONFIG_DIR must be set}"
# Directory holding this agent's image-baked seed assets (instruction template,
# statusline, skills, build epoch). Defaults to the legacy shared path so the
# hook still works if run standalone; the unified entrypoint points it at the
# per-agent subdirectory /home/node/.agent-container/<agent>.
AGENT_SEED_DIR="${AGENT_SEED_DIR:-/home/node/.agent-container}"

# Directory holding the detached bootstrap scripts the build-skew shim launches
# (seed-claude-plugins.sh, sync-codex-skills.sh). Production leaves it at the baked
# /usr/local/bin; overridable ONLY so scripts/test-claude-hook-skew.sh can point it
# at a stub dir and exercise the marker-gating without root-writable paths.
POWBOX_BOOT_BIN="${POWBOX_BOOT_BIN:-/usr/local/bin}"

# Seconds a seeding step waits for a peer container that holds its lock (see
# seed_lock). Each transaction is a handful of process spawns on small files, so an
# honest holder releases in milliseconds and 2s leaves two orders of magnitude of
# headroom — while this wait sits on the SYNCHRONOUS startup path, so it is also the
# most a peer frozen mid-transaction (`docker pause`, a stopped process) can add per
# step. Overridable so the suite need not sit out the default.
SEED_LOCK_WAIT="${POWBOX_SEED_LOCK_WAIT:-2}"
[[ "$SEED_LOCK_WAIT" =~ ^[0-9]+([.][0-9]+)?$ ]] || SEED_LOCK_WAIT=2

# seed_lock <lockfile> <what> — take <lockfile> on fd 9 for the rest of the calling
# step, whose subshell releases it on exit, whatever ends it. Non-zero ONLY when a
# peer still holds it after SEED_LOCK_WAIT, and the step then changes nothing this
# start: a peer is demonstrably mid-transaction, which is exactly when proceeding
# would race it, and the next start re-decides from whatever the holder left. A lock
# that is merely UNAVAILABLE — no flock binary, a lockfile that cannot be opened, a
# filesystem refusing flock(2) — proceeds unlocked instead, exactly as before the
# lock existed: no peer is known to be present, and skipping there would not defer
# <what> by one start but disable it for good on that image or volume.
seed_lock() {
	local rc=0
	command -v flock >/dev/null 2>&1 || return 0
	{ exec 9>>"$1"; } 2>/dev/null || return 0
	# -E gives the timeout its own status, so flock failing outright (ENOLCK, an
	# unknown option) reads as "unavailable" rather than as "held".
	flock -E 75 -w "$SEED_LOCK_WAIT" 9 2>/dev/null || rc=$?
	[ "$rc" -ne 0 ] || return 0
	exec 9>&-
	[ "$rc" -eq 75 ] || return 0
	echo "Note: another container held $1 for over ${SEED_LOCK_WAIT}s, so $2 left as found this start." >&2
	return 1
}

# Host config is intentionally not seeded; the container grows its own Claude ecosystem
# (plugins, settings, sessions, projects) independent of the host. Only the image-baked
# statusline, settings, instruction file and key bindings below are applied.
chmod 700 "$AGENT_CONFIG_DIR" 2>/dev/null || true

# Read once, above BOTH epoch-gated steps below (the statusline refresh and the
# instruction/settings render), because the statusline block now needs it and
# runs first. The two steps stay INDEPENDENT: each compares this value against
# its OWN recorded epoch (the statusline's sidecar marker vs. .instruction-epoch)
# and stamps only its own, so a statusline held back for being customized cannot
# hold back the instruction file, nor the reverse. They also compare it
# DIFFERENTLY on purpose: the statusline demands a strictly newer image (-gt)
# because it is a byte copy of a baked file, so the same epoch can only produce
# the same bytes; the instruction file accepts an equal epoch (-ge) because its
# render is an envsubst of launch-time variables that can differ between two
# starts on one image.
IMAGE_EPOCH=$(cat "$AGENT_SEED_DIR/build-epoch" 2>/dev/null || echo 0)
[[ "$IMAGE_EPOCH" =~ ^[0-9]+$ ]] || IMAGE_EPOCH=0

# --- Statusline seeding -------------------------------------------------------
# The baked statusline is deliberately opinionated and users are expected to edit
# it, so a newer image may replace only a copy powbox can PROVE is still its own.
# A running container holds no copy of the previous image's file, so that proof
# has to be a digest recorded at seed time: the sidecar marker carries the sha256
# of exactly what was written. A file that no longer matches is the user's, and a
# file with no marker at all — every volume predating this mechanism — cannot be
# proven either way and is likewise left alone; it adopts the mechanism the first
# time the file is deleted and re-seeded.
#
# TWO INVARIANTS BELOW HOLD BY CONSTRUCTION, because auditing this block command
# by command kept missing cases and each miss was a silent, permanent one:
#
#   A. EVERY PUBLISH IS ATOMIC. Nothing here writes a live path in place: each
#      write goes to a mktemp sibling in the same directory and is renamed or
#      hard-linked onto the target. So a reader — including another powbox
#      container, since the claude-config volume is SHARED by all of them — sees
#      a whole file, never a truncated middle (and, only while a statusline
#      refresh holds the old copy aside, no file at all; see statusline_publish),
#      and any failure leaves the original as it was, which is what makes the
#      "left as found" note true. In-place `cp`/`>` opens the destination with O_TRUNC, so
#      a failure AFTER that open (ENOSPC, EIO) left a corrupt statusline behind
#      while the marker still swore to the old digest — permanently reclassifying
#      an untouched file as a user customization — and let a peer container read
#      a half-written marker.
#   B. NO FAILURE CAN END STARTUP. The whole decision lives in
#      statusline_seed_step, invoked below as `(statusline_seed_step) || true`.
#      Both halves are load-bearing. The `|| true` discards the step's own exit
#      status, and bash suspends `set -e` for every command inside a function
#      run as part of an AND-OR list, so no failing command in here aborts the
#      hook part-way. The SUBSHELL covers what no status can: a fatal shell
#      error — a `set -u` read of an unset variable, a `local` outside a
#      function, an assignment to a readonly name — kills the shell it runs in
#      outright, straight through an AND-OR list, and the parentheses are what
#      make that shell a CHILD. So invariant B holds by construction rather than
#      by every future edit remembering it. This hook runs under
#      `set -euo pipefail` (line 2) and entrypoint-core.sh invokes it UNGUARDED,
#      so anything escaping this block ends container startup — no instruction
#      file, no settings.json, no CMD — over a cosmetic asset. The fork costs
#      nothing but itself, because the step's entire product is on disk: no
#      variable it sets is read below (IMAGE_EPOCH is, but it is assigned above,
#      and the step only reads it). Out of reach of both halves: a
#      PARSE error in this file, which bash rejects before the step ever runs;
#      the guard for that is `bash -n` and the linter, not this structure.
#
# Every failure therefore resolves the same way: keep what is on disk, carry on.
STATUSLINE_SRC="$AGENT_SEED_DIR/statusline-command.sh"
STATUSLINE_DST="$AGENT_CONFIG_DIR/statusline-command.sh"
# Sidecar name mirrors seed_workflow_marker_path() in seed-skills.sh: a lone file
# has no "inside" to hold its marker, so it gets a hidden sibling.
STATUSLINE_MARKER="$AGENT_CONFIG_DIR/.statusline-command.sh.powbox-seeded"
# The statusline is powbox's OWN asset, so its `source=` names this repo rather
# than one of seed-skills.sh's Roubtec/agent-skills roots (see
# docs/skills-refresh-and-provenance.md D8 on per-call-site source roots).
STATUSLINE_SOURCE="Roubtec/powbox#docker/claude/agent-container/statusline-command.sh"
# Serializes statusline_seed_step's whole read/decide/publish/mark transaction
# across containers (task 002h): the file and its sidecar are two renames, so two
# containers refreshing from different newer images could otherwise interleave
# them and leave one's bytes under the other's `sha256=`, which reads as a user
# customization for good. It lives ON the shared volume, named after
# seed-claude-plugins.sh's .powbox-plugin-bootstrap.lock, so every container locks
# the same inode.
STATUSLINE_LOCK="$AGENT_CONFIG_DIR/.powbox-statusline.lock"

# Prints the file's sha256, or nothing when it cannot be computed (unreadable
# file, or an image without coreutils' sha256sum). Every call site is a bare
# command substitution, so "cannot compute" has to arrive as an empty value.
# The `|| true` sits on the PIPELINE rather than on sha256sum because `pipefail`
# is what would otherwise carry the left-hand failure out; invariant B already
# contains any status, but these helpers keep their own guard so they stay safe
# to call from anywhere in this hook, not only from inside the step.
statusline_digest() {
	sha256sum "$1" 2>/dev/null | cut -d' ' -f1 || true
}

# Prints one key's value from a key=value marker, or nothing when the marker
# cannot be read. Marker readers MUST parse by key, never by line number or
# count — the `.powbox-seeded` contract in docs/skills-refresh-and-provenance.md
# D8, which this marker joins. Self-guarded for the reason given above.
statusline_marker_value() {
	sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n1 || true
}

# seed_link <tmp> <dst> — install <tmp> at <dst> only while nothing is
# there. link(2) fails with EEXIST rather than replacing, so "absent" and
# "installed" are one step with no gap between them for a writer to fall into.
# 0 = installed; 2 = <dst> exists and is kept; 1 = could not link at all. -T
# keeps a directory (or a link to one) at <dst> from receiving the link inside
# it; -P links a symlink at <tmp> itself, never its target.
seed_link() {
	ln -PT "$1" "$2" 2>/dev/null && return 0
	{ [ -e "$2" ] || [ -L "$2" ]; } && return 2
	return 1
}

# statusline_restore <aside> <dst> — put a destination statusline_publish took
# aside back, without clobbering whatever a writer has put at <dst> since. The
# rename fallback is for a volume refusing hard links, and is no-clobber too:
# `mv -n` asks for renameat2(RENAME_NOREPLACE), atomic where the filesystem has
# it and coreutils' own check-then-rename where it does not. Whether it moved is
# read back from <aside> rather than from its status, because the status of a
# skip differs between coreutils releases. Whatever stays at <aside> is announced
# on the spot, unthrottled, because it then holds bytes nothing else does and
# this state arises once.
statusline_restore() {
	local rc=0
	seed_link "$1" "$2" || rc=$?
	if [ "$rc" -eq 0 ]; then
		rm -f "$1" 2>/dev/null
		return 0
	fi
	if [ "$rc" -eq 2 ]; then
		echo "Note: $2 was rewritten while powbox was replacing it; the newer copy stays there and the one before it was saved as $1." >&2
		return 0
	fi
	mv -nT "$1" "$2" 2>/dev/null || true
	if [ -e "$1" ] || [ -L "$1" ]; then
		echo "Note: could not put $2 back after taking it aside; it was saved as $1." >&2
	fi
	return 0
}

# statusline_publish <src> <dst> [<want>] — invariant A for a file copy: land
# <src>'s bytes at <dst>, or leave <dst> holding whatever is there by the time
# the publish acts. 0 = published; 1 = not written, <dst> as found; 2 = a writer
# got to <dst> first and its copy was kept.
#   Without <want> (a fresh seed), <dst> is only ever CREATED: seed_link
#   installs nothing over a file that appeared after the caller's existence test.
#   With <want> (a refresh), <dst> is replaced only while it still holds the
#   bytes the caller proved are powbox's. rename(2) has no compare-and-swap form,
#   so this is task 002i's NARROWING option, not recovery: it shrinks the gap and
#   cannot close it. It narrows further than a re-check before the rename would,
#   by judging a copy already out of the path: the destination is TAKEN first —
#   renamed aside, after which no write that replaces or recreates the path can
#   reach the inode being judged — then digested, and either put back (it
#   changed since the proof) or followed by a no-clobber link of the new copy (so
#   a writer recreating the path after the take keeps its file). The aside name
#   is how the copy is judged, not a backup: one that matched is powbox's own
#   previous seed and is removed. Keeping it, which would be recovery, would
#   leave a file on the volume after every refresh to cover only the residual
#   stated in seed_statusline, and rotating it per refresh would risk replacing
#   a copy that did hold someone's bytes. A copy stays aside only where it holds
#   bytes nothing else does (see statusline_restore).
# BOUNDED, both deliberate: a publish creates a NEW inode, so mode comes from
# <src> when the best-effort chmod below succeeds and stays mktemp's 0600 when it
# does not, while ownership, ACLs and xattrs are the temp's rather than the old
# file's preserved ones as `cp` would leave them — sound only because this is a
# single-uid volume and nothing in the image sets ACLs, xattrs or SELinux labels.
# And a kill before the temp is linked leaves an unreaped
# `statusline-command.sh.XXXXXX` sibling; only the failure paths clean up.
statusline_publish() {
	local src="$1" dst="$2" want="${3:-}" tmp aside="" rc=0
	tmp="$(mktemp "$dst.XXXXXX" 2>/dev/null || true)"
	[ -n "$tmp" ] || return 1
	if ! cp "$src" "$tmp" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null
		return 1
	fi
	# mktemp creates 0600, so the source's mode has to be copied across or the
	# publish would quietly drop the statusline's executable bit — a cosmetic
	# loss only, since statusline-settings.json runs the file as `sh <path>`.
	# Best-effort for exactly that reason: content is worth publishing even where
	# chmod cannot follow.
	chmod --reference="$src" "$tmp" 2>/dev/null || true
	if [ -n "$want" ]; then
		aside="$(mktemp "$dst.powbox-replaced.XXXXXX" 2>/dev/null || true)"
		if [ -z "$aside" ] || ! mv -T "$dst" "$aside" 2>/dev/null; then
			rm -f "$tmp" ${aside:+"$aside"} 2>/dev/null
			return 1
		fi
		if [ "$(statusline_digest "$aside")" != "$want" ]; then
			rm -f "$tmp" 2>/dev/null
			statusline_restore "$aside" "$dst"
			return 2
		fi
	fi
	seed_link "$tmp" "$dst" || rc=$?
	rm -f "$tmp" 2>/dev/null
	if [ -n "$aside" ]; then
		if [ "$rc" -eq 1 ]; then
			statusline_restore "$aside" "$dst"
		else
			rm -f "$aside" 2>/dev/null
		fi
	fi
	return "$rc"
}

# statusline_write_marker <body> — invariant A for the sidecar. <body> must
# already carry its trailing newline; the marker is published whole or not at
# all, so a peer container reading it mid-rewrite can never see a marker that
# has lost `epoch=`/`sha256=`. Here `-T` is load-bearing for the STATUS: a plain
# `mv` onto a marker path that is a DIRECTORY moves the temp INSIDE it and exits
# 0, so this reported a marker published nowhere, and left a stray file behind.
statusline_write_marker() {
	local tmp rc=1
	tmp="$(mktemp "$STATUSLINE_MARKER.XXXXXX" 2>/dev/null || true)"
	[ -n "$tmp" ] || return 1
	if printf '%s' "$1" >"$tmp" 2>/dev/null; then
		mv -T "$tmp" "$STATUSLINE_MARKER" 2>/dev/null && rc=0
	fi
	[ "$rc" -eq 0 ] || rm -f "$tmp" 2>/dev/null
	return "$rc"
}

# statusline_note_once <message> — one non-fatal line on stderr, at most once
# per image. `notified_epoch=` records the newest image this statusline has
# already spoken about, for ANY reason (a customized file, a destination that
# could not be written): both of those branches stay true on every later start,
# since nothing publishes and `epoch=` never advances, so an unthrottled note
# nags once per start. Separate key, so `epoch=` keeps meaning "the build that
# placed this file"; a successful refresh rewrites the marker without it, and
# the next image is announced afresh. No marker means nowhere to record the
# note, so it repeats.
statusline_note_once() {
	local told kept body rc=0
	if [ -f "$STATUSLINE_MARKER" ]; then
		told="$(statusline_marker_value "$STATUSLINE_MARKER" notified_epoch)"
		[[ "$told" =~ ^[0-9]+$ ]] || told=0
		[ "$IMAGE_EPOCH" -gt "$told" ] || return 0
	fi
	echo "$1" >&2
	kept="$(grep -v '^notified_epoch=' "$STATUSLINE_MARKER" 2>/dev/null)" || rc=$?
	# grep's status is checked, never masked, and ONLY 0 may publish. 1 = no line
	# survived, which for a marker that carried `epoch=`/`sha256=` moments ago
	# can only mean a peer container on the shared volume rewrote it underneath
	# us; >=2 = it could not be read at all (or there is none). Publishing on
	# either would leave a marker holding only `notified_epoch=`, erasing
	# `epoch=`/`sha256=` and unmarking the file for good — the exact outcome this
	# rewrite exists to avoid. Abandon; the worst case is one more note.
	if [ "$rc" -eq 0 ]; then
		printf -v body '%s\nnotified_epoch=%s\n' "$kept" "$IMAGE_EPOCH"
		statusline_write_marker "$body"
	fi
	return 0
}

# seed_statusline [<want>] — publish the baked statusline and mark it. <want> is
# the digest the caller proved the destination holds; empty for a fresh seed.
seed_statusline() {
	local want="${1:-}" digest commit body rc=0
	# A rename does NOT need write permission on the file it replaces, so the
	# atomic publish would happily overwrite a statusline the user made
	# read-only. That is a deliberate "leave this alone" signal the contract
	# predating invariant A honoured, so it is checked explicitly rather than
	# left to the copy's own failure. Either way the destination keeps what it
	# holds and startup continues; one non-fatal line says so, because silence
	# here is indistinguishable from a successful refresh — throttled per image,
	# since this branch stays true on every later start.
	if [ -e "$STATUSLINE_DST" ] && [ ! -w "$STATUSLINE_DST" ]; then
		rc=1
	else
		statusline_publish "$STATUSLINE_SRC" "$STATUSLINE_DST" "$want" || rc=$?
	fi
	# A destination that changes between the caller's decision and the publish
	# (task 002i). The fresh seed's no-clobber link CLOSES that gap: a file that
	# appears first is kept, whoever wrote it. The refresh's take-then-verify
	# NARROWS it without closing it, because a writer can change the file through
	# a descriptor it opened before the take: its bytes then land in the inode
	# held aside, and are lost — silently, the marker certifying the new copy —
	# if they arrive after that inode is digested and before it is removed. A
	# writer that replaces or recreates the path is caught on either side of the
	# take. Taking also leaves the path briefly ABSENT, so a statusline render in
	# that window shows nothing once, and a kill there leaves the old copy under
	# `statusline-command.sh.powbox-replaced.XXXXXX` and no file at the path, which
	# the next start then seeds afresh: unannounced, but recoverable. Both forms
	# need hard links, which every local Docker/Podman volume provides; on a
	# volume refusing them every publish reports "could not write" and a taken
	# copy goes back by a no-clobber rename (see statusline_restore).
	if [ "$rc" -eq 2 ]; then
		statusline_note_once "Note: $STATUSLINE_DST was written by something else while powbox was updating it, so that copy was kept."
		return 0
	fi
	if [ "$rc" -ne 0 ]; then
		statusline_note_once "Note: could not write $STATUSLINE_DST; left as found."
		return 0
	fi
	# Digest the SOURCE, not the destination just written: the publish lands
	# <src>'s bytes verbatim, so the two are equal by construction, while
	# re-reading the live file would let a concurrent write in that window be
	# recorded as powbox's own and licence a later overwrite of the user's bytes.
	digest="$(statusline_digest "$STATUSLINE_SRC")"
	# Without a digest there is no provable identity, so publish no marker — and
	# drop any marker already there, whose `sha256=` now names bytes that have
	# just been replaced. A stale marker is worse than none: it reads as "the
	# user edited this" and nags about a file powbox itself wrote, where an
	# unmarked file is merely never refreshed. Only reachable on an image missing
	# coreutils' sha256sum.
	if [ -z "$digest" ]; then
		rm -f "$STATUSLINE_MARKER" 2>/dev/null
		return 0
	fi
	commit="$(cat "$AGENT_SEED_DIR/build-commit" 2>/dev/null || echo unknown)"
	[ -n "$commit" ] || commit=unknown
	printf -v body 'epoch=%s\ncommit=%s\nsha256=%s\nsource=%s\n' \
		"$IMAGE_EPOCH" "$commit" "$digest" "$STATUSLINE_SOURCE"
	# Same reasoning as above for a marker that cannot be published at all: leave
	# no proof rather than a false one. BOUNDED: an interruption between the
	# publish above and this rewrite leaves the new bytes under the old marker,
	# and the next start then reads powbox's own copy as customized — one note
	# per image, never refreshed — until the file is deleted. Dropping the marker
	# FIRST would make that window leave the honest unmarked state, but would
	# also unmark the file on every ORDINARY publish failure (read-only file,
	# ENOSPC), losing the refresh path and the throttle for good. The order stays.
	# The same misclassification between CONTAINERS — peers from different newer
	# images interleaving the two renames — is what STATUSLINE_LOCK serializes,
	# and it binds only publishers that hold it. It remains reachable against a
	# peer running a pre-lock hook (the rollout window: the rebuild that ships
	# the lock races images that take none), and on a start whose lock was
	# unavailable, which proceeds unlocked by design (see seed_lock). Same
	# self-announcing, delete-to-recover outcome as above.
	if ! statusline_write_marker "$body"; then
		rm -f "$STATUSLINE_MARKER" 2>/dev/null
	fi
}

# statusline_seed_step — the entire statusline decision. See invariant B: this
# is called as `(statusline_seed_step) || true` and MUST stay called that way,
# parentheses included — they are what contain a fatal shell error.
statusline_seed_step() {
	local epoch want have
	[ -f "$STATUSLINE_SRC" ] || return 0
	seed_lock "$STATUSLINE_LOCK" "$STATUSLINE_DST was" || return 0
	if [ ! -e "$STATUSLINE_DST" ] && [ ! -L "$STATUSLINE_DST" ]; then
		seed_statusline
		return 0
	fi
	# `-f` RESOLVES symlinks: a marked symlink to a regular file counts as regular
	# here, and a refresh then REPLACES the link with a real file rather than
	# writing through it as the `cp` this grew out of did. Deliberate — a rename
	# cannot be redirected into an arbitrary path — and stated in the README for
	# anyone linking this into a dotfiles checkout. The shapes that DO fall
	# through untouched: a directory, a FIFO or socket, a dangling symlink, and
	# any unmarked file (the pre-marker upgrade path). `-e || -L` rather than `-f`
	# on the seed branch above so those are never resolved through or copied INTO.
	[ -f "$STATUSLINE_DST" ] && [ -f "$STATUSLINE_MARKER" ] || return 0
	epoch="$(statusline_marker_value "$STATUSLINE_MARKER" epoch)"
	[[ "$epoch" =~ ^[0-9]+$ ]] || epoch=0
	[ "$IMAGE_EPOCH" -gt "$epoch" ] || return 0
	want="$(statusline_marker_value "$STATUSLINE_MARKER" sha256)"
	have="$(statusline_digest "$STATUSLINE_DST")"
	if [ -z "$want" ] || [ -z "$have" ]; then
		# No proof either way: a marker carrying no `sha256=` key, or a digest
		# that could not be computed. Answer as for an unmarked file — keep it,
		# say nothing. A note here would assert a difference powbox has not
		# established, and offer a deletion that could destroy an untouched file.
		return 0
	fi
	# The publish re-verifies the copy it takes rather than trusting this digest
	# (see statusline_publish): a writer can change the file after it, and an
	# editor in a peer container on this SHARED volume takes no lock, so
	# STATUSLINE_LOCK cannot keep it out.
	if [ "$have" = "$want" ]; then
		seed_statusline "$want"
		return 0
	fi
	# The user made it theirs. Say so once per image, not once per start; the
	# throttle and its `notified_epoch=` bookkeeping live in statusline_note_once.
	statusline_note_once "Note: this image ships a newer statusline, but $STATUSLINE_DST differs from the copy powbox seeded, so it was kept. Delete it to take the new one."
	return 0
}

(statusline_seed_step) || true

# --- Instruction file and settings.json ----------------------------------------
# One transaction under one lock (task 002j): the epoch check, the settings merge,
# the instruction render and the epoch stamp. settings.json is why the lock
# exists. It holds the user's own keys, and two starts merging it at once used to
# leave it empty or garbled for every container. The instruction file and
# .instruction-epoch hold nothing of the user's and are rewritten by the next start
# anyway; they share the lock because it costs them nothing and lets the epoch check
# mean what it says when an older image starts beside a newer one. The file is still
# written in place, so a reader can catch it half-written, and an unlocked start can
# garble it until the next one.
#
# A held lock defers this step (see seed_lock), although a missing merge is not
# cosmetic the way a stale statusline is: the holder is doing this same work, the
# step runs again on every start, and nobody ever sees a half-written settings.json.
# The lock is separate from STATUSLINE_LOCK so that neither step can hold up the
# other.
SETTINGS_FILE="$AGENT_CONFIG_DIR/settings.json"
SETTINGS_LOCK="$AGENT_CONFIG_DIR/.powbox-settings.lock"
# The statusLine key wins over the user's value: the image re-asserts it each start.
SETTINGS_OVERLAY="$AGENT_SEED_DIR/statusline-settings.json"
# The opposite precedence: these fill only the keys the user has not set, because a
# workflow preference such as respondToBashCommands must stay user-owned once set.
SETTINGS_DEFAULTS="$AGENT_SEED_DIR/settings-defaults.json"

# settings_is_object <file> — whether <file> holds exactly one JSON object: two
# concatenated ones parse too, and are garbled. A status of 126 or more says nothing
# about the file, only that jq is missing or was killed.
settings_is_object() {
	jq -en '[inputs] | length == 1 and (.[0] | type == "object")' "$1" >/dev/null 2>&1
}

# settings_merge <seen> <new> — one read-merge-replace of SETTINGS_FILE, using the
# two caller-made temporaries. 0 = holds the merge; 1 = could not, left as found; 2 =
# the file changed since it was read, left as found; 3 = replaced a file that held
# text but no settings object, and <seen> is now the only copy of that text.
settings_merge() {
	local seen="$1" new="$2" had=no broken=no rc=0
	local -a layers=()
	[ ! -f "$SETTINGS_DEFAULTS" ] || layers+=("$SETTINGS_DEFAULTS")
	if [ -e "$SETTINGS_FILE" ] || [ -L "$SETTINGS_FILE" ]; then
		# A directory, a dangling link or an unreadable file is not a broken
		# settings file; nothing here can tell what it was meant to be.
		[ -f "$SETTINGS_FILE" ] && cp "$SETTINGS_FILE" "$seen" 2>/dev/null || return 1
		had=yes
		settings_is_object "$seen" || rc=$?
		if [ "$rc" -eq 0 ]; then
			layers+=("$seen")
		elif [ "$rc" -ge 126 ]; then
			return 1
		elif [ -s "$seen" ]; then
			broken=yes
		fi
	fi
	[ ! -f "$SETTINGS_OVERLAY" ] || layers+=("$SETTINGS_OVERLAY")
	jq -s 'reduce .[] as $layer ({}; . * $layer)' "${layers[@]}" >"$new" 2>/dev/null || return 1
	# RESIDUAL GAP. The lock binds only the hooks that take it. Claude Code in a
	# running container, an editor, and a container from an image older than the lock
	# all write this file without it. Where there was no file, seed_link creates one
	# without replacing any that has appeared, which leaves no gap, and `mv -n` stands
	# in on a volume refusing hard links (see statusline_restore for how far it can be
	# trusted). Where there was one, the comparison catches a write made since the read
	# above, but one landing between it and the rename is lost, because rename(2) cannot
	# compare. A merge that changes nothing, as on most starts, skips the rename.
	# The other direction is not covered at all: such a writer can put back a copy it
	# read before this rename, and drop what the merge added until the next start. The
	# file is deliberately not taken out of the path first, as statusline_publish does:
	# a running Claude that found no settings.json could write a new one holding only
	# its own change.
	if [ "$had" = yes ]; then
		cmp -s "$seen" "$SETTINGS_FILE" || return 2
		! cmp -s "$seen" "$new" || return 0
	else
		rc=0
		seed_link "$new" "$SETTINGS_FILE" || rc=$?
		[ "$rc" -eq 1 ] || return "$rc"
		mv -nT "$new" "$SETTINGS_FILE" 2>/dev/null || true
		[ -e "$new" ] || return 0
		{ [ -e "$SETTINGS_FILE" ] || [ -L "$SETTINGS_FILE" ]; } && return 2
		return 1
	fi
	mv -T "$new" "$SETTINGS_FILE" 2>/dev/null || return 1
	[ "$broken" = no ] || return 3
}

# settings_seed — merge, starting over when an unlocked writer got in between. The
# temporaries have unique names in the destination's directory, so no peer shares
# them and the final rename is atomic; mktemp's 0600 is the mode the file keeps.
settings_seed() {
	local seen new="" rc=1
	[ -f "$SETTINGS_OVERLAY" ] || [ -f "$SETTINGS_DEFAULTS" ] || return 0
	seen="$(mktemp "$SETTINGS_FILE.powbox-replaced.XXXXXX" 2>/dev/null || true)"
	[ -z "$seen" ] || new="$(mktemp "$SETTINGS_FILE.XXXXXX" 2>/dev/null || true)"
	if [ -n "$new" ]; then
		for _ in 1 2 3; do
			rc=0
			settings_merge "$seen" "$new" || rc=$?
			[ "$rc" -eq 2 ] || break
		done
	fi
	rm -f ${new:+"$new"} 2>/dev/null
	if [ "$rc" -eq 3 ]; then
		echo "Warning: $SETTINGS_FILE did not hold valid settings, so it was replaced with the image's defaults; its old text was saved as $seen." >&2
		return 0
	fi
	rm -f ${seen:+"$seen"} 2>/dev/null
	[ "$rc" -eq 0 ] || echo "Warning: could not merge the image's settings into $SETTINGS_FILE; left as found." >&2
	return 0
}

instructions_settings_step() {
	local tmpl="$AGENT_SEED_DIR/agent.md.tmpl" epoch
	[ -f "$tmpl" ] || return 0
	seed_lock "$SETTINGS_LOCK" "the instruction file and $SETTINGS_FILE were" || return 0
	epoch=$(cat "$AGENT_CONFIG_DIR/.instruction-epoch" 2>/dev/null || echo 0)
	[[ "$epoch" =~ ^[0-9]+$ ]] || epoch=0
	if [ "$IMAGE_EPOCH" -lt "$epoch" ]; then
		# An older image leaves a newer one's work alone, except for a broken
		# settings.json: that would stay broken for as long as only older images start.
		[ ! -f "$SETTINGS_FILE" ] || settings_is_object "$SETTINGS_FILE" || settings_seed
		return 0
	fi
	settings_seed
	# envsubst needs literal ${VAR} names, not shell-expanded values
	# shellcheck disable=SC2016
	envsubst '${AGENT_NAME} ${AGENT_AUTONOMY_FLAG} ${AGENT_CONFIG_DIR} ${AGENT_PEERS}' \
		<"$tmpl" >"$AGENT_CONFIG_DIR/${AGENT_INSTRUCTION_FILE:?}" || {
		echo "Warning: could not write $AGENT_CONFIG_DIR/$AGENT_INSTRUCTION_FILE." >&2
		return 0
	}
	echo "$IMAGE_EPOCH" >"$AGENT_CONFIG_DIR/.instruction-epoch"
}

# The same call form as the statusline step, for the reasons invariant B gives: no
# failure in here may end container startup.
(instructions_settings_step) || true

# --- Key bindings --------------------------------------------------------------
# Ctrl+Enter makes a new line. In a terminal that reports modified keys it would
# otherwise trigger Claude Code's "send now". Where the terminal sends a line feed it
# is a new line already, and where it sends a plain Enter no binding can tell the two
# apart.
#
# Seeded only where nothing exists, and the user's from then on: `bindings` is an
# array, which a jq deep merge would replace wholesale, so an existing file is never
# merged into. That makes it independent of the image epoch, so it is a step of its
# own: an older image on a volume a newer one stamped still seeds a missing file. It
# needs no lock either, because seed_link never replaces a file that appeared first.
keybindings_step() {
	local src="$AGENT_SEED_DIR/keybindings-defaults.json"
	local dst="$AGENT_CONFIG_DIR/keybindings.json"
	local tmp rc=1
	[ -f "$src" ] || return 0
	# -L as well: a dangling symlink is someone's choice, not an absence.
	if [ -e "$dst" ] || [ -L "$dst" ]; then
		return 0
	fi
	tmp="$(mktemp "$dst.XXXXXX" 2>/dev/null || true)"
	if [ -n "$tmp" ] && cp "$src" "$tmp" 2>/dev/null; then
		chmod 644 "$tmp" 2>/dev/null || true
		rc=0
		seed_link "$tmp" "$dst" || rc=$?
	fi
	rm -f ${tmp:+"$tmp"} 2>/dev/null
	# 2 is a file that appeared meanwhile, which is kept.
	[ "$rc" -ne 1 ] || echo "Warning: could not seed $dst; Claude keeps its built-in key bindings." >&2
	return 0
}

(keybindings_step) || true

# No baked Claude skills or workflows are seeded here anymore: powbox forfeited its
# Claude skills (enable-worktrees, session-learnings) and the wf-* dynamic workflows
# to Roubtec/agent-skills, so every Claude skill and workflow now arrives through the
# dev-skills@roubtec plugin channel (namespaced, e.g. /dev-skills:session-learnings,
# /dev-skills:wf-address-tasks; see seed-claude-plugins.sh below). Previously-seeded
# copies on the volume (marked .powbox-seeded, in-folder for skills / sidecar for
# workflows) are classified as orphans and retired by `agent-update-skills --prune` —
# the updater's orphan sweep runs even though the baked source dirs are gone.

# The dev-skills@roubtec plugin (every Claude skill and wf-* workflow; task 015b
# stopped baking the shared skills and the forfeit moved the rest) is
# deliberately NOT converged here on current images.
# entrypoint-core.sh does it for EVERY launch — after init-firewall.sh (network
# ordering) and fully DETACHED, because the claude CLI hangs (SIGTERM-immune)
# when invoked with the container TTY as stdin, so no `claude plugin …` call may
# ever run on the entrypoint's critical path (see seed-claude-plugins.sh for the
# full rationale). A core that owns a bootstrap announces it by exporting the
# matching handshake before invoking this hook.
#
# BUILD-SKEW SHIM. entrypoint-core.sh is baked into the BASE image; this hook is
# baked into the AGENT layer. The common `cc --build` path rebuilds only the agent
# layer over an existing base, so this hook can run under an OLDER core that failed
# to perform one — OR BOTH — of two independent detached convergence duties this
# hook must then cover for primary Claude:
#   1. the dev-skills@roubtec plugin bootstrap, and
#   2. the Codex shared-skill sync (task 021).
# Each duty has its OWN handshake marker from a core that owns it —
# POWBOX_PLUGIN_BOOTSTRAP=core and POWBOX_CODEX_SYNC_BOOTSTRAP=core — and is gated
# INDEPENDENTLY on its marker being absent. Separate markers are ESSENTIAL: the
# current-main base core already sets the PLUGIN marker (it runs
# seed-claude-plugins.sh) but does NOT chain the Codex sync (that landed with task
# 021), so a single reused marker would make an agent-only rebuild over that base
# read "core owns it" and skip the sync entirely — silently stopping Codex
# convergence for the common `cc --build` / agent-version-bump case. With split
# markers: a NEW core sets both, so this hook skips both (no double-run); the
# CURRENT base sets only the plugin marker, so this hook still runs the sync; an
# ANCIENT base sets neither, so this hook runs both (plugin first, so the sync then
# reads the just-refreshed clone).
#
# Ordering holds — as primary Claude's setup hook we are invoked BY core AFTER
# init-firewall.sh. (Non-primary Claude's hook run happens pre-firewall from
# entrypoint-agent.sh, but there PRIMARY_AGENT != claude, so the gate below skips
# it and the old core still converges non-primary Claude itself, post-firewall.)
# The writer guard is defense-in-depth: the launcher clears AGENT_SETUP_HOOK for
# that role, so this hook should never run there at all. No done-marker/bounded
# wait here: the old core has no waiter, so a refresh simply lands next session —
# the shim restores convergence, not the same-session wait. Harmless if ever run
# redundantly or standalone: both scripts are detached, bounded, flock-serialized,
# idempotent, and self-defend their stdin against a TTY.
#
# RESIDUAL GAP (Codex-PRIMARY, agent-only rebuild over the current base): this hook
# only fires for PRIMARY_AGENT=claude. On a Codex-primary launch it runs pre-firewall
# as non-primary Claude's seeding (PRIMARY_AGENT != claude), so the sync-fallback is
# skipped — and the old base core does not chain the sync either — so the Codex sync
# runs nowhere until a full base rebuild picks up the new core (which chains it for
# every launch, primary-agnostic). This mirrors the plugin's own non-primary handling
# and is bounded by the same best-effort contract: it self-heals on the next base
# rebuild or any Claude-primary start on this base. It is not cleanly closable from the
# Claude hook (wrong PRIMARY_AGENT, wrong firewall phase), so it is documented here
# rather than papered over.
_do_plugin_bootstrap=false
if [ "${POWBOX_PLUGIN_BOOTSTRAP:-}" != core ]; then
	_do_plugin_bootstrap=true
fi
_do_codex_sync=false
if [ "${POWBOX_CODEX_SYNC_BOOTSTRAP:-}" != core ] && [ -x "$POWBOX_BOOT_BIN/sync-codex-skills.sh" ]; then
	_do_codex_sync=true
fi
if { [ "$_do_plugin_bootstrap" = true ] || [ "$_do_codex_sync" = true ]; } &&
	[ "${PRIMARY_AGENT:-claude}" = claude ] &&
	[ "${POWBOX_IMAGE_STORE_ROLE:-}" != "writer" ] &&
	command -v claude >/dev/null 2>&1 && [ -x "$POWBOX_BOOT_BIN/seed-claude-plugins.sh" ]; then
	# For primary Claude, AGENT_CONFIG_DIR IS Claude's config dir, so this is the
	# same shared-volume log the core path appends to. APPEND, never truncate
	# (see the core block: the claude-config volume is shared by every powbox
	# container, so truncation would wipe a peer's in-progress bootstrap log).
	_claude_plugin_log="$AGENT_CONFIG_DIR/.powbox-plugin-bootstrap.log"
	# stderr first: a failed open of the log itself must stay silent too
	# (redirections apply left-to-right).
	{
		echo "===== $(date -u +%FT%TZ 2>/dev/null || echo '-') claude-hook build-skew convergence (${CONTAINER_NAME:-${HOSTNAME:-?}}) ====="
		echo "[claude-hook] no core handshake for one or more duties (older base image?); converging post-firewall, detached (plugin=$_do_plugin_bootstrap codex-sync=$_do_codex_sync; log: $_claude_plugin_log)"
	} 2>/dev/null >>"$_claude_plugin_log" || true
	# SC2094: POWBOX_PLUGIN_LOG and the stdio redirect name the same path, but the
	# scripts only append to it (never read), so there is no read/write conflict.
	# stderr first on the launch too: a failed open of the log must stay silent (the
	# spawn is then skipped); on success the trailing 2>&1 re-points the sequence's
	# stderr back into the log.
	#
	# The detached sequence runs whichever duties this hook must cover, in order:
	# the plugin bootstrap (refreshes the marketplace clone) FIRST, then the Codex
	# sync reads that freshest clone. Each step is gated by a flag passed positionally
	# to the inner `bash -c` ($2 = do-plugin, $3 = do-sync) so the single-quoted body
	# stays static; $1 is the shared log and $4 the boot-script dir, both expanded by
	# the inner shell, not here. The Codex step re-checks the script's presence for
	# defense in depth.
	# shellcheck disable=SC2016
	_plugin_boot_seq='
			if [ "$2" = true ]; then
				POWBOX_PLUGIN_LOG="$1" \
					bash "$4/seed-claude-plugins.sh" </dev/null
			fi
			if [ "$3" = true ] && [ -x "$4/sync-codex-skills.sh" ]; then
				POWBOX_CODEX_SYNC_LOG="$1" \
					bash "$4/sync-codex-skills.sh" </dev/null
			fi
	'
	if command -v setsid >/dev/null 2>&1; then
		# shellcheck disable=SC2094
		setsid bash -c "$_plugin_boot_seq" _ "$_claude_plugin_log" \
			"$_do_plugin_bootstrap" "$_do_codex_sync" "$POWBOX_BOOT_BIN" \
			</dev/null 2>/dev/null >>"$_claude_plugin_log" 2>&1 &
	else
		# Fallback if setsid is somehow unavailable: still detach from the hook.
		# shellcheck disable=SC2094
		bash -c "$_plugin_boot_seq" _ "$_claude_plugin_log" \
			"$_do_plugin_bootstrap" "$_do_codex_sync" "$POWBOX_BOOT_BIN" \
			</dev/null 2>/dev/null >>"$_claude_plugin_log" 2>&1 &
	fi
	unset _claude_plugin_log _plugin_boot_seq
fi
unset _do_plugin_bootstrap _do_codex_sync
