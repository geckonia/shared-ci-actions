# shared-ci-actions

Composite GitHub Actions shared by the Geckonia repositories. Each
action is a subdirectory; consuming repositories pin a full commit
SHA with the release version in a comment (the examples below
name the first release carrying each action in its current
form) and keep their own
workflow name, job name, permissions, and concurrency, so required
status checks keep their names.

## Actions

### `actionlint`

Installs actionlint 1.7.12 by sha256 digest, asserts shellcheck is
present, runs `actionlint -color`, then shellchecks the scripts the
`shellcheck-globs` input names (default
`scripts/*.sh .github/workflows/*.sh`), whole-file. A glob matching
no file is a clean no-op with a log line, so a repository with no
shell scripts passes; matched scripts are checked and findings
fail. Globs are space-separated, or one per line to name files
with spaces in their names. An empty `shellcheck-globs` skips the
shellcheck step. Linux x86_64 runners only: the pinned tarball is
the `linux_amd64` build, and another platform fails with that
named. Dependabot does not track the actionlint pin; the
`pin-bump` workflow in this repository tracks upstream
releases weekly and proposes the bump, version and digest
together in both copies and here. The pinned actionlint
schema has no concurrency `queue` key and no
`job.workflow_repository` or `job.workflow_sha` property,
so the `actionlint` and `lint` actions ignore those exact
diagnostics only, the property ignore naming the job
object type so the same property on another object still
fails; GitHub accepts `queue: max` with
`cancel-in-progress: false` and sets both job properties
for a reusable workflow, and every other unexpected key or
property still fails.

```yaml
      - uses: actions/checkout@<full-commit-sha> # v7.0.1
        with:
          persist-credentials: false
      - uses: geckonia/shared-ci-actions/actionlint@<full-commit-sha> # v1.0.0
```

### `typos`

Runs crate-ci/typos v1.53.0, pinned by full commit SHA. The
consuming repository `typos.toml` is auto-discovered; `files`,
`config`, and `isolated` inputs pass through, with `isolated`
validated as `true` or `false` and a named `config` file required
to exist. Changes are never written back.

```yaml
      - uses: geckonia/shared-ci-actions/typos@<full-commit-sha> # v1.0.0
```

### `lockfile-crates`

Writes the Cargo.lock package changes against a base ref to a file,
one line per package: `- <name> <old> -> <new>` for a version
change, `- <name> <new> (new)` for an added package,
`- <name> <old> (removed)` for a dropped package, and
`- <name> <version> (changed)` for a source, checksum, or
dependencies change at an unchanged version. A package
removed and another added in the same place reports both lines,
at equal or different versions. The list is parsed from the
full-context `git diff <base>...HEAD -- Cargo.lock` by
`lockfile-crates/lockfile-crates.awk`; the base ref must exist in
the checkout, so the consuming checkout needs full history. No
Cargo.lock at the base or at `HEAD`, an unresolvable base, and an
`output` naming the Cargo.lock itself fail the step.

```yaml
      - uses: geckonia/shared-ci-actions/lockfile-crates@<full-commit-sha> # v1.0.0
        with:
          base: origin/main
          output: /tmp/updated.txt
```

### `narration-check`

Flags storytelling prose in a diff, a tree, or both: process
history, pending-state and status narration in code comments and
Markdown prose. Prose states design behaviour or why, in short
form; validation and tracking state belongs in issues and the pull
request body. The checker is
`narration-check/scripts/check-narration-comments.py`, a stdlib-only
Python 3 script with a bounded, heuristic pattern set: a clean scan
means no listed shape matched, and review owns the rest. Comment
text and Markdown prose outside fenced code blocks and inline code
spans are scanned; code, string literals, plain-text prose,
lockfiles, and snapshot files are not checked.
The consuming checkout needs full history (`fetch-depth: 0`) for
the diff scan base. An unresolvable base exits 2: the scan fails
closed instead of reporting clean on commits it never checked.

```yaml
      - uses: actions/checkout@<full-commit-sha> # v7.0.1
        with:
          persist-credentials: false
          fetch-depth: 0
      - uses: geckonia/shared-ci-actions/narration-check@<full-commit-sha> # v1.1.0
```

Exit codes: `0` clean, `1` a finding is reported as
`path:line: narration comment (label): text`, `2` usage or git
error. The script also runs outside the action, in any git
checkout: `python3 narration-check/scripts/check-narration-comments.py --self-test`,
`--all`, or `--base origin/main`.

Comment syntaxes cover hash, slash, block, XML (`.xml`, `.plist`,
`.svg`, `_service`), `.conf` hash and spaced inline semicolon,
roff `\"` comments, the Dockerfile/Containerfile name family
(`Containerfile`, `Containerfile.dev`, `dev.Containerfile`,
`dev.Dockerfile`), zsh completions (`completions/_*`), and quadlet
units (`.container`, `.volume`, `.network`, `.pod`, `.kube`,
`.image`, `.build`), lexed per language so literals and
interpolation expressions scan as code. A tracked or untracked
path that cannot be read as a regular file (a symlink, an
unreadable file) is reported on stderr and skipped.

The diff base defaults to the pull request base SHA, then the push
before SHA, then `origin/main` in the checkout. An all-zero base,
as a push of a new branch reports, scans the whole tree at `HEAD`.
A `-diff` attribute, an external diff driver, and a textconv
driver name no narrower diff: the scan diff runs with
`--text --no-ext-diff --no-textconv`. The scan runs from the
repository root, whatever directory it starts in, and `paths` and
allowlist entries stay repo-relative under `working-directory`.

Scoped example:

```yaml
      - uses: geckonia/shared-ci-actions/narration-check@<full-commit-sha> # v1.1.0
        with:
          scan: diff
          paths: |
            src
            scripts
            .github/workflows
          allowlist-file: .narration-allowlist
```

Each `paths` entry is a repo-relative path, a directory (the
directory and everything under it), or an `fnmatch` glob. In a
glob, `*` matches `/` as well, so `*.py` matches Python files at
any depth and `src/*.rs` matches Rust files under `src/` at any
depth. `.` means every path. Empty and `.` components drop out, so
`./src`, `src/`, and `src//lib.rs` name the same path git
reports. An absolute entry, an entry with a `..` component, an
entry with a backslash, and an entry matching no tracked,
untracked, or diff path exit 2: a typo names no narrower scan.

The allowlist file lists one exact repo-relative path per line.
Blank lines and lines starting with `#` are ignored. An entry
names one exact path, never a pattern: verbatim text from
elsewhere is skipped by naming its file, and a second verbatim
file is a second entry. A missing allowlist file, an absolute or
`..` allowlist-file path, an absolute entry, or an entry with a
`..` component exits 2. An entry matching no tracked, untracked,
or diff path is reported on stderr. The allowlist file itself is
scanned by its own comment syntax when it has one; a name with no
known comment syntax, such as `.narration-allowlist`, is not
scanned.

With `comment-length: "true"`, the same scan mode also flags
oversized Rust comment blocks: `.rs` files under the top-level
`src`, `crates`, and `tests` directories, outside any `target`
directory. Caps bind together, line width
(`comment-max-width`, default `100`, whole line included), block
lines (`comment-max-lines`, default `40`), and block words
(`comment-max-words`, default `300`), so widening lines cannot
cheat the line cap. Standalone, trailing, and block comments
and `#[doc = ".."]` text form blocks merged across blank lines.
Doc comments in a `comment-width-exempt-paths` path (default
`src/cli.rs`, one exact path per line, empty names none) skip
the width cap only, for clap help text where wrapping changes
the short help; the line and word caps still bind them. Diff
mode scans the whole current content of each changed in-scope
file, because a block cap is a whole-block property. `paths`
and the allowlist bound this scan the same way. A finding
reports as `path:line: comment length (width 123 > 100)`. The
checker is `narration-check/scripts/check-comment-length.py`
and also runs outside the action, in any git checkout:
`--self-test`, `--all`, or `--base origin/main`, with
`--max-width`, `--max-lines`, `--max-words`, and repeatable
`--width-exempt-path`. The lint action forwards the same
inputs as `narration-comment-length`,
`narration-comment-max-width`, `narration-comment-max-lines`,
`narration-comment-max-words`, and
`narration-comment-width-exempt-paths`. A repository enables
the check once its blocks fit the caps; the default is off, so
a pin bump alone turns no repository red.

### `read-rust-version`

Reads `rust-version` from a Cargo manifest (`package.rust-version`
or `workspace.package.rust-version`, with
`{ workspace = true }` inheritance resolved by Cargo workspace
discovery: the same manifest holding a `[workspace]` table, the
`package.workspace` root, or an ancestor workspace root listing
the package as a member), validates the
`X.Y[.Z]` shape, writes it to the `value` output, and exports
`RUSTUP_TOOLCHAIN` for later steps in the job so a
`rust-toolchain.toml` channel does not shadow the derived version.
Package and workspace versions that differ fail the step: one
version is the source of truth. Assert the installed toolchain
matches in the calling job when the job exists to test that
version:

```yaml
      - uses: geckonia/shared-ci-actions/read-rust-version@<full-commit-sha> # v1.2.0
        id: toolchain
      - uses: dtolnay/rust-toolchain@<full-commit-sha> # v1
        with:
          toolchain: ${{ steps.toolchain.outputs.value }}
```

### `freshness`

Fails on a stale `Cargo.lock`, an own-crate `Cargo.toml`
requirement differing from `Cargo.lock`, unused dependencies,
outdated dependencies, advisories, and cargo-deny policy
failures. The caller checks out the repository and installs the
Rust toolchain and cache; the action installs cargo-machete,
cargo-audit, and cargo-deny as pinned prebuilt binaries and runs
the `checks` input subset in a fixed order. The tools run by
their installed binary path, never as `cargo <tool>`: a
repository `.cargo/config.toml` alias named
`audit`, `machete`, `outdated`, or `deny` shadows the external
subcommand and would replace the check. The `.exe` installed
name is used on Windows runners only. Repository-specific extra
checks stay as steps in the calling workflow, after this action.
cargo-outdated has no prebuilt manifest in the installer, so its
pin installs with `--locked`, skipped when the pinned binary is
present; no tool installs with `--force`.
`deny-args` names cargo-deny check categories only (`check`, or
`check` plus any of `advisories`, `bans`, `licenses`, `sources`,
or `check all` standing alone);
options such as `--allow` are rejected. `deny-args: check
advisories` with `checks: deny` is an advisories-only run against
a freshly fetched advisory database. Feature selection stays with
the consuming `deny.toml`; no `--all-features` is added.
The `lockfile` check holds each Geckonia own-crate requirement
(`geectl`, `opensuse-spec-model`, `opensuse-source-validator`,
`rpmcrab`, `rpmcrab-core`, `bugwarden`, `bugwarden-core`,
`freshcrab`, `freshcrab-api`, `freshcrab-ui`, `buildcrab`,
`buildcrab-core`, `buildcrab-backends`, `ruprogress-mcp`, and
`redmine-client`) in every `Cargo.toml` under the working
directory, `target` and `.git` excluded, to the single version
of that crate in `Cargo.lock`: `cargo update` moves the lockfile
alone, so a plain `X.Y.Z` requirement floor (optional `^` or
`=` prefix) left behind the locked version fails the check.
Renamed dependencies judge by their `package` name,
`workspace.dependencies` requirements judge at their definition
in the root manifest, and target dependency tables count. A
requirement in any other shape, a missing or repeated lock
entry for a judged own-crate requirement, malformed TOML, a
missing `Cargo.lock` or manifest, and a symlinked scan-path
component, `Cargo.toml`, directory, or `Cargo.lock` fail the
check. Requirements on other crates and `[patch]` entries are
not judged by this comparison. The `lockfile` check needs
Python 3.11 or newer as `python3` or `python` on `PATH` for
`tomllib`, probed before cargo runs; a versioned name alone,
such as `python3.11`, does not satisfy it.

```yaml
      - uses: geckonia/shared-ci-actions/freshness@<full-commit-sha> # v3.0.0
        with:
          checks: lockfile,audit,deny
```

### `codeql`

Runs CodeQL `init` and `analyze` for one language at one pinned
CodeQL action version, so the two steps cannot drift apart;
Dependabot groups the init/analyze pair so the pins move
together. The calling job keeps the trigger, permissions
(`security-events: write`, `contents: read`, and `actions: read`
for a private repository), and language matrix, so check names
stay the consuming repository's. The language/build-mode pair is
validated against the modes CodeQL supports: `none` for
`actions`, `javascript-typescript`, `python`, `ruby`, and `rust`;
`autobuild` or `manual` for `go` and `swift`; any of the three
for `c-cpp`, `csharp`, and `java-kotlin`. `build-mode: manual`
requires a non-empty `build-command`, which runs between init
and analyze; a whitespace-only, comment-only, or recognizably
no-op-only command fails validation. The check is a bounded
heuristic, not a shell interpreter: it rejects common no-op
spellings (segments that only print, set shell state, wait, or
exit) through literal assignments and common wrappers such as
`env`, `timeout`, and `bash -c`, a shell fed a literal no-op,
and simple conditionals whose taken path is known, and it fails
closed on malformed input. An unrecognized command, an unlisted
tool subcommand or wrapper, a name that does not resolve from a
literal assignment in the command, and non-trivial interpreter
code count as building, so a custom build script or tool
passes; review owns those shapes.
The query suite defaults to `security-and-quality` and replaces
the config-file queries; prefix `queries` with `+` to add to
them, or set it empty for the config-file queries or the CodeQL
default suite. The SARIF category defaults to
`/language:<language>`. Code scanning expects every
configuration present on the default branch on each pull
request: a repository whose existing analyses carry another
category (the legacy default
`.github/workflows/codeql.yml:analyze/...` shape) passes that
category explicitly (the legacy default and `/-prefixed`
shapes validate) to keep the configuration, or deletes the
stale configuration once the new category has uploaded on the
default branch; changing category with neither step leaves
pull requests reporting "configurations not found".
`upload: failure-only` uploads only when
the analysis fails; `upload: false` uploads nothing and findings
do not gate the job.

```yaml
      - uses: geckonia/shared-ci-actions/codeql@<full-commit-sha> # v1.2.0
        with:
          language: ${{ matrix.language }}
          build-mode: ${{ matrix.build-mode }}
```

### `dependency-review`

Runs the dependency review action at a pinned version. The
calling repository must have the dependency graph enabled
(Settings, Code security; enabling Dependabot alerts enables the
graph, and a private repository needs GitHub Advanced Security):
without it the dependency-graph API answers Forbidden and the
job fails. The calling job keeps the pull-request trigger and
permissions (`contents: read`, plus `pull-requests: write` for
the summary comment). The license allow list mirrors the
consuming repository `deny.toml` and stays in the calling
workflow, as do
per-package exemptions for dependencies that are never linked
into a shipped artifact. License entries validate as SPDX
expressions whose identifiers start and end with a letter or
digit, and package URLs validate with a single version `@` in
the final path segment and valid percent-encodings.
`fail-on-severity` and `comment-summary-in-pr` default to empty:
a wrapper default would shadow
the `config-file` values, so empty leaves the config file
in force, or the upstream defaults (`low` severity, `never`
comment) when no config file sets them. Set both explicitly, as
in the example, when no config file carries them.

```yaml
      - uses: geckonia/shared-ci-actions/dependency-review@<full-commit-sha> # v1.2.0
        with:
          fail-on-severity: high
          comment-summary-in-pr: on-failure
          allow-licenses: 'Apache-2.0, MIT'
          allow-dependencies-licenses: 'pkg:githubactions/Swatinem/rust-cache'
```

### `assets-drift`

Regenerates checked-in assets with a generator binary and fails
if the committed assets drifted. The caller checks out the
repository; `toolchain` installs and asserts a toolchain and
the cargo cache is on by default with the shared generation, so
an assets job restores the clippy and test cache for the same
feature scope, saves only from `main`, and reports the cache
restore and save policy in the step summary;
`cache-restore-only: "true"` restores and never saves.
Generator
tests and lint stay as steps in the calling workflow. The asset
directories must be clean in git. In `output-dir` mode (the
default) the generator takes an output directory argument and
writes each asset directory under its base name there;
`asset-dirs: crates/tool/man crates/tool/completions` compares
against `<output>/man` and `<output>/completions`, contents and
executable bits included, so base names must be unique. A
supplied `output-dir` must not overlap a committed asset
directory in either direction, its generated subdirectories
start empty, so a stale asset from a previous run masks nothing,
and it must hold no entry outside the asset directory base
names. Generated output outside the asset directories fails in
both modes: a new entry in the output directory, or a created,
changed, or deleted tracked, untracked, or ignored file in the
working tree outside the asset directories, is output nobody
committed or compared. A mode-only change, a touch, and a change
inside a nested `.git` count as changes, and an entry outside
the asset directories that cannot be read fails the run before
the generator starts. Untracked cargo target output inside the
tree, at the top level or nested, is build output and exempt;
a tracked file under a `target` directory is source and its
change fails. No component of an asset directory is a symlink,
`.git`, or `target`, and a
spelling with dot or empty components (`./man`, `man/`) names
the same directory as the plain spelling.
In `in-place` mode the asset directories are removed, the
generator runs with no argument and rewrites them, and a git
diff or an untracked or ignored file in them fails; removal
first makes an asset the generator no longer emits surface as a
deletion. `package` adds `-p <package>` for a workspace member's
generator.

```yaml
      - uses: geckonia/shared-ci-actions/assets-drift@<full-commit-sha> # v3.0.0
        with:
          gen-bin: tool-gen
```

### `debug-rerun`

Re-runs the failed jobs of a workflow run once, with debug
logging enabled for the re-run attempt. The calling workflow
keeps the `workflow_run` trigger (which only fires from the
default branch), the watched-workflow list, and
`actions: write` permission. Guards run in the action as well as
in the calling job condition: only `failure` and `timed_out`
conclusions, only attempt 1, and never the debug-rerun workflow
itself. A guarded run is a no-op success. Release workflows stay
off the watched list in the calling workflow: a failed release
re-run could re-publish.

```yaml
      - uses: geckonia/shared-ci-actions/debug-rerun@<full-commit-sha> # v1.2.0
        with:
          token: ${{ github.token }}
          repository: ${{ github.repository }}
          run-id: ${{ github.event.workflow_run.id }}
          conclusion: ${{ github.event.workflow_run.conclusion }}
          run-attempt: ${{ github.event.workflow_run.run_attempt }}
          workflow-name: ${{ github.event.workflow_run.name }}
```

### `toolchain-pin`

Fails when the `dtolnay/rust-toolchain` pin across the workflow
files is not one full commit SHA, no longer resolves upstream
(branch commits are garbage-collected), is dated in the future,
or is older than `max-age-days` (default 45), naming the current
branch HEAD to re-pin to. The workflow files parse as YAML
(PyYAML, importable by `python3` on the runner), and the `uses:`
value of every job and step counts, in flow-mapping, quoted-key,
folded-scalar, anchored, and job-level shapes alike, matched
case-insensitively as GitHub resolves them. A `uses:` key in
`env:` or `with:` is an input value, not an action reference,
and a commented-out pin or a run-script mention counts for
nothing. An unreadable or invalid-YAML workflow file, a
duplicate mapping key, a non-string job or step `uses:` value, a
`dtolnay/rust-toolchain`
value with no ref, and a `files` entry matching no file fail
instead of being skipped. The default `files` glob,
`.github/workflows/*.y*ml`, matches both workflow extensions. `branch` names the tracked branch (`stable`,
`master`, or a tag). A tag pin is immutable and Dependabot tracks
it, so it takes `max-age-days: "0"`: resolve-only, plus the
one-SHA check across every workflow file. The calling workflow
keeps the schedule.

```yaml
      - uses: geckonia/shared-ci-actions/toolchain-pin@<full-commit-sha> # v1.2.0
        with:
          token: ${{ github.token }}
```

### `post-release-bump`

Opens the post-release development bump PR: computes the next
patch (or takes `next`), skips a pre-release or a main that already
moved past the released version, runs the consuming repository
`bump-command` with `NEXT` and `RELEASED` in the environment,
stages only `paths` (exact paths or directories,
relative to the checkout root), fails on any change outside `allowed` (or the
paths themselves), pushes `release/bump-<next>`, and opens the PR
with rebase auto-merge. The version surfaces stay repository-owned:
each repository bump script rewrites its own manifest, lockfile,
generated assets, and packaging files.

`token` must be a fine-grained PAT with `contents:write` and
`pull-requests:write`. Events a PAT creates trigger workflows, so
CI runs on the bump PR; events the workflow `GITHUB_TOKEN` creates
start no workflows, and an installation token (`ghs_`) is rejected
instead of opening a PR that sits without CI. The calling job
checks out the base branch with full history and
`persist-credentials: false`, installs its toolchain, and grants
`contents: read`: every write authenticates with the PAT. A re-run
reuses the pushed branch and open PR.

```yaml
      - uses: geckonia/shared-ci-actions/post-release-bump@<full-commit-sha> # v1.3.0
        with:
          token: ${{ secrets.LOCKFILE_REFRESH_PAT }}
          released: ${{ needs.check-version.outputs.version }}
          paths: |
            Cargo.toml
            Cargo.lock
            man
            packaging/obs/_service
          allowed: |
            ^Cargo\.toml$
            ^Cargo\.lock$
            ^man/[^/]*\.1$
            ^packaging/obs/_service$
```

### `lockfile-refresh`

Refreshes `Cargo.lock` with `cargo update`, aligns each
own-crate `Cargo.toml` requirement (the set named under
`freshness`) to the locked version, and opens or updates the
refresh PR. A diverged requirement in a shape the alignment
cannot rewrite in place, a symlinked scan-path component,
manifest, directory, or Cargo.lock, and a hardlinked
manifest refuse the refresh with no manifest
written; `[patch]` entries are not judged or aligned. The
refresh needs Python 3.11 or newer as `python3` or `python`
on `PATH` for `tomllib`, probed before any mutation; a
versioned name alone, such as `python3.11`, does not satisfy
it.
The token must be a fine-grained PAT with `contents:write`
and `pull-requests:write`;
installation tokens and the workflow `GITHUB_TOKEN` are
rejected, since their events start
no workflows and the PR would never run CI. Token liveness
is probed before any mutation: push permission from the repos
API, pull-requests write from a create probe whose head cannot
be a branch, so the probe never creates a PR. The refresh branch
is automation-owned: an existing branch whose diff against the
merge base is anything but a modified root `Cargo.lock` and
own-crate alignment in modified `Cargo.toml` files refuses
reuse, as does a refresh changing anything else, an added,
deleted, or typechanged manifest or lockfile included. A run
with a fresh lockfile and aligned own-crate requirements
deletes the reused branch, which auto-closes its PR; an
own-crate alignment alone still opens the PR. The PR body
states the alignment and lists the updated crates from the
`lockfile-crates` parser. The calling workflow keeps the
schedule, concurrency, permissions (`contents: read`; writes use
the PAT), the full-history checkout of the default branch with
`persist-credentials: false`, and the Rust toolchain install.

```yaml
      - uses: actions/checkout@<full-commit-sha> # v7.0.1
        with:
          ref: ${{ github.event.repository.default_branch }}
          fetch-depth: 0
          persist-credentials: false
      - uses: dtolnay/rust-toolchain@<full-commit-sha> # v1
        with:
          toolchain: stable
      - uses: geckonia/shared-ci-actions/lockfile-refresh@<full-commit-sha> # v2.0.0
        with:
          token: ${{ secrets.LOCKFILE_REFRESH_PAT }}
```

### `setup-rust`

Installs a Rust toolchain and the shared cargo cache for a job
that runs its own cargo commands. The cache is on by default:
one shared generation per feature scope (`cache-shared-key`
plus `cache-key-extra`), saved only from `main`
(`cache-save-if-main`) and saved on failure
(`cache-on-failure`), so clippy, test, and assets jobs
restore one generation instead of one per job id. Pull
request legs restore and do not save. The beta and MSRV
legs set `cache-restore-only: "true"`: their toolchain hash
names a separate generation, and saving it spends pool the
stable generations need. Tag refs neither restore nor save.
Cache off sets `CARGO_INCREMENTAL=0` for the job.
`toolchain` accepts `stable`, `beta`, `nightly`, or a
version; pass a `read-rust-version` output for the
manifest-derived and MSRV legs, which cache under their own
toolchain hash. `sccache: "true"` installs pinned sccache and
compiles through it with the GitHub Actions cache backend
(`RUSTC_WRAPPER`, `SCCACHE_GHA_ENABLED`,
`CARGO_INCREMENTAL=0`). sccache replaces the rust cache in
the one cache pool and requires `cache: "false"`; setting
both fails validation. `linker: mold` or `linker: lld` links
Linux legs with that linker through `RUSTFLAGS`, which
replaces `.cargo/config.toml` rustflags for the job;
`nextest: "true"` installs pinned cargo-nextest. The
`cache-hit` and `shared-key` outputs name the cache result,
and the step summary carries one cache line per job:
`cache rust shared-key=<key> restore=<hit, miss-or-partial,
skipped-tag, skipped-not-run, or off> save=<save-main,
restore-only, save-always, none-tag, or none> ref=<ref>`.
The save field names the policy for the ref; the save itself
runs in the cache action post step, after the summary, so
no saved size is claimed. A `miss-or-partial` restore covers
a partial restore and a full miss alike: the cache action
output does not separate them. On a tag ref `cache-hit` is
empty. A job that runs the shared
check set uses `rust-checks`, which carries the same
toolchain, cache,
sccache, and linker inputs; a job uses one of the two, not
both cache steps.

```yaml
      - uses: geckonia/shared-ci-actions/setup-rust@<full-commit-sha> # v3.0.0
        with:
          toolchain: stable
          components: clippy,rustfmt
```

### `rust-checks`

Runs the shared Rust check set in a fixed order — `fmt`,
`clippy`, `check`, `doc`, `test`, `doctest`, `bench`,
`package` — for the `checks` subset named. The caller checks
out the repository and keeps the matrix (stable, beta, MSRV,
macOS, Windows), job names, timeouts, and repository setup
steps, so required status checks keep their names exactly: a
`rust-macos` job stays `rust-macos`, a `test` job stays `test`.
No reusable workflow is involved, so no check name gains a
caller prefix. With `toolchain` set, the action installs it
(pinned dtolnay/rust-toolchain) and asserts it against
`rustc --version`. The cargo cache is on by default (pinned
Swatinem/rust-cache; tag refs neither restore nor save): one
shared generation per feature scope from the check arguments,
saved only from `main` and saved on failure, with the
`cache-hit` output and the step summary cache line naming
restore and save policy. The beta and MSRV legs set
`cache-restore-only: "true"`. Cache off sets
`CARGO_INCREMENTAL=0` for the job. `sccache` (with
`cache: "false"`; the two never stack), `linker`, and
`test-runner: nextest` carry the `setup-rust`
options; `timings: "true"` passes `--timings` to every
compiling leg whose cargo command accepts it, the assets leg
included (fmt and package reject it) and each leg logs its
duration. On a tag ref, or when the cache step did not run,
the cache summary names the skip and `cache-hit` is empty.
`assets-gen-bin` folds an assets-drift leg into this job
after the checks, reusing the generator build; the standalone
`assets-drift` action keeps its own job shape. Toolchain,
components, and cache booleans validate before the installer
runs. Pass a `read-rust-version` output
as `toolchain` for the manifest-derived and MSRV legs; that
step and any `RUSTUP_TOOLCHAIN` job environment stay in the
calling workflow. Per-check argument inputs carry the
repository scope and features, so a job reproduces its current
commands exactly: `checks: fmt,clippy,test` with
`clippy-args: --all-targets --features gen --locked -- -D warnings`
and `test-args: --locked` is the geectl shape. The
`extra-clippy-args`, `extra-check-args`, and `extra-doc-args`
inputs run a second scoped pass for a feature-gated generator;
`gen-bin` runs the generator tests; `extra-test-args` lines run
further `cargo test` argument lists, validated against a
character allowlist. Doc runs with `-D warnings` appended to the caller `RUSTDOCFLAGS`.
Unknown, empty, or repeated checks fail, and a set-but-ungated
extra leg fails instead of silently not running.

```yaml
      - uses: geckonia/shared-ci-actions/rust-checks@<full-commit-sha> # v3.0.0
        with:
          checks: fmt,clippy,test
```

### `rust-deny`

Runs the cargo-deny policy check with the pinned upstream
prebuilt binary, verified by sha256, on Linux x86_64 runners.
No toolchain install and no Docker image pull. Feature
selection stays with `deny.toml`; `--all-features` passes only
with `all-features: "true"`, for a job that relies on the
cargo-deny-action default today. `audit: "true"` also runs
cargo-audit at the pinned version, installed as a prebuilt
binary; the cargo-deny and cargo-audit pins hold one value
across `rust-deny` and `freshness`, held by the CI pin guard.
The calling job keeps its name, so a
`rust-deny` check stays `rust-deny`.

```yaml
      - uses: geckonia/shared-ci-actions/rust-deny@<full-commit-sha> # v3.0.0
```

### `sign-artifacts`

Detached-signs release artifacts with the pinned GPG signing
subkey: every file the `files` globs name gets an armored `.asc`
beside it. Signing fails closed: a missing key or fingerprint, a
glob matching no file, a fingerprint that is not a usable
signing subkey in the import, and primary secret material in the
import all fail the step. Signing has no opt-out. The private
key secret holds exactly the one pinned signing subkey: export
it with the exact-spec form (`gpg --export-secret-subkeys
<fingerprint>!`), because a plain export carries every subkey
and fails when extra or rotation subkeys exist.

```yaml
      - uses: geckonia/shared-ci-actions/sign-artifacts@<full-commit-sha> # v2.0.0
        with:
          private-key: ${{ secrets.GPG_PRIVATE_KEY }}
          passphrase: ${{ secrets.GPG_PASSPHRASE }}
          fingerprint: ${{ secrets.GPG_SIGNING_FINGERPRINT }}
          files: |
            dist/*.tar.gz
            dist/*.tar.gz.sha256
            dist/SHA256SUMS
```

### `attest-provenance`

Attests build provenance at the pinned
`actions/attest-build-provenance` version, so the pin moves in
one place. The calling job grants `id-token: write` and
`attestations: write` and names the artifacts built by earlier
jobs; files generated in the release job itself (checksums,
signatures) stay out of `subject-path`.

```yaml
      - uses: geckonia/shared-ci-actions/attest-provenance@<full-commit-sha> # v2.0.0
        with:
          subject-path: dist/*.tar.gz
```

A registry subject names the image and its digest instead:

```yaml
      - uses: geckonia/shared-ci-actions/attest-provenance@<full-commit-sha> # v2.0.0
        with:
          subject-name: ghcr.io/geckonia/tool
          subject-digest: ${{ steps.build.outputs.digest }}
          push-to-registry: "true"
```

### `crates-publish`

Publishes crates to crates.io in the named dependency order. A
version already published skips, so a re-run after a partial
publish completes; only a confirmed 404 publishes, and an
unknown registry state fails instead of publishing blind. The
caller supplies the token, from Trusted Publishing
(`rust-lang/crates-io-auth-action`) or a stored secret; the
existence check sends no credential.

Every crate that still needs publishing must ship a license
file in its package: a root `LICENSE`, `LICENCE`, `UNLICENSE`
or `COPYING` file (case-insensitive, optional `-._` suffix
such as `LICENSE-MIT`) or a file under `LICENSES/`;
`LICENCES/` is not accepted, and a workspace-root license
does not reach member crates. All crates are checked before
any publish, so one license-less crate stops the whole batch
with nothing published; a version already on crates.io skips
the check, so a partial-publish re-run still completes.
Packaging flags in `publish-args` that `cargo package`
shares (`--allow-dirty`, `--locked`, `--features`, ...) also
reach that license preflight; publish-only flags do not.
Package-selection flags (`-p`/`--package`, `--workspace`,
`--exclude`) refuse: the `crates` input owns selection, so
`publish-args` cannot publish a crate the preflight never
checked. An unknown flag refuses.

```yaml
      - uses: geckonia/shared-ci-actions/crates-publish@<full-commit-sha> # v2.0.0
        with:
          crates: |
            tool-core
            tool
          version: ${{ needs.check-version.outputs.version }}
          token: ${{ steps.auth.outputs.token }}
```

### `pat-check`

Verifies a fine-grained PAT authenticates, carries push
permission, and carries pull-requests write, without creating
anything: the write scope is probed with a head that cannot be a
branch, so validation can never pass and no PR is created.
`lockfile-refresh` and `pin-bump` run it before mutating; the
token-gate workflows that guard a secret-bearing workflow file
use it directly.

```yaml
      - uses: geckonia/shared-ci-actions/pat-check@<full-commit-sha> # v2.0.0
        with:
          token: ${{ secrets.LOCKFILE_REFRESH_PAT }}
```

### `check-version`

Derives the release version from the input or the tag ref and
asserts the Cargo manifest carries it, parsing with `tomllib`
the way cargo reads it. `inherit-members` names member
manifests that must inherit the workspace version; a literal
version beside the workspace one fails instead of diverging.
A prerelease tag (`v1.2.3-rc.1`) asserts the manifest carries
the base version or the full prerelease version, and the
`version` output carries the full prerelease version.

The tag commit must tip the base branch (`require-main-tip`,
on by default), so a matching-version tag on a stale commit
never publishes.

```yaml
      - uses: geckonia/shared-ci-actions/check-version@<full-commit-sha> # v2.0.0
        id: version
        with:
          token: ${{ github.token }}
          repository: ${{ github.repository }}
          sha: ${{ github.sha }}
```

### `pin-bump`

Bumps a pinned upstream tag: finds the latest matching tag of
the upstream repository, resolves its commit (peeling annotated
tags), and when it differs from the pin the consuming
repository `current-command` prints, runs `update-command` with
`LATEST`, `CURRENT`, `SHA` and `UPSTREAM` set, stages only
`paths`, and opens or updates the bump PR with the PAT. The
calling workflow keeps the schedule, concurrency,
`contents: read`, and the checkout.

```yaml
      - uses: geckonia/shared-ci-actions/pin-bump@<full-commit-sha> # v2.0.0
        with:
          token: ${{ secrets.SKILL_TAG_BUMP_PAT }}
          token-name: SKILL_TAG_BUMP_PAT
          upstream: openSUSE/openSUSE-packaging-skill
          current-command: sed -n 's/^ARG PACKAGING_SKILL_TAG=//p' Dockerfile
          update-command: sed -i.bak "s/$CURRENT/$LATEST/g" Dockerfile && rm -f Dockerfile.bak
          paths: Dockerfile
          branch: skill-tag-bump
```

### `toolchain-drift`

Fails when the Dockerfile Rust image tag drifts from the
`rust-toolchain.toml` channel; a variant suffix (`1.96.1-slim`)
compares by its version part. A build stage that installs the
compiler itself (an openSUSE base plus rustup) instead names
the version in a plain `ARG RUST_VERSION=x.y.z` pin scoped to
its stage, compared the same way; a global pin before the
first `FROM` counts only when a stage redeclares it bare,
since a stage does not inherit a global `ARG` on its own.
The pin name (the `arg` input, a plain identifier) matches
by exact, case-sensitive assignment key: a longer key, the
name inside a value, and a differently cased key are other
variables. Any other assignment of the exact key (lowercase
or indented `ARG` with a value, `ENV` in either separator
form, a quoted key or value, a multi-assignment line, a bare
`ARG` naming no version, an `ONBUILD` assignment running as
a trigger in a child build) fails: it would override or hide
the plain pin at build time. An expandable assignment key
(`ENV ${PIN_KEY}=...` in either `ENV` form, or in `ARG`)
fails the same way: the builder expands keys as well as
values, so the key it assigns cannot be checked exactly;
expansions in values stay allowed. An overlong `ARG`/`ENV`
assignment line fails before tokenization. `ONBUILD COPY
--from` and `ONBUILD RUN --mount` `from=` fail the same way:
they resolve in the child build, not against parent stages.
An image flag in leading flag position fails on every
instruction that parses leading flags, `CMD`/`ENTRYPOINT`
and the `CMD` of a `HEALTHCHECK` included; literal text
after the first operand stays allowed.
A token-split plain pin (`ARG RUST_VER\` + `SION=x.y.z`)
compares by its joined exact value. An untagged or digest-only
`FROM` naming the image fails: it names no comparable tag. A
`FROM` ref containing a build argument fails naming the ref:
the image it resolves to cannot be checked. A build argument
in `--platform` names no image and stays allowed. Only a
plain Dockerfile form is checked. A byte order mark,
whitespace other than space or tab where it separates tokens,
a blank or comment line inside a continuation, an escaped
backslash at the end of a line, a `FROM` split across a
continuation, a `FROM` line outside the plain
`FROM [--platform=<value>] <ref> [AS <stage>]` shape, and a
non-backslash `escape` directive in the leading directive
block fail naming the construct. An `escape` line after a
blank line, a plain comment, or an instruction is a plain
comment, so the backslash escape applies.

```yaml
      - uses: geckonia/shared-ci-actions/toolchain-drift@<full-commit-sha> # v2.0.0
```

### `cache-prune`

Deletes superseded Actions cache generations, keeping the
newest entry per key prefix, ref, and cache version (the
trailing hash segment groups generations; another ref's or
version's newest is never superseded by this one's).
`limit` lists 1000 entries by default, and a list that stops
at the limit warns that older generations were not grouped.
The calling workflow keeps the schedule and `actions: write`.

```yaml
      - uses: geckonia/shared-ci-actions/cache-prune@<full-commit-sha> # v3.0.0
        with:
          token: ${{ github.token }}
```

### `cache-audit`

Reports the Actions cache pool for the calling repository in
the log and the step summary: pool size against the budget
(`budget-gb`, default 10, the default Actions cache limit),
entries and size by cache class (rust, docker, sccache,
apt-dod, other) and by ref class (main, pull, tag,
other-branch), stale entries not accessed in `stale-days`
(default 7), the top key prefixes with generation hashes
stripped, and the largest entries with creation and
last-access dates. Key classification is a bounded heuristic
over the key shapes the shared actions and buildx emit; an
unrecognized key reports as other. A list that stops at
`limit` (default 1000) reports the pool total as a lower
bound. Over budget warns; `fail-over-budget: "true"` fails
the step after the report lands. The audit is read-only and
never deletes: `cache-prune` owns deletion. The calling
workflow keeps the schedule and `actions: read`;
`templates/cache-audit.yml` is the weekly workflow template
to copy in, with the cron staggered per repository. Its
concurrency group carries `queue: max`, so a manual
dispatch queues behind a pending weekly run instead of
replacing it. The `pool-bytes`, `pool-percent`, and
`over-budget` outputs carry the headline numbers.

```yaml
      - uses: geckonia/shared-ci-actions/cache-audit@<full-commit-sha> # v3.0.0
        with:
          token: ${{ github.token }}
```

## Cache pool budget

One cache pool serves each repository, 10 GB by default.
The rust cache, the container layer cache, sccache, and
apt and download caches all draw on the same pool; over the
limit, GitHub evicts the least recently used entries, and a
generation a job restored yesterday is gone without any job
failing. The per-job summary cache line and the weekly
`cache-audit` report make the pool observable: who restored,
who may save, and which class and ref class hold the bytes.
A pull share of the pool names save steps running on pull
refs, where the entries serve no other branch. A stale share
names generations no job restores. Raising the limit is a
paid per-gigabyte decision and takes audit evidence: pool
over budget with small stale and pull shares and restore
hits on the saving legs.

Who may save, by leg:

| Leg | Restore | Save |
|---|---|---|
| `main`, stable, Linux/macOS/Windows | yes | yes, one generation per operating system, toolchain, and feature scope |
| pull request | yes | no: `cache-save-if-main` defaults true, so pull legs are restore-only |
| beta, MSRV | yes | no: `cache-restore-only: "true"`; the toolchain hash names a separate generation, and the check still runs in full on a partial restore |
| container layer cache | yes, by scope | export from `main` only; pull builds restore the scope and do not export |
| apt and download caches | yes | one job on `main` saves; every other job restores or sets no cache step |
| sccache | per object | per object, and only with `cache: "false"`: sccache replaces the rust cache, never stacks with it |
| tag ref | no | no |
| repeat `setup-rust` or `rust-checks` call in one job | no | no: `cache: "false"` on the repeat |

A beta or MSRV leg opts back into saving with
`cache-save-if-main: "true"` and no `cache-restore-only`
when the audit shows pool headroom and the leg sits on the
critical path; the trade is one more saved generation per
feature scope. A repository whose container job runs only on
pull requests opts the layer cache back into exporting
there, accepting pull-ref entries in the pool.

### `mutants`

Installs pinned cargo-mutants as a prebuilt binary and runs
one shard over the named scope files, or over the Rust files
changed against `diff-base` in the `working-directory`
subtree (intersected with `files` when both name a scope; no
changed Rust file in scope is a no-op success with result
`no-scope`, and install and cache are skipped). The cargo
cache is on by default with the shared generation. The VCS
directory is copied into the scratch tree by default
(`copy-vcs` true): cargo-mutants otherwise copies without
`.git`, and a suite that reads the checkout repository
(`git worktree add HEAD`) fails the unmutated baseline, so
every shard verdict is garbage; `copy-vcs: "false"` opts out
for a `.git` too large to copy per shard, and `args` must not
name `--copy-vcs`. The input wins over `copy_vcs` in
`.cargo/mutants.toml`: the flag is always passed, so a config
`copy_vcs = false` takes effect only with the input set false.
The copy is of the workspace root, so a `.git` above the
workspace root is not copied. An empty
`cache`, and `cache-shared-key` or `cache-workspaces` set with
`cache` false or empty with `cache` true, fail validation. Budget
caps bound the spend: `max-shards` (default 16) caps the
shard count, `max-mutants` (default 12) caps the mutants
in this shard from the shard list count, and
`budget-minutes` (default 45) caps the shard wall clock
(GNU timeout -- coreutils `timeout`, `gtimeout` or
`gnutimeout`, verified in validate for a run scope, TERM at
the budget and KILL after a grace; the caller job timeout
bounds the rest; a no-scope diff needs no timeout). The defaults size
a shard to finish: at the measured 80-150 seconds a mutant
on a large suite, 12 mutants plus the unmutated baseline
complete inside 45 minutes. A run over a cap fails with
result `budget-exceeded` and that named, before or instead
of spending without signal, and an empty cap fails
validation -- there is no uncapped setting, so a larger
run raises the caps explicitly and names its budget. With
`rotate-slice: "true"` and a `rotation` index (the template
passes the workflow run number), a scope over the
shards x `max-mutants` budget instead runs a rotating
window: the scope splits into virtual shards of at most
`max-mutants`, each run takes the next window of them, and
an oversized scope file is covered over successive runs
rather than failing the cap every week. The index stays
consecutive across rotating runs: every run of the template
workflow rotates, and a non-rotating trigger in the same
workflow consumes run numbers and repeats windows, so it
belongs in a separate workflow. The `rotation` and `window`
outputs name the applied slice and stay empty when the
whole scope ran. Name a pool well
over the budget so every window fills it; an undersized
scope is named in the summary, because the per-shard
baseline build otherwise dominates the spend. The cap still
refuses a listed share over `max-mutants`. Rotation does
not combine with `diff-base` or an `--in-diff`/`-D` args
token: a diff scope runs whole or the cap refuses it. The
calling workflow keeps schedule, matrix and timeout;
`templates/mutants.yml` is the scheduled shape: 8 shards
at `max-parallel: 2` and a 60-minute job timeout plus a
report job at up to 10 minutes, a named 490
runner-minutes a week (manual runs spend outside that
figure), a rotating slice at the budget, and 7-day artifact
retention for the counts and the per-mutant logs. The
parallel cap is separate from the spend cap: the
organisation has 20 hosted runners in total, so an
uncapped matrix starves pull-request CI however small
each shard is; two parallel shards hold a scheduled run
to a tenth of the organisation, as four waves over up to
about four hours. Scheduled runs stagger one repository
per night (UTC): rpmcrab Monday 02:17, bugwarden Tuesday
02:23, freshcrab Wednesday 02:29, geectl Thursday 02:37,
buildcrab Friday 02:43, ruprogress-mcp Saturday 02:53,
Sunday free for a manual re-run, so scheduled mutants
never stack across repositories. Scheduled and manual runs
share one concurrency group on main with `queue: max`, so
a dispatch queues behind a pending weekly run instead of
replacing it; `cancel-in-progress: false` alone protects
only the running run. The scheduled scope is
a rotating slice of at most 8 x 12 mutants a run, the
window advancing each run and the files list rotated as
slices go green; an exhaustive whole-workspace run over
thousands of mutants does not fit hosted runners at this
concurrency and belongs on local or self-hosted capacity,
never in a widened scheduled matrix. There is one shared
cache generation per repository and no per-shard cache
entry: the 10 GB per-repository cache pool is already at
its limit in most repositories, and per-shard saves only
evict entries pull-request CI restores. It pairs mutants with
`setup-rust` from the same v3.0.0 release: setup-rust
owns the cargo cache, so the template sets `cache: "false"`.
Cache saves happen on main only, in setup-rust by its
cache-save-if-main default and in the mutants cache alike;
other branch refs restore only and tag refs neither
restore nor save. A pull request run is a separate workflow
file, never a trigger on the scheduled one: its runs would
consume the scheduled workflow's run numbers without
rotating and repeat windows. It checks out with
`fetch-depth: 0`, passes
`diff-base: ${{ github.event.pull_request.base.sha }}` so the
base commit is present and the scope is the changed Rust
files, and leaves rotation off with no rotation index:
rotation refuses a diff scope, and a rotation index with
rotation off refuses too. The step summary opens with the
per-file `--list` counts (the total for a whole-workspace run)
and closes with the verdict: counts, and the missed, timeout
and unviable lists. The scope total is the combined `--list`
count over the whole scope, cross-checked against the
per-file sum (a second combined enumeration for a
whole-workspace scope); a disagreement recounts once and a persistent
one fails the shard before it runs, so a miscount cannot
size a window no other shard computes. The exit code keeps cargo-mutants'
distinction — 2 a mutant survived, 3 one timed out, 4 the
unmutated tests failed, anything else cargo-mutants itself
failed — and the `result` output (`caught`, `survivors`,
`timeouts`, `survivors-and-timeouts`, `baseline-failed`,
`tool-failed`, `no-scope`, `budget-exceeded`) plus `exit-code`, `caught`, `missed`, `timeout`
and `unviable` read the outcome counts, so a timeout never
hides a survivor behind it. The `rotation` and `window`
outputs name the applied slice window and stay empty when
the whole scope ran, so whole-scope counts are never read
as a slice. On a completed run the outcome
counts must add up to the shard list count; zero, short, or
over counts are `tool-failed`, never `caught`. `args` must not name the shard,
scope, output, copy-vcs or directory (`--shard`, `--file`/`-f`,
`--output`/`-o`, `--dir`/`-d`), a mode that runs no tests
(`--list`, `--list-files`, `--iterate`, `--check`), a meta
flag (`--help`, `--version`, `--completions`, `--emit-schema`,
`--Zmutate-file`), a bare `--`, a positional token, a trailing
flag missing its value, or a flag outside the pinned
cargo-mutants flag table; the inputs own the first set, and
version and table bump together.

The template uploads each shard's outcome counts as an
artifact on every run, carrying the applied `rotation` and
`window` lines only when a slice window was selected. On a
scheduled run its report job sums the counts and maintains
one tracking issue titled `mutants: scheduled run failing`
with the `mutants` label: a failing run (a job result other
than success, missed or timeout counts above zero, a shard
result other than `caught` or `no-scope`, or count files
missing or malformed) opens the issue or updates it with
the run link, job result, counts and per-shard results --
a cap refusal names `budget-exceeded` there beside its zero
counts. The issue body carries the latest report and the
unresolved virtual shards: a failing virtual shard stays
unresolved until that shard runs clean, so a clean window
never closes the issue for a survivor in another window.
Clean coverage accumulates beside the unresolved set, and
a whole-scope clean run or a full clean tile of one
slicing clears every entry and closes it, including
entries an earlier slicing stranded. A failing whole-scope
run and counts whose window cannot be identified stay
unresolved until then or a manual close. Pull request and manual runs
update no issue. The report job is the only job with
`issues: write`; it checks out shared-ci-actions at the
same release pin to run `mutants/report.sh`. The shard
count is coupled in three places that must agree: the
matrix list, the mutants `shards` input, and the report
job's `MUTANTS_REPORT_EXPECTED_SHARDS`, so resize all three
together. One scheduled mutants workflow per repository
keeps the single tracking issue.

```yaml
      - uses: geckonia/shared-ci-actions/mutants@<full-commit-sha> # v3.0.0
        with:
          shard: ${{ matrix.shard }}
          shards: "8"
          files: |
            src/lib.rs
```

### `dependabot-automerge`

Dependabot auto-merge policy in `enable` and `revoke` modes:
the PR itself must be Dependabot's own, same-repository,
open, and not a draft, minor/patch only,
`excluded-dependencies` never (matched case-insensitively),
human commits never, the enable bound to the checked head
commit, and a stale flag cleared when eligibility flips. The
calling workflow keeps the `pull_request_target` trigger, the
fetch-metadata job, and per-job permissions so the
merge-capable token stays out of the metadata job. The enable
step also guards on the actor:

```yaml
      - if: github.actor == 'dependabot[bot]'
        uses: geckonia/shared-ci-actions/dependabot-automerge@<full-commit-sha> # v2.0.0
        with:
          mode: enable
          token: ${{ github.token }}
          pr-number: ${{ github.event.pull_request.number }}
          dependencies-json: ${{ needs.metadata.outputs.deps }}
          excluded-dependencies: rmcp
```

### `release-package`

Packages one build leg on a macOS or Linux runner: an
optional `build-command` (with
`TARGET` and `VERSION` set), then the named binaries and files
into `<name>-<version>-<target>.tar.gz` with a per-asset
`.sha256`. The Windows `.exe` suffix follows the target.
`layout: nested` puts the files under a
`<name>-<version>-<target>` directory instead of the tarball
root. A missing binary or file fails. Tar entry names hold no
colon or comma and no reserved Windows device name (`CON`,
`aux.txt`), hidden components fail, and empty files and
nested directories fail: entries extract on Windows too.
`version-prefix: v` names the tarball
`name-v<version>-<target>.tar.gz`. The tarball and its
`.sha256` land in the working directory; the `asset` output
names the tarball. The example is a matrix leg with `target`
set; a host leg leaves `target` empty and drops `--target`
from the build command. The matrix, runner pins, toolchain
install, and artifact upload stay in the calling workflow.

```yaml
      - id: package
        uses: geckonia/shared-ci-actions/release-package@<full-commit-sha> # v2.0.0
        with:
          name: tool
          version: ${{ needs.check-version.outputs.version }}
          target: ${{ matrix.target }}
          binaries: tool
          build-command: cargo build --release --locked --target "$TARGET"
```

### `release-checksums`

Writes the combined `SHA256SUMS` for the downloaded assets and
verifies it. `expected-count` asserts the exact asset count, so
a skipped build leg never publishes a partial release. Runs
before `sign-artifacts` and `release-publish`, in that order:
signing and attestation failures leave nothing published.

```yaml
      - uses: geckonia/shared-ci-actions/release-checksums@<full-commit-sha> # v2.0.0
        with:
          expected-count: "3"
```

### `release-publish`

Attests the signed assets and creates or
recovers the GitHub release with them. Assets ride the create
call, the only sequence an immutable release accepts. The
minted attestation bundle verifies against the validated
bytes at the tag ref (`refs/tags/<tag>`) and the run commit
before anything mutates, so the calling workflow runs from
the tag ref. Undraft resolves the tag to its current commit,
peeling annotated tags, and pins that digest too; every
mutating path re-resolves the tag immediately before
mutating, so a force-moved tag fails. A
published release with the exact intended asset set and
digests is left alone in every mode after verification
(immutability is the repository setting; a mutable exact set
is digest-checked on every rerun), a draft
is updated in place in draft
mode or recreated in publish mode, a mutable asset-less
leftover is recreated, and any other published set fails. `mode: draft` creates a draft and
`mode: undraft` publishes it, for a crates.io publish between
the two; undraft verifies the draft signatures, checksum
coverage, and attestation for every primary asset before
publishing. The release stays untitled unless `title` is set,
and a created or recovered release body is the
GitHub-generated notes: draft recovery overwrites a
hand-edited draft body with generated notes, and no
custom-notes input exists. Undraft and an exact published
release leave the body as it stands.
`SHA256SUMS` is required in the asset set and must cover
exactly the primary assets with matching digests; per-asset
`.sha256` files are validated when present.
`subject-path` names every primary asset, deb and rpm
packages included, not only tarballs.
Publish bundle verification pins the repository, tag ref, and
run commit; the bundle is minted by the same job's attest
step, so no signer workflow is pinned on that path. Undraft attestation
verification pins the repository and the tag ref
(`refs/tags/<tag>`); `signer-workflow` pins the signing
workflow identity as well. A draft attested from a branch ref
does not undraft.
Asset basenames use only letters, digits, dot, underscore,
plus, and dash, with no leading dot or dash and no reserved
Windows device stem (`aux.tar.gz`): GitHub renames other
characters on upload, and Windows cannot save a device name. Asset paths hold no `#`: gh reads
it as label syntax. Release paths hold no whitespace:
attestation `subject-path` cannot name a spaced path.
Prereleases never become the latest release; a stable
release follows GitHub's latest determination. Without
`signer-workflow`, undraft attestation
verification pins the repository and tag ref only: any
workflow run at the tag ref attesting the same digest passes.
Signing and attestation are standard for every consumer:
a `.asc` beside every asset and attestation are both
required, fail-closed, with no opt-out. The pinned signing
subkey is Ed25519, RSA of at least 3072 bits, or ECDSA of at
least 256 bits. Duplicate exact `assets` entries sign and
publish once; duplicate `subject-path` entries fail. `gpg-public-key`
holds exactly one key, the pinned signing subkey's primary;
a keyring export fails. A public key is not secret material:
provision it as a repository variable, not a secret. Signatures verify only while the
pinned subkey is unexpired and unrevoked, so a draft undrafts
before subkey expiry or rotation. `subject-path` must
name exactly the primary assets. Checksums and signing run before this action in the calling
job (`release-checksums`, then `sign-artifacts`): a signature
added after publication cannot join an immutable release.

```yaml
      - uses: geckonia/shared-ci-actions/release-publish@<full-commit-sha> # v2.0.0
        with:
          token: ${{ github.token }}
          tag: ${{ github.ref_name }}
          repository: ${{ github.repository }}
          subject-path: dist/*.tar.gz
          gpg-public-key: ${{ vars.GPG_PUBLIC_KEY }}
          gpg-signing-fingerprint: ${{ secrets.GPG_SIGNING_FINGERPRINT }}
```

Draft, then undraft after the crates.io publish between them.
`expected-count` is the total draft asset count, signatures,
per-asset checksums, and `SHA256SUMS` included:

```yaml
      - uses: geckonia/shared-ci-actions/release-publish@<full-commit-sha> # v2.0.0
        with:
          token: ${{ github.token }}
          tag: ${{ github.ref_name }}
          repository: ${{ github.repository }}
          mode: draft
          subject-path: dist/*.tar.gz
          gpg-public-key: ${{ vars.GPG_PUBLIC_KEY }}
          gpg-signing-fingerprint: ${{ secrets.GPG_SIGNING_FINGERPRINT }}
      # A crates-publish step or job runs between draft and undraft.
      - uses: geckonia/shared-ci-actions/release-publish@<full-commit-sha> # v2.0.0
        with:
          token: ${{ github.token }}
          tag: ${{ github.ref_name }}
          repository: ${{ github.repository }}
          mode: undraft
          expected-count: "12"
          gpg-public-key: ${{ vars.GPG_PUBLIC_KEY }}
          gpg-signing-fingerprint: ${{ secrets.GPG_SIGNING_FINGERPRINT }}
```

### `paths-filter` and `gate`

`paths-filter` classifies the diff against a base ref as
docs-only or code. The default documentation set is Markdown
and reStructuredText files, license and notice files, and
GitHub issue and pull request templates; workflow files are
code. A directory name alone never classifies, so source under a
`docs` module is code and an unlisted file type under `docs/`
runs the gated job. An all-zero base
classifies as code and an unresolvable base fails, so a
gating mistake runs heavy jobs
instead of skipping them. Heavy jobs gate on the `code`
output; an always-run `gate` job needs them, aggregates their
results (`success` and `skipped` pass, `failure` and
`cancelled` and `abandoned` fail), and carries the required status check name,
so a documentation-only change leaves no required check
pending. A leg whose runner may never acquire the job (the
macOS leg in the template) is `continue-on-error`, publishes
its checks outcome as a job output, and aggregates through
the gate `infra-results` input as `name=result:outcome`: a
checks outcome of `failure` fails the gate, a success result
with a skipped or empty outcome fails it too (the runner
acquired the job but the checks never ran), and a cancelled or
abandoned result or a cancelled outcome passes with a warning naming
the leg, so runner capacity cancelling the job before any
step runs does not fail the workflow and a real checks
failure still does. The plain results list names every other
needed job explicitly; a job added to `needs` without a
results entry is ungated. The gate job, not the leg, carries
the required status check name for such a leg. Live and end-to-end jobs stay unconditional and do
not consume the paths-filter output. The checkout needs full
history for the diff base. `templates/rust-ci.yml` is the
whole shape with timeout defaults: the lint checks run in
the one lint job, and cargo-deny plus the assets-drift leg
run in the test job instead of separate jobs. Draft pull
requests run the changes, lint, test, and gate jobs; the
msrv, macOS, and Windows legs skip until ready_for_review
re-triggers the full matrix, and the gate reports under a
draft-suffixed name so a draft run never passes the
required check. Branch pushes, main included, cancel the
superseded run on the same ref; scheduled and tag runs get
a per-run group and never cancel.
`templates/codeql.yml` is the CodeQL shape: the analyze jobs carry the required check
names directly, the rust job runs with its scan steps
skipped on a documentation-only pull request so the
required check still reports, both jobs skip draft pull
requests without reporting under the required names until
ready_for_review re-triggers them,
and push and weekly runs scan both languages. Its
concurrency cancels superseded pull request and branch
runs, main included; scheduled and tag runs get a per-run
group and never cancel.
Adoption keeps the repository query suite and schedule and
sets the plain name in each analyze job name expression to
the exact required context.

```yaml
      - id: filter
        uses: geckonia/shared-ci-actions/paths-filter@<full-commit-sha> # v3.0.0
```

### `lint`

Runs actionlint with shellcheck, typos, narration-check, and
dependency-review in one job instead of one runner per check.
Every selected check runs, after an installer or input
validator failure too; the job fails at the end naming each
failed step, installer and validators included, so one
failure does not mask the rest. The typos and
dependency-review config paths resolve at the checkout root,
where their checks run, and validate only when their check is
selected.
Dependency review runs on pull request events only and
reports a skip on other events. The narration scan needs a
full-history checkout. The actionlint install needs a Linux
x86_64 runner; other platforms fail that check while the
other selected checks still run. The standalone
`actionlint`, `typos`, `narration-check`, and
`dependency-review` actions keep their own job shapes for
repositories that keep separate required checks; the pins
repeat in `lint` and the CI pin guard checks each copy
complete, counts every occurrence so an incomplete copy
fails, and holds the copies to one value.

```yaml
      - uses: geckonia/shared-ci-actions/lint@<full-commit-sha> # v3.0.0
        with:
          shellcheck-globs: "scripts/*.sh"
```

The same checks run locally against a consumer checkout with
`lint/local-lint.sh` from a checkout of this repository, so a
local gate covers the narration and actionlint legs a
format/clippy/typos/shellcheck gate misses. Flags and
`INPUT_*` environment variables mirror the action inputs and
defaults (`--help` lists them); run from the consumer
checkout root, or name it with `--working-directory`, passing
the inputs the consumer lint workflow passes:

```sh
bash ../shared-ci-actions/lint/local-lint.sh \
  --shellcheck-globs 'scripts/*.sh .github/workflows/*.sh' \
  --narration-allowlist-file .narration-allowlist \
  --dependency-review-fail-on-severity high
```

actionlint and narration run in the working directory; typos
and the input validators run at the checkout root, the git
top level of the working directory, where their config paths
resolve, so a working directory in a subdirectory resolves
them at the enclosing checkout top level. When the git
lookup fails the diagnostic is reported and the working
directory is the root. Every selected check runs and the
result names each failed leg.
dependency-review reads the GitHub pull-request dependency
graph, so locally it validates its inputs and reports a
named skip, and the exit status reflects the local legs. A
missing tool (`actionlint`, `shellcheck`, `typos`,
`python3`) fails its leg naming the tool and the install
remedy; a missing `git` fails the narration leg and, for
the typos and dependency-review legs, names the remedy and
treats the working directory as the checkout root. A blank
`--typos-files` and an empty `--working-directory` fail.
Recursive `shellcheck-globs` and `typos-files` patterns
need bash 4 globstar: under stock macOS `/bin/bash` 3.2
those legs fail naming the pattern and the other legs still
run. Local tool versions are the installed ones, unpinned;
CI pins actionlint 1.7.12 and typos 1.53.0, so a local pass
with other versions is not the CI verdict.

### `docker-build`

Builds a container image with buildx and the GitHub Actions
layer cache under one `cache-scope` per image, so layers
restore across runs instead of recompiling in the image
build. `cache-mode: max` (the default) exports every
intermediate layer, which is what makes a multi-stage builder
stage reusable; `min` exports only the final image layers
and spends less of the shared cache pool. Only `main`
exports the layer cache (`cache-save-if-main`, default
true): pull builds do not export, so pull-ref entries do
not spend the shared cache pool; a job that runs only on
pull requests sets it false.
`cache-write: "false"` exports nothing on any ref, for a
job that never owns the cache generation.
`cache-restore: "false"` builds without `cache-from`, off
restored build state; a workflow that also runs on tags
passes `cache-restore: ${{ !startsWith(github.ref, 'refs/tags/') }}`
so a tag run re-verifies the release cold, the same rule
the rust cache follows. A cache
export failure never fails the build. The step summary
carries one cache line per build naming the scope, mode,
restore, export policy, build outcome, and ref; buildx
reports no cache hit output, so no hit is claimed.
`load: "true"` exports the image to the local daemon so
smoke steps in the calling job can run it; it requires
`tags`, one platform, and `push: "false"`. The calling job
keeps registry login; `push: "true"` requires `tags`, and an
explicitly empty `push`, `load`, `provenance`, `cache-scope`,
`cache-mode`, `cache-write`, `cache-restore`,
`cache-save-if-main`, or `context` fails instead of taking
the default.
`templates/docker.yml` is the whole shape; its pull request
trigger is not paths-filtered, so a source change that breaks
the image build builds on the pull request; draft pull
requests skip it without reporting under the required
name until ready_for_review re-triggers it. The rust
template stable legs restore the cargo cache and only main
saves it; the MSRV leg restores and never saves.

```yaml
      - uses: geckonia/shared-ci-actions/docker-build@<full-commit-sha> # v3.0.0
        with:
          context: .
          tags: example/tool:smoke
          cache-scope: tool
          cache-save-if-main: "true"
          load: "true"
```

### `image-refresh` workflow

Reusable workflow (`.github/workflows/image-refresh.yml`)
rebuilding the latest release image when a base image
moves. The calling repository schedules it daily; the
check resolves the latest release tag, reads the
Dockerfile at that tag, and resolves every external
`FROM` base to its current digest. The published version
image carries those digests in the
`dev.geckonia.base-digests` label. An exact match is a
no-op: same label on every platform child, platform set
matching the matrix (a single-platform manifest matches a
one-entry matrix), one embedded attestation descriptor per
platform in an index, a verified GitHub attestation, and
`latest` naming the same digest when enabled. Anything
else rebuilds from the release tag with digest pins
rewritten in the runner only, per architecture on native
runners: a missing image or label, a digest difference, or
a published shape failing those checks is repaired by the
same rebuild. The manifest is staged under the reserved
`refresh-staging` tag, attested and verified, and only
then promoted to the version tag (and `latest`, unless
disabled). The staging tag persists after promotion and
can point to an unverified manifest after a failed run;
consumers must not use it. The
version never changes; only the base layers move.

```yaml
name: image-refresh
on:
  schedule:
    - cron: "23 4 * * *"
  workflow_dispatch:
permissions:
  contents: read
  packages: write
  id-token: write
  attestations: write
concurrency:
  group: image-publish
  cancel-in-progress: false
  queue: max
jobs:
  refresh:
    uses: geckonia/shared-ci-actions/.github/workflows/image-refresh.yml@<full-commit-sha> # v3.6.0
    with:
      image: ghcr.io/geckonia/tool
```

Inputs: `image` (required, bare ghcr.io name),
`dockerfile` (default `Dockerfile`, repository-root
relative), `context` (default `.`, a directory inside the release
tree), `matrix` (JSON
runner/platform array, default native amd64 and arm64),
`strip-v` (default false; set when the image tag drops
the release tag v), `latest` (default true),
`version-build-arg` (default false; passes
`VERSION=<version>`), and `check-command` (default empty;
shell command run per architecture against the pushed
digest, `IMAGE` and `VERSION` set, before the manifest
publishes — the release image checks belong here, and a
failure keeps the version tag on the previous digest).
Each architecture digest, its platform child digest, and
the manifest digest are attested and verified, so a
single-platform pull verifies as well as the manifest. The caller concurrency group is
the group its release publisher uses, with
`cancel-in-progress: false` and `queue: max`, so a
refresh and a release never publish at the same time.
Only exact `FROM <ref>` and
`FROM <ref> AS <stage>` lines are modelled, and the
ref needs an explicit tag; any other `FROM` shape
fails the check instead of refreshing partially.

### `maintenance` workflow

Reusable workflow (`.github/workflows/maintenance.yml`)
running the weekly maintenance jobs in one scheduled run:
`freshness`, `lockfile-refresh`, `toolchain-pin`, upstream
`pin-bump` entries, and a repository `command-bump`. The
jobs are independent, with no `needs` between them, so one
job failing does not skip or cancel the others and the run
conclusion is the one failure signal. The calling
repository schedules it once, weekly, in one concurrency
group with `queue: max`, serializing whole runs of one
caller. The `lockfile-refresh` and `pin-bump` jobs also
hold concurrency groups keyed by automation branch, so
two callers, or two pin entries naming one branch, queue
instead of racing that branch; the `command-bump` branch
is command-owned, so its group is keyed by caller
workflow alone. Every job checks out the
calling repository with no persisted credentials, then
checks out this repository at the pinned workflow commit
into `.shared-ci-actions` and runs the composite actions
from there, so the workflow and the actions move at one
version. The `.shared-ci-actions` path is reserved in the
calling checkout and excluded from git status, so the
write actions judge the calling tree alone. The
`freshness` and `lockfile-refresh` jobs run at the
calling repository root: the Cargo project and its
`Cargo.lock` sit there, with no working-directory input,
and the lockfile refresh branch is fixed as
`lockfile-refresh`, so a refresh branch or PR under
another name is not reused. The `toolchain-pin` job
scans the calling repository `.github/workflows` files
only, with no files input, and requires a
`dtolnay/rust-toolchain` pin in one of them; a caller
whose workflows carry no such pin, for example one built
from the `rust-ci` template alone, sets
`enable-toolchain-pin: false`. The dtolnay pin inside
`setup-rust` is not a second pin in the calling files.
Writes authenticate with the `automation-token` secret,
a fine-grained PAT with contents and pull-requests
write on the calling repository, and `token-name` names
the caller secret in error messages; set it to the
secret actually mapped, for example `PIN_BUMP_PAT` for a
pin-only caller, rather than the `LOCKFILE_REFRESH_PAT`
default. The secret is required even when every write
job is disabled: a read-only caller maps `github.token`
as a dummy, and `pat-check` rejects that token if a
write job is enabled with it still mapped.
`GITHUB_TOKEN` stays `contents: read`.
`templates/maintenance.yml` is the caller template, with
one commented example per input shape.

```yaml
name: maintenance
on:
  schedule:
    - cron: "17 5 * * 1"
  workflow_dispatch:
permissions:
  contents: read
concurrency:
  group: ${{ github.workflow }}
  cancel-in-progress: false
  queue: max
jobs:
  maintenance:
    uses: geckonia/shared-ci-actions/.github/workflows/maintenance.yml@<full-commit-sha> # v3.7.0
    with:
      token-name: LOCKFILE_REFRESH_PAT
    secrets:
      automation-token: ${{ secrets.LOCKFILE_REFRESH_PAT }}
```

Inputs: `enable-freshness`, `enable-lockfile-refresh`,
`enable-toolchain-pin`, `enable-pin-bump`, and
`enable-command-bump` (all default true; the pin-bump job
also needs a non-empty `pins`, and the command-bump job a
set `bump-command`), `token-name` (default
`LOCKFILE_REFRESH_PAT`), `rust-toolchain` (default
`stable`, for the freshness and lockfile-refresh jobs),
`rust-version-manifest` (default empty; when set, the
toolchain is read from the manifest `rust-version` with
`read-rust-version` instead), `lockfile-rust-toolchain`
(default empty; overrides the lockfile-refresh toolchain
alone), `freshness-checks` and `freshness-deny-args` (the
`freshness` action inputs), `freshness-cache` (default
true; the shared cargo cache in the freshness job),
`freshness-extra-command` (default empty; a shell command
run after the freshness action, for repository pin checks,
skipped when freshness fails), `lockfile-title` (default
`chore(deps): refresh Cargo.lock`), `lockfile-auto-merge`
(default false), `toolchain-pin-max-age-days` (default
`45`; zero is resolve-only) and `toolchain-pin-branch`
(default `stable`), `pins` (default `[]`), and
`bump-command` (default empty). The lockfile refresh
branch is `lockfile-refresh`. Job timeouts are 60 minutes
for freshness, 30 for lockfile-refresh and each pin bump,
15 for command-bump, and 10 for toolchain-pin.

`pins` is a JSON array of upstream pin entries, one
pin-bump job per entry. Each entry requires `name`,
`upstream`, `current-command`, `update-command`, `paths`
(newline-separated), and `branch`; `tag-pattern`, `title`,
`body`, and `auto-merge` take the `pin-bump` action
defaults when omitted. `paths` carries a non-blank
line, `upstream` is `owner/name`, and `branch` is a
valid branch name other than the default branch and
`lockfile-refresh`; the entry shape is validated before
checkout, and an entry missing a required key fails its
job. Names and branches are unique per entry and
entries carry no other keys: the caller keeps both,
unchecked.

`bump-command` covers registry pins the upstream-tag
shape does not model, for example tool pins rewritten from
registry latest versions. It runs in a full-history
default-branch checkout after `pat-check`, with `GH_TOKEN`
set to the automation token and `DEFAULT_BRANCH` and
`TOKEN_NAME` set. The command is a script in the calling
repository and owns its branch reuse guard, commit, push,
and PR.

## Inputs

| Action | Input | Default | Meaning |
|---|---|---|---|
| `actionlint` | `shellcheck-globs` | `scripts/*.sh .github/workflows/*.sh` | Globs for the shellcheck step, space-separated or one per line. A glob matching no file is a clean no-op. Empty skips it. Linux x86_64 runners only. |
| `actionlint` | `working-directory` | `.` | Directory holding the checkout to check. |
| `typos` | `files` | empty | Files or patterns to check. Empty checks the tree. |
| `typos` | `config` | empty | Custom config file. Empty auto-discovers `typos.toml`. |
| `typos` | `isolated` | `false` | Ignore implicit configuration files: `true` or `false`. |
| `lockfile-crates` | `base` | required | Base ref for the Cargo.lock diff. |
| `lockfile-crates` | `output` | `updated-crates.txt` | Path the crate list is written to. |
| `lockfile-crates` | `working-directory` | `.` | Directory holding the git checkout to diff. |
| `narration-check` | `base` | empty | Diff base ref. Empty uses the pull request base SHA, then the push before SHA, then `origin/main`. |
| `narration-check` | `scan` | `both` | `diff` scans added lines against the base, `all` scans every tracked file with a known comment syntax, `both` runs the two scans. |
| `narration-check` | `paths` | empty | Newline-separated repo-relative paths, directories, or globs in scope. Empty scans every path. |
| `narration-check` | `allowlist-file` | empty | Repo-relative file listing exact paths to skip, one per line. Empty skips no path by allowlist. |
| `narration-check` | `working-directory` | `.` | Directory holding the git checkout to scan. |
| `narration-check` | `self-test` | `true` | Run the checker sample self-test before scanning. |
| `narration-check` | `comment-length` | `false` | Also flag oversized Rust comment blocks in `src`, `crates`, and `tests`, in the same scan mode. |
| `narration-check` | `comment-max-width` | `100` | Comment line width cap, whole line included. |
| `narration-check` | `comment-max-lines` | `40` | Comment block line cap. |
| `narration-check` | `comment-max-words` | `300` | Comment block word cap. |
| `narration-check` | `comment-width-exempt-paths` | `src/cli.rs` | Newline-separated exact paths whose doc comments skip the width cap only, for clap help text. Empty names no exempt path; the line and word caps still bind. |
| `read-rust-version` | `manifest` | `Cargo.toml` | Cargo manifest holding `rust-version`. |
| `read-rust-version` | `working-directory` | `.` | Directory holding the manifest. |
| `read-rust-version` | `export-rustup-toolchain` | `true` | Export `RUSTUP_TOOLCHAIN` for later steps in the job. |
| `freshness` | `checks` | `lockfile,machete,outdated,audit,deny` | Checks to run. Unknown, empty, or repeated checks fail. |
| `freshness` | `deny-args` | `check` | cargo-deny check categories: `check` plus any of `advisories`, `bans`, `licenses`, `sources`, or `check all` alone. Options are rejected. |
| `freshness` | `working-directory` | `.` | Directory holding the Cargo project. |
| `codeql` | `language` | required | CodeQL language to analyze. |
| `codeql` | `build-mode` | `none` | CodeQL build mode: `none`, `autobuild`, or `manual`, validated against the language. |
| `codeql` | `build-command` | empty | Build command for `build-mode: manual`, run between init and analyze. Required non-empty with `manual`, rejected otherwise. |
| `codeql` | `queries` | `security-and-quality` | Query suites, comma-separated. Replaces config-file queries; a leading `+` adds to them. Empty uses the config-file queries or the CodeQL default suite. |
| `codeql` | `category` | empty | SARIF category. Empty derives `/language:<language>`. |
| `codeql` | `upload` | `true` | Upload SARIF results to code scanning: `true`, `false`, or `failure-only`. |
| `dependency-review` | `fail-on-severity` | empty | Lowest advisory severity that fails. Empty uses the config-file value or the upstream default (`low`). |
| `dependency-review` | `comment-summary-in-pr` | empty | Summary comment mode: `always`, `never`, or `on-failure`. Empty uses the config-file value or the upstream default (`never`). |
| `dependency-review` | `allow-licenses` | empty | SPDX license allow list mirroring the consuming `deny.toml`. |
| `dependency-review` | `allow-dependencies-licenses` | empty | Package URLs exempt from the license check. |
| `dependency-review` | `config-file` | empty | Dependency review config file in the consuming repository. |
| `assets-drift` | `toolchain` / `components` | empty / empty | Toolchain to install and assert; empty leaves installation to the caller. |
| `assets-drift` | `cache` / `cache-workspaces` / `cache-shared-key` / `cache-restore-only` | `true` / `. -> target` / `rust` / `false` | Shared cargo cache generation for the generator feature scope; empty `features` shares the default generation. Saves only from `main`; restore-only never saves. Tag refs neither restore nor save. |
| `assets-drift` | `gen-bin` | required | Generator binary name. |
| `assets-drift` | `package` | empty | Cargo package holding the generator binary. |
| `assets-drift` | `features` | `gen` | Cargo features for the generator build. Empty builds without `--features`. |
| `assets-drift` | `asset-dirs` | `man completions` | Committed asset directories. Base names must be unique. |
| `assets-drift` | `mode` | `output-dir` | `output-dir` compares against a generated tree; `in-place` regenerates over the committed directories and checks git. Asset directories must be clean in git. |
| `assets-drift` | `output-dir` | empty | Output directory for `output-dir` mode. Empty uses a fresh runner temp directory. Must not overlap a committed asset directory and must hold no entry outside the asset directory base names. |
| `assets-drift` | `working-directory` | `.` | Directory holding the Cargo project. |
| `debug-rerun` | `token` | required | Token with actions write permission. |
| `debug-rerun` | `repository` | the calling repository | Repository holding the run, as `owner/name`. |
| `debug-rerun` | `run-id` | the `workflow_run` event run id | Workflow run id. |
| `debug-rerun` | `conclusion` | the `workflow_run` event conclusion | Workflow run conclusion. |
| `debug-rerun` | `run-attempt` | the `workflow_run` event attempt | Workflow run attempt. |
| `debug-rerun` | `workflow-name` | the `workflow_run` event workflow name | Name of the workflow that produced the run. |
| `debug-rerun` | `self-name` | `debug-rerun` | Calling workflow name, never re-run. |
| `toolchain-pin` | `files` | `.github/workflows/*.y*ml` | Workflow files or globs holding the pin, space-separated or one per line. Every entry must match a file. |
| `toolchain-pin` | `max-age-days` | `45` | Oldest accepted pin age in days. Zero is resolve-only, for a tag pin. |
| `toolchain-pin` | `branch` | `stable` | Upstream branch the pin tracks, named in the re-pin message. |
| `toolchain-pin` | `upstream-repository` | `dtolnay/rust-toolchain` | Repository holding the pinned action. |
| `toolchain-pin` | `token` | empty | Token for the GitHub API lookup. |
| `toolchain-pin` | `working-directory` | `.` | Directory holding the workflow files. |
| `post-release-bump` | `token` | required | Fine-grained PAT with contents and pull-requests write. Installation tokens are rejected. |
| `post-release-bump` | `released` | required | Released bare `X.Y.Z`. A pre-release suffix skips. |
| `post-release-bump` | `next` | empty | Next version. Empty computes the next patch. |
| `post-release-bump` | `bump-command` | `bash scripts/bump-version.sh "$NEXT"` | Repository bump command, with `NEXT` and `RELEASED` set. |
| `post-release-bump` | `manifest` | `Cargo.toml` | Manifest holding the current package or workspace version. |
| `post-release-bump` | `paths` | `Cargo.toml`, `Cargo.lock`, `man` | Newline-separated pathspecs to stage. |
| `post-release-bump` | `allowed` | empty | Newline-separated path regexes. Empty derives them from `paths`. |
| `post-release-bump` | `base` | `main` | Bump PR base branch. |
| `post-release-bump` | `branch-prefix` | `release/bump-` | Bump branch prefix. |
| `post-release-bump` | `title` / `body` | empty | PR title and body. Empty derives both. |
| `post-release-bump` | `auto-merge` | `true` | Enable rebase auto-merge: `true` or `false`. |
| `post-release-bump` | `working-directory` | `.` | Directory holding the checkout. |
| `lockfile-refresh` | `token` | required | Fine-grained PAT with contents and pull-requests write. Installation tokens are rejected. |
| `lockfile-refresh` | `token-name` | `LOCKFILE_REFRESH_PAT` | Secret name named in error messages. |
| `lockfile-refresh` | `base` | empty | Refresh PR base branch. Empty uses the repository default branch. |
| `lockfile-refresh` | `branch` | `lockfile-refresh` | Automation-owned refresh branch. |
| `lockfile-refresh` | `title` | `chore(deps): refresh Cargo.lock` | PR title and commit subject. |
| `lockfile-refresh` | `auto-merge` | `false` | Enable rebase auto-merge on the refresh PR: `true` or `false`. |
| `lockfile-refresh` | `working-directory` | `.` | Directory holding the checkout. |
| `setup-rust` | `toolchain` / `components` / `targets` | `stable` / empty / empty | Toolchain to install and assert; empty `toolchain` leaves installation to the caller. |
| `setup-rust` | `cache` / `cache-workspaces` / `cache-prefix-key` / `cache-shared-key` / `cache-key-extra` / `cache-on-failure` / `cache-save-if-main` / `cache-restore-only` / `cache-targets` | `true` / `. -> target` / empty / `rust` / empty / `true` / `true` / `false` / `true` | Shared rust-cache generation. Pull legs restore-only; beta and MSRV legs set restore-only. Tag refs neither restore nor save; cache off sets `CARGO_INCREMENTAL=0`. |
| `setup-rust` | `sccache` / `linker` / `nextest` | `false` / `none` / `false` | sccache with the GitHub Actions cache backend, replacing the rust cache (`cache: "false"` required); `mold` or `lld` linker on Linux; pinned cargo-nextest install. |
| `setup-rust` | `working-directory` | `.` | Directory holding the Cargo project. |
| `rust-checks` | `checks` | `fmt,clippy,test` | Checks to run, fixed order. Unknown, empty, or repeated checks fail. |
| `rust-checks` | `toolchain` / `components` | empty / empty | Toolchain to install and assert; empty leaves installation to the caller. |
| `rust-checks` | `cache` / `cache-workspaces` / `cache-prefix-key` / `cache-shared-key` / `cache-on-failure` / `cache-save-if-main` / `cache-restore-only` / `cache-targets` | `true` / `. -> target` / empty / `rust` / `true` / `true` / `false` / `true` | Shared rust-cache generation; the feature scope from the check arguments joins the key. Pull legs restore-only; beta and MSRV legs set restore-only. Tag refs neither restore nor save. |
| `rust-checks` | `sccache` / `linker` / `test-runner` / `timings` | `false` / `none` / `cargo` / `false` | sccache backend replacing the rust cache (`cache: "false"` required); `mold` or `lld` on Linux; `nextest` test leg; `--timings` on every compiling leg whose cargo command accepts it. |
| `rust-checks` | `assets-gen-bin` / `assets-package` / `assets-features` / `assets-dirs` / `assets-mode` / `assets-output-dir` | empty / empty / `gen` / `man completions` / `output-dir` / empty | Assets-drift leg in this job; empty `assets-gen-bin` skips it and set-but-ungated assets inputs fail. |
| `rust-checks` | `fmt-args` / `clippy-args` / `check-args` / `doc-args` / `test-args` / `doctest-args` / `bench-args` / `package-args` | workspace defaults | Per-check cargo arguments carrying repository scope and features. |
| `rust-checks` | `extra-clippy-args` / `extra-check-args` / `extra-doc-args` | empty | Second scoped run; empty skips it. |
| `rust-checks` | `gen-bin` / `gen-package` / `gen-features` | empty / empty / `gen` | Generator-binary test leg; empty `gen-bin` skips it. |
| `rust-checks` | `extra-test-args` | empty | Extra `cargo test` runs, one validated argument list per line. |
| `rust-checks` | `working-directory` | `.` | Directory holding the Cargo project. |
| `rust-deny` | `manifest` | `Cargo.toml` | Workspace manifest; `deny.toml` auto-discovers beside it. |
| `rust-deny` | `all-features` | `false` | Pass the cargo-deny global `--all-features` option. |
| `rust-deny` | `audit` | `false` | Also run pinned cargo-audit, installed as a prebuilt binary. |
| `rust-deny` | `working-directory` | `.` | Directory holding the Cargo project. |
| `sign-artifacts` | `private-key` / `fingerprint` | required | Signing subkey and its pinned fingerprint. Primary secret material fails. |
| `sign-artifacts` | `passphrase` | required | Subkey passphrase. The subkey must be passphrase-protected. |
| `sign-artifacts` | `files` | required | Newline-separated globs. Every glob must match a file. |
| `sign-artifacts` | `working-directory` | `.` | Directory holding the artifacts. |
| `attest-provenance` | `subject-path` | empty | Artifacts to attest, or subject-name/subject-digest. |
| `attest-provenance` | `push-to-registry` | `false` | Push the attestation bundle to the registry. |
| `crates-publish` | `crates` / `version` / `token` | required | Crates in dependency order, bare `X.Y.Z` or `X.Y.Z-prerelease` version, crates.io token. |
| `crates-publish` | `publish-args` | `--locked` | Extra cargo publish arguments; shared packaging flags also reach the license preflight, package-selection and unknown flags refuse. |
| `crates-publish` | `working-directory` | `.` | Directory holding the Cargo project. |
| `release-package` | `name` / `version` / `binaries` | required | Tarball prefix, bare version, newline-separated binary names. |
| `release-package` | `version-prefix` | empty | Prefix before the version in the tarball name, for example `v`. |
| `release-package` | `target` | empty | Target triple for this leg. Empty builds for the host. |
| `release-package` | `files` | `LICENSE`, `README.md` | Newline-separated files or directories, paths preserved. |
| `release-package` | `build-command` | empty | Build command with `TARGET` and `VERSION` set. Empty skips the build. |
| `release-package` | `binary-dir` | derived | Directory holding the binaries. Empty derives `target/<target>/release`, or `target/release` without a target. |
| `release-package` | `layout` | `flat` | `flat` or `nested` tarball layout. |
| `release-package` | `working-directory` | `.` | Directory holding the checkout. |
| `release-checksums` | `directory` | `dist` | Directory holding the assets. |
| `release-checksums` | `asset-glob` | `*.tar.gz` | Glob naming the primary assets. |
| `release-checksums` | `expected-count` | required | Exact asset count, primary plus extra. |
| `release-checksums` | `extra-assets` | empty | Newline-separated extra asset names or globs to checksum. |
| `release-checksums` | `working-directory` | `.` | Directory holding the checkout. |
| `release-publish` | `token` / `tag` / `repository` | required | Contents-write token, release tag, `owner/repo`. |
| `release-publish` | `assets` | `dist/*` | Newline-separated asset paths or globs. Every entry must match. |
| `release-publish` | `mode` | `publish` | `publish`, `draft`, or `undraft`. |
| `release-publish` | `subject-path` | empty | Attestation subjects. Required outside undraft; must name exactly the primary assets. |
| `release-publish` | `prerelease` | `auto` | `auto`, `true`, or `false`. |
| `release-publish` | `title` | empty | Release title, no leading dash. Empty leaves it untitled. |
| `release-publish` | `working-directory` | `.` | Directory holding the checkout and assets. |
| `release-publish` | `gpg-public-key` / `gpg-signing-fingerprint` | required | Public key and pinned subkey fingerprint signatures verify against. |
| `release-publish` | `expected-count` | empty | Exact draft asset count, required in undraft mode. |
| `release-publish` | `signer-workflow` | empty | Signer workflow identity undraft attestation verification pins. Empty verifies repository, tag-ref, and tag-commit provenance only. |
| `pat-check` | `token` | required | Fine-grained PAT to verify. |
| `pat-check` | `token-name` / `repository` / `base` | secret name / calling repo / default branch | Error naming and probe targets. |
| `check-version` | `version` | empty | Version to check. Empty derives it from the tag ref. |
| `check-version` | `manifest` / `inherit-members` / `working-directory` | `Cargo.toml` / empty / `.` | Manifest, inheriting members, checkout. |
| `check-version` | `require-main-tip` | `true` | Require the tag commit to tip `base-branch`. |
| `check-version` | `token` / `repository` / `sha` / `base-branch` | empty / empty / empty / `main` | Main-tip check inputs. |
| `pin-bump` | `token` / `upstream` / `current-command` / `update-command` / `paths` | required | PAT, upstream repo, pin read/rewrite commands, allowed paths. |
| `pin-bump` | `token-name` / `tag-pattern` / `branch` / `base` / `title` / `body` / `auto-merge` / `working-directory` | defaults in action.yml | Naming, tag shape, branch and PR shape. |
| `attest-provenance` | `subject-name` / `subject-digest` | empty | Registry subject, alternative to `subject-path`. |
| `toolchain-drift` | `dockerfile` / `toolchain-file` / `image` / `arg` / `working-directory` | `Dockerfile` / `rust-toolchain.toml` / `rust` / `RUST_VERSION` / `.` | Drift pair. |
| `cache-prune` | `token` / `repository` / `limit` | required / calling repo / `1000` | Prune target. |
| `cache-audit` | `token` / `repository` / `limit` / `budget-gb` / `stale-days` / `fail-over-budget` | required / calling repo / `1000` / `10` / `7` / `false` | Weekly pool report against the budget; read-only, over budget warns unless fail-over-budget is true. |
| `mutants` | `version` / `shard` / `shards` / `files` / `args` / `working-directory` | `25.3.1` / required / required / empty / `--no-shuffle` / `.` | Shard run. |
| `mutants` | `diff-base` | empty | Scope to Rust files changed against the base, intersected with `files`. Empty scope is `no-scope` success. |
| `mutants` | `max-shards` / `max-mutants` / `budget-minutes` | `16` / `12` / `45` | Budget caps; a run over a cap fails as `budget-exceeded`, an empty cap fails validation. |
| `mutants` | `cache` / `cache-shared-key` / `cache-workspaces` | `true` / `rust` / `. -> target` | Shared cargo cache generation. Cache inputs set with `cache` false fail. |
| `mutants` | `copy-vcs` | `true` | Copy `.git` into the scratch tree so repository-reading tests pass the baseline. |
| `mutants` | `rotate-slice` / `rotation` | `false` / empty | Rotating window over an oversized scope; rotation required with rotate-slice, refused without it, consecutive across rotating runs, and rotation refuses a diff scope. Applied slice in the `rotation`/`window` outputs, empty on a whole-scope run. |
| `dependabot-automerge` | `mode` / `token` / `pr-number` / `dependencies-json` / `excluded-dependencies` / `repository` | required / required / required / empty / empty / calling repo | Policy inputs. |
| `paths-filter` | `base` / `ignore-patterns` / `working-directory` | empty / documentation set / `.` | Diff classification; outputs `docs-only`, `code`, `changed-count`. |
| `gate` | `results` | required | Needed-job results; `success` and `skipped` pass, `failure`, `cancelled`, and `abandoned` fail. |
| `gate` | `infra-results` | empty | Continue-on-error legs as `name=result:outcome`; a `failure` outcome or result fails, a success result with a skipped or empty outcome fails, a cancelled or abandoned result or cancelled outcome warns and passes. Unknown, repeated, malformed, or impossible entries fail. |
| `lint` | `checks` | `actionlint,typos,narration,dependency-review` | Checks to run in one job. Unknown, empty, or repeated checks fail. |
| `lint` | `shellcheck-globs` | `scripts/*.sh .github/workflows/*.sh` | Shellcheck globs; empty skips shellcheck. |
| `lint` | `typos-files` / `typos-config` / `typos-isolated` | empty / empty / `false` | Typos inputs, as the `typos` action. |
| `lint` | `narration-base` / `narration-scan` / `narration-paths` / `narration-allowlist-file` | empty / `both` / empty / empty | Narration inputs, as the `narration-check` action. |
| `lint` | `narration-comment-length` | `false` | Also flag oversized Rust comment blocks in `src`, `crates`, and `tests`, in the narration scan mode. |
| `lint` | `narration-comment-max-width` | `100` | Comment line width cap, whole line included. |
| `lint` | `narration-comment-max-lines` | `40` | Comment block line cap. |
| `lint` | `narration-comment-max-words` | `300` | Comment block word cap. |
| `lint` | `narration-comment-width-exempt-paths` | `src/cli.rs` | Newline-separated exact paths whose doc comments skip the width cap only, for clap help text. Empty names no exempt path. |
| `lint` | `dependency-review-fail-on-severity` / `dependency-review-comment-summary-in-pr` / `dependency-review-allow-licenses` / `dependency-review-allow-dependencies-licenses` / `dependency-review-config-file` | empty | Dependency review inputs, as the `dependency-review` action. Pull request events only. |
| `lint` | `working-directory` | `.` | Directory holding the checkout to check. Applies to actionlint and narration; typos, dependency-review, and their validation run at the checkout root. |
| `docker-build` | `context` / `file` / `tags` / `platforms` / `push` / `load` / `build-args` / `target` / `cache-scope` / `cache-mode` / `cache-write` / `cache-restore` / `cache-save-if-main` / `provenance` | `.` / empty / empty / empty / `false` / `false` / empty / empty / `docker` / `max` / `true` / `true` / `true` / `false` | Image build with scoped `type=gha` layer cache, exported only from `main` by default. `cache-restore: "false"` builds without `cache-from` (tag runs re-verify cold). `push` and `load` require `tags` and exclude each other; `load` takes one platform. An explicitly empty `context`, `push`, `load`, `cache-scope`, `cache-mode`, `cache-write`, `cache-restore`, `cache-save-if-main`, or `provenance` fails. |

## Permissions

The calling job grants what the action needs; composite actions
cannot request permissions themselves.

| Action | Permissions |
|---|---|
| `actionlint`, `typos`, `narration-check`, `read-rust-version`, `freshness`, `assets-drift`, `lockfile-crates` | `contents: read` (the checkout) |
| `codeql` | `security-events: write`, `contents: read`, `actions: read` for a private repository |
| `dependency-review` | `contents: read`, plus `pull-requests: write` when the summary comment is on; the repository dependency graph must be enabled |
| `debug-rerun` | `actions: write` |
| `post-release-bump` | `contents: read`; writes use the PAT input |
| `lockfile-refresh` | `contents: read`; writes use the PAT input |
| `setup-rust`, `rust-checks`, `rust-deny`, `sign-artifacts`, `crates-publish` | `contents: read` (the checkout) |
| `attest-provenance` | `id-token: write`, `attestations: write` |
| `pat-check`, `check-version`, `release-package`, `release-checksums` | `contents: read` |
| `release-publish` | `contents: write`, `id-token: write`, `attestations: write` (undraft: `contents: write`, plus `attestations: read` on a private repository) |
| `pin-bump` | `contents: read`; writes use the PAT input |
| `toolchain-drift` | `contents: read` |
| `mutants` | `contents: read`; the template report job also `issues: write` |
| `cache-prune` | `actions: write` |
| `cache-audit` | `actions: read` |
| `dependabot-automerge` | `contents: write`, `pull-requests: write` |
| `paths-filter`, `gate`, `docker-build` | `contents: read` (the checkout); `docker-build` push uses the caller registry login |
| `lint` | `contents: read`, plus `pull-requests: write` when the dependency review summary comment is on |
| `toolchain-pin` | `contents: read` when the token reads a private upstream repository; a public upstream needs no permission |


## Timeout defaults

Composite actions cannot set a job timeout; the calling job
owns `timeout-minutes`. The templates carry these defaults,
and a job without one hangs to the 360-minute platform limit:

| Job shape | `timeout-minutes` |
|---|---|
| `changes` (paths-filter), `gate` | 5 |
| `lint`, freshness, deny, CodeQL actions | 10 |
| MSRV, assets, docker build | 20-30 |
| test, clippy, macOS, Windows legs | 30 |
| live and end-to-end stacks | 45 |
| mutants shard | the shard budget plus 15 |

## Portability

The scripts run under bash and use the Python 3 standard
library, with one exception: `toolchain-pin` parses workflow
YAML with PyYAML, which `python3` on the runner must import, and
fails when it cannot. `post-release-bump`, `check-version`,
and `toolchain-drift` need Python 3.11 or newer as `python3`
for `tomllib`; `read-rust-version`, the `freshness` `lockfile`
check, and `lockfile-refresh` probe `python3` then `python`
for Python 3.11 or newer. A versioned name alone, such as
`python3.11`, satisfies neither shape. No GNU-only grep or
date flags and no bash 4 associative arrays, so the scripts
run on macOS runners with
bash 3.2; a recursive `**` component glob in `toolchain-pin`
`files` or `actionlint` `shellcheck-globs` needs bash 4 globstar
and fails on bash 3.2 instead of matching a narrower file set. The other
exceptions are stated per action: `actionlint` needs a Linux
x86_64 runner, and `freshness`, `lockfile-refresh`, and
`assets-drift` need the caller's Rust toolchain. `codeql` with
`language: swift` needs
a macOS runner, as CodeQL does. `mutants` needs GNU timeout
(coreutils `timeout`, `gtimeout` as Homebrew coreutils names
it on macOS, or `gnutimeout` where uutils is the default
`timeout`) for a run scope; stock macOS and Windows
runners have neither, so a run scope fails validation naming
it there, while a no-scope diff still succeeds.
`release-publish`, `check-version`, and the mutants report
script need `gh` and `jq` on the runner;
`sign-artifacts` and `release-publish` need `gpg`.
`release-publish` needs a `gh` with `attestation verify
--bundle`/`--source-ref`/`--source-digest` and release asset
digests; gh 2.108 is known good, and an older `gh` fails
closed.

## Releases

Releases are SemVer tags (`v1.0.0`, with `v1` naming the newest
release in the line). Pin the full commit SHA for an immutable
reference, with the release version in a comment. A breaking input,
output, or check-semantics change bumps the major version.

## License

Apache-2.0; see `LICENSE`.
