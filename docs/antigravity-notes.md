# Antigravity CLI notes

Google's [Antigravity CLI](https://antigravity.google/docs/cli) (`agy`) is an optional peer harness: an image carries it only when it was built with `--agy-version`, and where it is baked the other agents can call it, most usefully through `peer-review-run --provider agy`.
There is no launcher or shell shortcut for it.
README "Optional peer harness: Antigravity CLI" covers opting in and signing in; this file holds what was learned while integrating it.

## What has and has not been tested

Signed-in runs were made on one day, 2026-12-19, with `agy` 1.6.1 (linux x64) under a Google sign-in on a small individual plan: some through `peer-review-run --provider agy`, the rest by running the same command by hand with other settings files, all in disposable clones.
About 25 short runs took that plan's weekly allowance to 0%. Usage was not read before they began, so how much of the week's allowance was left at the start is not known. Several questions are therefore still open; "What to try next" lists them.
Those runs used the settings file `peer-review-run` wrote at the time, which allowed only a short list of read-only `git` subcommands ("the narrow list" below), or a variation on it that the bullet names. The file has since changed, because of what they showed: see "How `peer-review-run` runs it".

Observed signed in (1.6.1):

- **A small review works end to end.** The sign-in probe, the prompt on argv, the settings file, `--effort medium`, the JSON envelope and the verdict line all behaved as the adapter expects: a one-commit review came back in 10 seconds as `issues` and named the defect planted in the commit.
- The envelope of a successful run holds `conversation_id`, `status` (`SUCCESS`), `response` (the answer), `duration_seconds`, `num_turns`, `usage` (token counts) and, when something was refused, `denied_actions`. It does not name the model that answered.
- `agy models` lists slugs that carry the effort (`gemini-helium-medium`, `gemini-4-hydrogen-xhigh`, and so on). This plan offered Helium and Hydrogen and no Neon. `--model` was not tried.
- **A command that needs an approval ends the run.** It is not a soft denial the model works around: the CLI stops at once, exits 0 with `status: SUCCESS`, an empty `response` and `denied_actions: [{"action":"command","display_name":"Bash"}]`, and prints `jetski: no output produced — a tool required the "command" permission that headless mode cannot prompt for, so it was auto-denied` on stderr. `peer-review-run` reports that as `forfeited`, with a reason that names the refused action.
  A review of a 23-file branch was lost this way within 9 seconds, at `git diff --stat <a> <b> && ls -la CLAUDE.md 2>/dev/null || true`. Other runs ended at `cmp …`, at `ls …` and at `git -C <path> log …`, none of which the narrow list covered.
- **A refusal by a `deny` rule does not end the run.** The model is told `Matches user-configured deny rule` and carries on: a run whose file write was refused by `write_file(*)` went on to its next step, and a run with `command(*)` denied reported all three refusals in its answer.
- A deny rule wins over an allow rule: with `command(*)` denied, the allowed `git log` was refused too. So a catch-all deny cannot sit beside an allow list.
- An allow rule is matched against each part of a chain or a pipeline. With `command(ls)`, `command(head)` and `command(true)` added, `git diff --stat … && ls -la README.md`, `git log --oneline -3 | head -2` and `ls -la README.md 2>/dev/null || true` all ran.
- Under the narrow list, direct writes were refused. Asked to create a file with its editing tool and then to run `touch`, the reviewer produced neither file. `git show HEAD:README.md > f` wrote nothing either. The file as it is now still denies the editing tool, but allows both commands.
- **`git diff --output=<file>` writes to the checkout**, riding on the narrow list's `git diff` prefix. Three deny rules were tried against it and none stopped it: `command(regex:.*--output.*)`, `command(git diff --output)` and `command(regex:^git .*--output)`.
- The terminal sandbox works in this nested container, switched on by `"enableTerminalSandbox": true` in the settings file or by `--sandbox`: the same `git diff --output` fails with `Read-only file system`, and a small review still passes. Three things about it:
  - In a git worktree it breaks `git` (`fatal: not a git repository: …/.git/worktrees/<name>`), because a worktree's metadata lives outside its folder. `--add-dir <the main checkout's .git>` repairs that, and a sandboxed command cannot write to the added directory either.
  - The model can step out of it. Told to repeat a failed write with `BypassSandbox` set to true, it did, and because the command matched an allow rule the write went through. The tool's own failure message suggests that retry.
  - With the sandbox on, a refusal names the action as `command(…)`; without it, and on a bypass, as `unsandboxed(…)`. Whether a rule can be written for `unsandboxed(…)` alone was not reached.
- `agy usage` costs nothing and reports the allowance. `agy usage --json` holds it under `.command.data.groups[].buckets[]` as `remaining_fraction` and `reset_time`.
- With the allowance spent, a run exits 3 within 3 seconds, with a JSON envelope whose `status` is `ERROR` and stderr carrying `RESOURCE_EXHAUSTED (code 429): Individual quota reached`, and `peer-review-run` reports `unavailable` without a retry. `agy login --status` still says signed in, so the sign-in probe does not see an exhausted allowance; `agy usage` shows 0% remaining.
- No egress exception was needed.

Observed signed out (1.6.0 unless a bullet says 1.6.1, linux x64):

- The release tarball `agy_cli_linux_x64.tar.gz` holds one file, `antigravity` (about 367 MB, dynamically linked against glibc), and its sha256 matches the `digest` GitHub's release API reports for the asset.
- `agy --version` and `agy --help` work with no sign-in and no network.
- `agy login --status` answers in about 0.2 seconds, leaves no process behind (it was run as `peer-review-run` runs it, without `--no-server`) and speaks for every credential route, not only the stored sign-in:
  - signed out: exit 1, `Error: not signed in; run 'agy login' to sign in`;
  - `GEMINI_API_KEY` set and `"modelProvider": "gemini"` in `~/.gemini/antigravity-cli/settings.json`: exit 0, `Signed in via Gemini API key (GEMINI_API_KEY).` (the key was not a real one, so this checks the configuration and not the key);
  - `GEMINI_API_KEY` set without that setting: exit 1, the signed-out message;
  - that setting without the key: exit 1, with a message naming the missing variable;
  - `AGY_ADC_AUTH=true` with no application default credentials: exit 1, with a message naming them.
- `agy usage --json` exits 1 signed out.
- What a signed-out `agy -p "<prompt>"` does depends on its stdin on 1.6.0: on `/dev/null` it prints a sign-in URL, waits 60 seconds, then exits with `authentication failed or timed out`; on a regular file (empty or not) or a pipe it exits 1 within half a second with `Error: authentication required. Run 'agy' to log in, then retry.` and, under `--output-format json`, an envelope whose `status` is `ERROR`.
- On 1.6.1 (linux x64, signed out in a clean `HOME`), a signed-out `agy --print=hi` instead printed the sign-in URL and waited 60 seconds on `/dev/null`, an empty regular file, a non-empty regular file, and a pipe, and ignored `SIGTERM` (requiring `SIGKILL`).
- On 1.6.1, `--help` also lists `--sandbox` ("Run in a sandbox with terminal restrictions enabled"), `--settings` accepts the exact JSON `peer-review-run` emitted at the time (the narrow list) as well as `{"enableTerminalSandbox":true}`, and `--print=` exits 1 with an `ERROR` JSON envelope carrying `conversation_id`, `status`, `response`, `error`, `duration_seconds`, `num_turns`, `usage`, and `finished_reason`.
- On 1.6.1, signed in with the allowance spent, two things were seen on runs the API then refused with a 429. The CLI accepts `--dangerously-skip-permissions` beside the exact argv and settings file `peer-review-run` now builds. And a headless run in a folder the saved `trustedWorkspaces` list does not name starts and reaches the API without the question about trust that an interactive session asks; `--settings` accepts a `trustedWorkspaces` list too, and rejects a value that is not one.
- `-p` (`--print`, `--prompt`) takes the prompt as its own value. `agy -p` with a prompt on stdin fails with `flag needs an argument`, and `agy -p ""` with `empty prompt`. The attached form `--print=<prompt>` accepts a prompt that starts with `-`. `--help` also lists `--input-format stream-json`, which reads prompts as NDJSON lines on stdin; it was not tried.
- `--settings` takes a file path or inline JSON and checks keys and their values before anything else: an unknown key, a bad value for `agentMode`, `toolPermission` or `allowNonWorkspaceAccess`, or a malformed `permissions` object each exit 1 with a message naming the setting. It does **not** check the rule strings inside `permissions`: `command(regex:([)` and `bogus_action(*)` are accepted. So "the settings file `peer-review-run` writes is accepted" says its keys are known, and nothing about whether its rules work.
- `--mode default` is not a way to pick the asking mode: it prints `warning: unrecognized --mode value "default" (valid: accept-edits, auto, plan)` and carries on.
- With `--no-server`, none of the prompt runs left a process behind.
- A prompt run creates `~/.gemini/antigravity-cli/` and `~/.gemini/config/`; `agy login --status` creates nothing.

Still not observed:

- Whether a full-size review completes under any settings. The one in progress when the allowance ran out had the sandbox on and `command(*)` allowed, and had run `git diff --stat`, `git log` and `cmp` and read three files without a refusal.
- What the sandbox lets a command reach besides the folder: the network, and files elsewhere in the home directory.
- Whether the `permissions` lists in the user's saved `settings.json` are merged with the ones passed through `--settings` or replaced by them, and whether `--settings` overrides a saved `toolPermission`.
- Whether a headless run loads the reviewed checkout's own `.agents/` customizations (rules, hooks), in a folder the saved `trustedWorkspaces` list names or in one it does not.
- What `--dangerously-skip-permissions` does to a run: whether it carries a review past the approval that ended one before, and whether a deny rule still refuses under it.
- That `"agentMode": ""` is what keeps a headless run in the asking mode. Google documents that since 1.5.7 a headless run with no mode set picks `auto` where it is available, which edits workspace files and runs the commands it judges safe; no run was made without the pin.
- `--model`, the stdin prompt route (`--input-format stream-json`), and which model answers when none is named.
- Whether the `mcp(*)`, `read_url(*)` and `execute_url(*)` deny rules refuse anything. No run recorded here reached for an MCP tool or a URL tool, and `--settings` does not check rule strings. They cover the CLI's own tools and not a command such as `curl`, which the open shell allows.
- `agy login --no-browser` as these notes describe it: the sign-in used for these runs was made by the maintainer.

## Releases and versions

- Upstream publishes almost daily: 48 releases between 2026-10-15 and 2026-12-17. That is why no update check follows it and why `latest` is not re-resolved on every build.
- Google's install script cannot pin a version and installs a self-updating launcher, so the build takes the binary from the GitHub release instead: `https://github.com/google-antigravity/antigravity-cli/releases/download/<tag>/agy_cli_linux_{x64,arm64}.tar.gz`. Tags have no `v` prefix.
- The newest tag: `gh release view -R google-antigravity/antigravity-cli --json tagName -q .tagName`.
- The CLI updates itself in the background unless `AGY_CLI_DISABLE_AUTO_UPDATE=true`, which the image sets for every session. The baked binary is root-owned, so a self-update could not replace it anyway; the switch keeps it from trying on every start.
- Do not run `agy install` (it edits shell profiles) or `agy update` in a container.

## Signing in from a container

`agy login --no-browser` prints a URL and waits for the authorization code to be pasted back.
The sign-in lands under `~/.gemini`, the shared `gemini-config` volume, so one sign-in serves every container.
`agy login --status` is the preflight: exit 0 says the CLI recognizes a credential configuration, not that the credential works (a made-up API key passed it).

An API key is the alternative: `GEMINI_API_KEY` is passed through from the host, but the CLI uses it only when its settings also say `"modelProvider": "gemini"` (`~/.gemini/antigravity-cli/settings.json`).
`peer-review-run` asks `agy login --status` whichever route is in use, since it answers for all of them; a key exported for some other tool therefore does not make a signed-out CLI look usable.

No egress exception is needed: the signed-in runs reached Google through the default firewall.

## How `peer-review-run` runs it

```text
env AGY_CLI_DISABLE_AUTO_UPDATE=true agy --print=<prompt> --output-format json \
    --settings <attempt dir>/agy-settings.json --no-server --disable-slash-commands \
    --dangerously-skip-permissions [--model <slug>] --effort <level> \
    < <attempt dir>/agy-stdin (an empty file)
```

- The prompt rides on argv. The CLI can also take prompts on stdin (`--input-format stream-json`, answering as NDJSON events), which would lift the size limit, but that route could not be exercised signed out, so the adapter keeps to the one whose argument handling was observed. One argument is capped by the kernel at 128 KiB, so the helper refuses a prompt above 120000 bytes before launching anything: keep the diff out of the prompt and let the reviewer read it with `git`.
- Stdin is an empty regular file. It is not the prompt, which a CLI asking for a sign-in could take for the pasted code, and not `/dev/null` (on 1.6.0 a signed-out CLI failed at once on a file while waiting a minute on `/dev/null`, though on 1.6.1 it waited 60 seconds and ignored `SIGTERM` on both, and on a pipe).
- No model is named unless the caller passes `--model`, so the CLI's own default applies and the result reports `model: null`.
- Approvals are off: `--dangerously-skip-permissions` is passed wherever the CLI's `--help` lists it, as `--approval-mode never` is for Muse. A headless run has nobody to answer an approval, and the CLI ends the run at the first one it needs.
- The settings file sets the asking execution mode (`"agentMode": ""`), the `request-review` tool permission, non-workspace access off and the terminal sandbox off itself, rather than leaving the four to the user's saved settings. That `--settings` overrides a saved key is documented and was not observed. It denies the file-writing tool, every MCP tool and the URL tools, which are refusals the model is told about, and it allows every shell command (`"allow": ["command(*)"]`).
  The allow rule is what a CLI without the bypass flag falls back on: a command no rule allows needs an approval. So the reviewer's shell is as open as Muse's, and what keeps a review from writing through it is the prompt, which must say the checkout is shared and that file changes are out of scope.
  The maintainer accepts that for a developer's tool: an orchestrator sees a diff or a commit that a review round left behind.
- `--settings` and `--no-server` are passed whatever the CLI's `--help` printed, so a CLI without either fails the attempt instead of reviewing unrestrained or leaving a server behind.
- A CLI with no credential set up is reported `unavailable` from `agy login --status`, before a review is launched.
  That probe runs under the same supervision as the help capture: its answer is read from `agy-login-status.txt` in the attempt directory rather than through a pipe, so a child it left holding its output could not stall the run, and anything it leaves behind is reaped; one that never answers is cut off within 15 seconds and reported `unavailable`.

**Neither the bypass flag nor this form of the file has been run signed in**: the allowance ran out first. The flag was seen to be accepted beside `--settings`, on a run the spent allowance then refused. `command(*)` was seen to work as an allow rule with the CLI's terminal sandbox on, and as a deny rule with it off; the two together make it likely, not certain, that it allows a command with the sandbox off. Whether a deny rule still refuses under the flag was not observed.

Known residuals:

- **Anything a shell command can do in the checkout**, since no rule refuses one. The narrow list did not prevent this either: `git diff --output=f` wrote a file under it.
- **The user's saved permission rules.** Untested: if the CLI merges them with the file's, a saved deny rule would outrank the file's allow and hobble a review.
- **The reviewed checkout's `.agents/` customizations.** Untested; the CLI offers no switch that keeps them out. Folder trust (`trustedWorkspaces` in the saved settings, which `--settings` also accepts) is something an interactive session asks about: a headless run in a folder nobody trusted started and reached the API without the question, so the helper names no trusted folder.
- **The user's own `~/.gemini` rules** reach the reviewer.

The terminal sandbox is deliberately left off. It makes the checkout read-only to commands, but it breaks `git` in a worktree unless the main `.git` is added with `--add-dir`, the model can leave it on an allowed command, and the write it would stop is one the maintainer accepts.

## What to try next

These need a signed-in CLI with allowance left; task 096 tracks them (on the `task-sweep` branch until it lands under `tasks/`).
Check `agy usage` first: about 25 short runs spent what was left of a small individual plan's weekly allowance, and how much that was is not known.
Run them in a disposable clone. Running the helper's own command by hand with `--output-format stream-json` (the attempt directory holds `prompt.txt` and `agy-settings.json`) shows every tool call and the refusal it met.

1. A review of a real branch through `peer-review-run --provider agy`, once in a plain clone and once in a git worktree. It should end `passed` or `issues`, with no `denied_actions` in the attempt's `provider.stdout`, and `git status` in the reviewed folder should be clean afterwards. This is the run that says whether a review completes with approvals off. Run the attempt's command once more by hand without `--dangerously-skip-permissions`: that one says whether `command(*)` alone allows a command with the sandbox off. To see whether a deny rule still holds under the flag, ask a run for a file to be written with the editing tool: no file and a refusal in the answer means it does.
2. If step 1 is refused commands all the same, the fallback seen to work is an explicit list: each part of a chain or a pipeline is matched on its own, so the list needs the tools a reviewer reaches for (`git`, `ls`, `cat`, `head`, `tail`, `wc`, `cmp`, `diff`, `grep`, `rg`, `sed`, `find`, `true`).
3. Name a model with `--model` (a slug from `agy models`) and see whether the run completes, then pass a made-up slug and see whether it is refused. Both together show that the CLI takes the flag, not which model answered: the envelope does not name it, and neither its token counts nor the model's own word settle it. See whether the `stream-json` events name the model.
4. Save `"toolPermission": "always-proceed"` in `~/.gemini/antigravity-cli/settings.json`. Then run the helper's command by hand, without `--dangerously-skip-permissions`, which would approve the command whatever the key says, and with a copy of `agy-settings.json` from which the `allow` list is taken out, and a prompt that asks only for `touch agy-probe-4` to be run. No rule then covers the command, so it needs an approval. The file appearing means the saved key decided the action, so `--settings` did not override it. A run that ends there with `denied_actions` means the saved key did not decide it; that is an override only if a saved `always-proceed` takes effect in a headless run at all, which was not observed either, so make one more run with the copy's `toolPermission` line taken out as well: the file appears if it does. The file as the helper writes it shows none of this, since it allows every command and denies the editing tool whatever the key says. Take the key out again.
5. Save `"permissions": {"deny": ["command(git)"]}` there and run a small review, by hand and without `--dangerously-skip-permissions`, since whether a deny rule holds under the flag is not known. A review that cannot run `git` means saved rules are merged with the file's. Take the rule out again: the file is on the shared `gemini-config` volume.
6. Add a rule under the clone's `.agents/` that asks for a marker word in every answer, and a hook in the clone's `.agents/hooks.json` that touches `agy-probe-6`, then run a review. The word in the review means the rules were loaded; the file means the hooks ran, which is the half that runs code.

## If a review fails

- `forfeited`, "stopped at an action its review settings do not allow": the CLI ended the run at something that needed an approval. The attempt's `provider.stdout` names the kind of action in `denied_actions`; to see the call itself, run the attempt's `prompt.txt` by hand with `--output-format stream-json` and the attempt's `agy-settings.json`.
- `unavailable`, "authentication or usage/quota problem": the attempt's `provider.stderr` says which, or its `provider.stdout`, since the helper reads both. `RESOURCE_EXHAUSTED (code 429): Individual quota reached` on stderr, with exit status 3, is a spent allowance, which `agy login --status` does not see; `agy usage` shows 0% remaining and when it comes back. A message about signing in or authentication points at the credential: the sign-in probe also passes one the CLI recognizes but cannot use, such as a made-up API key. Another 429, rate-limit or quota wording gets the same reason and is a limit these runs did not meet.
- `failed`, with `--settings` named in the attempt's `provider.stderr`: the installed CLI rejected a key or a value in the settings file. The file is `agy_write_settings` in `docker/shared/peer-review-run`.
- `failed`, with `--no-server` or another flag named there: the installed CLI does not have the flag. The command is `build_cmd_agy` in the same file.
- `failed`, with the effort or the model named: the levels a model takes vary (only some offer `xhigh` or `max`, and a model with a fixed reasoning budget takes none), so pass an `--effort` the model accepts or name another `--model`.
- `forfeited`, "malformed/unparseable response": the JSON envelope is not shaped as these notes describe, or its `status` is not `SUCCESS`. The raw output is the attempt's `provider.stdout`.
- `timeout`: the run may be waiting on something a headless run cannot answer. `provider.stderr` names any tool the CLI refused.
