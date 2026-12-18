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
- `agy login --status` exits 1 and prints `Error: not signed in; run 'agy login' to sign in`. `agy usage --json` also exits 1.
- A signed-out `agy -p "<prompt>"` does **not** fail fast, even with stdin on `/dev/null` and stdout on a pipe: it prints a sign-in URL, waits 60 seconds, then exits with `authentication failed or timed out`. The documentation says a run with no terminal exits at once; 1.6.0 does not.
- `-p` (`--print`, `--prompt`) takes the prompt only as its own value. `agy -p` with a prompt on stdin fails with `flag needs an argument`, and `agy -p ""` with `empty prompt`. The attached form `--print=<prompt>` accepts a prompt that starts with `-`.
- `--settings` takes a file path or inline JSON and is validated before anything else: an unknown key, a bad `agentMode` value or a malformed `permissions` object each exit 1 with a message naming the setting. The settings file `peer-review-run` writes passes that validation.
- With `--no-server`, none of these runs left a process behind.
- Running it creates `~/.gemini/antigravity-cli/` and `~/.gemini/config/`.

Documented by Google but not observed:

- The `--output-format json` envelope (`status`, `response`, `error`), which `peer-review-run` parses.
- That a headless run refuses ("soft-denies") any action needing approval when `--dangerously-skip-permissions` is absent, and that `permissions.deny` rules passed through `--settings` hold there.
- `--model <slug>` and `--effort <level>`; the default model being Gemini Neon on plans that include it.
- `agy login --no-browser`, the paste-the-code sign-in a container needs.

## Releases and versions

- Upstream publishes almost daily: 48 releases between 2026-10-15 and 2026-12-17. That is why no update check follows it and why `latest` is not re-resolved on every build.
- Google's install script cannot pin a version and installs a self-updating launcher, so the build takes the binary from the GitHub release instead: `https://github.com/google-antigravity/antigravity-cli/releases/download/<tag>/agy_cli_linux_{x64,arm64}.tar.gz`. Tags have no `v` prefix.
- The newest tag: `gh release view -R google-antigravity/antigravity-cli --json tagName -q .tagName`.
- The CLI updates itself in the background unless `AGY_CLI_DISABLE_AUTO_UPDATE=true`, which the image sets for every session. The baked binary is root-owned, so a self-update could not replace it anyway; the switch keeps it from trying on every start.
- Do not run `agy install` (it edits shell profiles) or `agy update` in a container.

## Signing in from a container

`agy login --no-browser` prints a URL and waits for the authorization code to be pasted back.
The sign-in lands under `~/.gemini`, the shared `gemini-config` volume, so one sign-in serves every container.
`agy login --status` is the preflight (exit 0 when signed in).

An API key is the alternative: `GEMINI_API_KEY` is passed through from the host, but the CLI uses it only when its settings also say `"modelProvider": "gemini"` (`~/.gemini/antigravity-cli/settings.json`).
`peer-review-run` skips its sign-in preflight when `GEMINI_API_KEY` is set or `AGY_ADC_AUTH=true`, because `login --status` speaks only for the stored sign-in.

No egress exception should be needed: the CLI talks to public Google endpoints.
That too is unverified here.

## How `peer-review-run` runs it

```text
env AGY_CLI_DISABLE_AUTO_UPDATE=true agy --print=<prompt> --output-format json \
    --settings <attempt dir>/agy-settings.json --no-server --disable-slash-commands \
    [--model <slug>] --effort <level>
```

- The prompt rides on argv, because the CLI accepts it no other way. One argument is capped by the kernel at 128 KiB, so the helper refuses a prompt above 120000 bytes before launching anything: keep the diff out of the prompt and let the reviewer read it with `git`.
- No model is named unless the caller passes `--model`, so the CLI's own default applies and the result reports `model: null`.
- The settings file is the read-only restraint. It pins the default (asking) execution mode, denies every file write, MCP tool and URL, denies any command containing a shell metacharacter or an `--output` option, and allows a short list of read-only `git` subcommands. Everything else would need approval, which a headless run cannot get.
- It is a restraint, not a sandbox. Two residuals are known: the reviewed checkout's own `.agents/` customizations (rules and hooks) are loaded, since the CLI has no switch that keeps them out of a headless run, and the signed-in user's `~/.gemini` rules reach the reviewer too.
- A signed-out CLI is reported `unavailable` at once, from `agy login --status`, instead of after the 60-second wait.

## If a first signed-in review fails

- `failed`, with `--settings` named in the attempt's `provider.stderr`: the installed CLI rejected a key or rule in the settings file. The file is `agy_write_settings` in `docker/shared/peer-review-run`.
- `forfeited`, "malformed/unparseable response": the JSON envelope is not shaped as documented, or its `status` is not `SUCCESS`. The raw output is the attempt's `provider.stdout`.
- A review that says it could not read the diff: the allowed `git` subcommands were refused or do not match how the model phrases them (for example `git -C <path> diff`). Widen the allow list in the same function.
- `timeout`: the run may be waiting on something a headless run cannot answer. `provider.stderr` names any tool the CLI soft-denied.
