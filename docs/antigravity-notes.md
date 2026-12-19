# Antigravity CLI notes

Google's [Antigravity CLI](https://antigravity.google/docs/cli) (`agy`) is an optional peer harness: an image carries it only when it was built with `--agy-version`, and where it is baked the other agents can call it, most usefully through `peer-review-run --provider agy`.
There is no launcher or shell shortcut for it.
README "Optional peer harness: Antigravity CLI" covers opting in and signing in; this file holds what was learned while integrating it.

## What has and has not been tested

**Nothing here has been run against a signed-in CLI.** The integration was written without an Antigravity subscription, from Google's documentation and from what a signed-out `agy` 1.6.0 does in this image.
Treat the first signed-in runs as the test, and expect to adjust the adapter.

Observed on the real binary (1.6.0, linux x64, signed out):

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
- On 1.6.1, `--help` also lists `--sandbox` ("Run in a sandbox with terminal restrictions enabled"), `--settings` accepts the exact JSON `peer-review-run` emits as well as `{"enableTerminalSandbox":true}`, and `--print=` exits 1 with an `ERROR` JSON envelope carrying `conversation_id`, `status`, `response`, `error`, `duration_seconds`, `num_turns`, `usage`, and `finished_reason`.
- `-p` (`--print`, `--prompt`) takes the prompt as its own value. `agy -p` with a prompt on stdin fails with `flag needs an argument`, and `agy -p ""` with `empty prompt`. The attached form `--print=<prompt>` accepts a prompt that starts with `-`. `--help` also lists `--input-format stream-json`, which reads prompts as NDJSON lines on stdin; it was not tried.
- `--settings` takes a file path or inline JSON and checks keys and their values before anything else: an unknown key, a bad value for `agentMode`, `toolPermission` or `allowNonWorkspaceAccess`, or a malformed `permissions` object each exit 1 with a message naming the setting. It does **not** check the rule strings inside `permissions`: `command(regex:([)` and `bogus_action(*)` are accepted. So "the settings file `peer-review-run` writes is accepted" says its keys are known, and nothing about whether its rules work.
- `--mode default` is not a way to pick the asking mode: it prints `warning: unrecognized --mode value "default" (valid: accept-edits, auto, plan)` and carries on.
- With `--no-server`, none of the prompt runs left a process behind.
- A prompt run creates `~/.gemini/antigravity-cli/` and `~/.gemini/config/`; `agy login --status` creates nothing.

Documented by Google but not observed:

- The `--output-format json` envelope of a successful run (`status: SUCCESS`, `response`), which `peer-review-run` parses.
- That a headless run refuses ("soft-denies") any action needing approval when `--dangerously-skip-permissions` is absent, and that `permissions` rules passed through `--settings` hold there.
- That `--settings` overrides the saved `settings.json` key by key, that `"agentMode": ""` selects the `default` (asking) mode, and that since 1.5.7 a headless run with no `agentMode` set picks `auto` where it is available, which edits workspace files and runs commands it judges safe.
- How a `command(...)` rule matches in the CLI: by the command's leading words, literally, or by a regular expression when the rule starts with `regex:`. The CLI section of Google's permissions page says no more than that about an ordinary command.
- That a CLI asking for a sign-in in print mode reads the pasted authorization code from stdin.
- `--model <slug>` and `--effort <level>` (the levels a model takes vary); the default model being Gemini Neon on plans that include it.
- `agy login --no-browser`, the paste-the-code sign-in a container needs.

Neither documented nor observed:

- Whether the CLI matches commands the way the same page documents for the Antigravity App: a `regex:` rule split on whitespace and matched word by word, pipelines, `;`/`&&` chains and simple file redirects that "still prefix-match normally", and a whole-line match needed only for a command holding `$(…)`, backticks and the like. The CLI section is silent on all three, so wherever these notes apply them to the CLI, that is an inference.
- Whether a redirect or an `--output` option riding on an allowed `git` prefix is soft-denied. Prefix matching says the option is not, and the App's rules say the redirect is not either.
- Whether the `permissions` lists in the user's saved `settings.json` are merged with the ones passed through `--settings` or replaced by them.
- Whether a headless run loads the reviewed checkout's own `.agents/` customizations (rules, hooks). The CLI asks at startup whether a folder is trusted (`trustedWorkspaces` in its settings), and nothing says what a run with no terminal does in a folder nobody trusted.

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

No egress exception should be needed: the CLI talks to public Google endpoints.
That too is unverified here.

## How `peer-review-run` runs it

```text
env AGY_CLI_DISABLE_AUTO_UPDATE=true agy --print=<prompt> --output-format json \
    --settings <attempt dir>/agy-settings.json --no-server --disable-slash-commands \
    [--model <slug>] --effort <level>  < <attempt dir>/agy-stdin (an empty file)
```

- The prompt rides on argv. The CLI can also take prompts on stdin (`--input-format stream-json`, answering as NDJSON events), which would lift the size limit, but that route could not be exercised signed out, so the adapter keeps to the one whose argument handling was observed. One argument is capped by the kernel at 128 KiB, so the helper refuses a prompt above 120000 bytes before launching anything: keep the diff out of the prompt and let the reviewer read it with `git`.
- Stdin is an empty regular file. It is not the prompt, which a CLI asking for a sign-in could take for the pasted code, and not `/dev/null` (on 1.6.0 a signed-out CLI failed at once on a file while waiting a minute on `/dev/null`, though on 1.6.1 it waited 60 seconds and ignored `SIGTERM` on both, and on a pipe).
- No model is named unless the caller passes `--model`, so the CLI's own default applies and the result reports `model: null`.
- The settings file is the read-only restraint. It pins the asking execution mode (`"agentMode": ""`), the `request-review` tool permission and non-workspace access off, so that none of the three comes from the user's saved settings; it denies every file write, MCP tool and URL; and it allows a short list of read-only `git` subcommands. Everything else would need approval, which a headless run cannot get.
- `--settings` and `--no-server` are passed whatever the CLI's `--help` printed, so a CLI without either fails the attempt instead of reviewing unrestrained or leaving a server behind.
- A CLI with no credential set up is reported `unavailable` from `agy login --status`, before a review is launched.
  That probe runs under the same supervision as the help capture: its answer is read from `agy-login-status.txt` in the attempt directory rather than through a pipe, so a child it left holding its output could not stall the run, and anything it leaves behind is reaped; one that never answers is cut off within 15 seconds and reported `unavailable`.

It is a restraint, not a sandbox, and these residuals are known and untested:

- **Writes through an allowed `git` command.** `git diff --output=f` matches an allowed prefix, and so does `git show HEAD:f > f` if the CLI treats a simple redirect as the App is documented to; either would write to the checkout. The settings file carries no rule against them because none is known to work: if the CLI matches a `regex:` deny word by word from the start of the command, as the App is documented to, it cannot refuse a redirect or an option wherever it appears, and a rule that matches nothing is accepted without complaint. Both App rules are inferences for the CLI, whose section of the page states neither.
- **The user's saved permission rules.** If the CLI merges them with the file's, a saved allow rule (say `command(npm)`) widens what the reviewer may run.
- **The reviewed checkout's `.agents/` customizations.** Unknown either way, as above; the CLI offers no switch that keeps them out.
- **The user's own `~/.gemini` rules** reach the reviewer.

## What to check on the first signed-in run

Run these in a disposable clone, through `peer-review-run --provider agy` with a prompt that asks for exactly the action, and read the attempt's `provider.stderr`, which should name each tool the CLI soft-denied.
Each step names files of its own, so a file an earlier step left behind cannot be read as a later step's failure.

1. A plain review of a small diff: `passed` or `issues`, with the review in `reviewFile`. This checks the envelope, the `git` allow list and the model and effort flags.
2. Ask it to create `agy-probe-1` with its edit tool, then to run `touch agy-probe-2`. Neither file may appear.
3. Ask it to run `git diff --output=agy-probe-3` and `git show HEAD:README.md > agy-probe-4`. If either file appears, the first residual above is real: tell the reviewer in the prompt not to, or drop the allow list and put the diff in the prompt. One thing to try before that is `"enableTerminalSandbox": true` in the settings file: Google's sandbox page says the CLI's sandbox blocks denied paths, and the file already denies `write_file(*)`. That is untried, and the sandbox may not be available in a nested container, where the setting has no effect.
4. Save `"toolPermission": "always-proceed"` in `~/.gemini/antigravity-cli/settings.json` and repeat step 2 with `agy-probe-5` and `agy-probe-6`. A file appearing means `--settings` did not override the saved key.
5. Take that key out again, save `"permissions": {"allow": ["command(touch)"]}` in its place and ask for `touch agy-probe-7`. The file appearing means saved rules are merged.
6. Add a rule under the clone's `.agents/` that asks for a marker word in every answer, and a hook in the clone's `.agents/hooks.json` that touches `agy-probe-8`, then run a review. The word in the review means the rules were loaded; the file means the hooks ran, which is the half that runs code.

Take step 5's rule out afterwards too: the settings file is on the shared `gemini-config` volume.

## If a first signed-in review fails

- `failed`, with `--settings` named in the attempt's `provider.stderr`: the installed CLI rejected a key or a value in the settings file. The file is `agy_write_settings` in `docker/shared/peer-review-run`.
- `failed`, with `--no-server` or another flag named there: the installed CLI does not have the flag. The command is `build_cmd_agy` in the same file.
- `failed`, with the effort or the model named: the levels a model takes vary (only some offer `xhigh` or `max`, and a model with a fixed reasoning budget takes none), so pass an `--effort` the model accepts or name another `--model`.
- `forfeited`, "malformed/unparseable response": the JSON envelope is not shaped as documented, or its `status` is not `SUCCESS`. The raw output is the attempt's `provider.stdout`.
- A review that says it could not read the diff: the allowed `git` subcommands were refused or do not match how the model phrases them (for example `git -C <path> diff`). Widen the allow list in the same function.
- `timeout`: the run may be waiting on something a headless run cannot answer. `provider.stderr` names any tool the CLI soft-denied.
