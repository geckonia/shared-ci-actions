# AGENTS.md

Composite GitHub Actions shared by the Geckonia repositories:
`actionlint/`, `typos/`, `lockfile-crates/`, `narration-check/`,
`read-rust-version/`, `freshness/`, `codeql/`,
`dependency-review/`, `assets-drift/`, `debug-rerun/`, `toolchain-pin/`, and
`post-release-bump/`, `lockfile-refresh/`, `rust-checks/`, `rust-deny/`,
`sign-artifacts/`, `attest-provenance/`, `crates-publish/`, `release-package/`,
`release-checksums/`, `release-publish/`,
`pat-check/`, `check-version/`, `pin-bump/`,
`toolchain-drift/`, `cache-prune/`, `cache-audit/`,
`mutants/`, `setup-rust/`, `paths-filter/`, `gate/`, `lint/`,
`docker-build/`, and `dependabot-automerge/`. The
`image-refresh` reusable workflow lives in
`.github/workflows/image-refresh.yml`; consuming
repositories schedule it and pass their image name. The
`maintenance` reusable workflow lives in
`.github/workflows/maintenance.yml`; consuming
repositories schedule it weekly and pass their automation
PAT secret, and its jobs run the composite actions from a
checkout of this repository at the pinned workflow commit.
The `templates/`
directory holds workflow templates the consuming repository
copies in, schedule triggers included. Every action is a
composite action: the calling
repository keeps its workflow triggers, job names, permissions,
matrix, and concurrency, so required status checks keep their
names and a `workflow_run` or schedule trigger stays where GitHub
requires it, on the default branch of the consuming repository. Each sub-action is
pinned by consuming repositories at a full commit SHA with the
release version in a comment. Inputs reach the shell through the
environment, never through shell interpolation.

## Gate

Run before pushing:

```sh
bash lockfile-crates/lockfile-crates-test.sh
bash actionlint/shellcheck-test.sh
bash typos/validate-test.sh
bash freshness/freshness-test.sh
bash codeql/validate-test.sh
bash dependency-review/validate-test.sh
bash assets-drift/assets-drift-test.sh
bash debug-rerun/debug-rerun-test.sh
bash toolchain-pin/toolchain-pin-test.sh
bash post-release-bump/post-release-bump-test.sh
bash lockfile-refresh/lockfile-refresh-test.sh
bash rust-checks/rust-checks-test.sh
bash setup-rust/setup-rust-test.sh
bash setup-rust/pin-guard.sh
bash rust-deny/rust-deny-test.sh
bash sign-artifacts/sign-artifacts-test.sh
bash crates-publish/crates-publish-test.sh
bash release-publish/release-publish-test.sh
bash release-checksums/release-checksums-test.sh
bash release-package/release-package-test.sh
bash pat-check/pat-check-test.sh
bash check-version/check-version-test.sh
bash pin-bump/pin-bump-test.sh
bash toolchain-drift/toolchain-drift-test.sh
bash cache-prune/cache-prune-test.sh
bash cache-audit/cache-audit-test.sh
bash mutants/mutants-test.sh
bash mutants/report-test.sh
bash paths-filter/paths-filter-test.sh
bash gate/gate-test.sh
bash lint/lint-test.sh
bash docker-build/docker-build-test.sh
bash templates/templates-test.sh
bash narration-check/narration-test.sh
bash dependabot-automerge/dependabot-automerge-test.sh
bash attest-provenance/attest-provenance-test.sh
python3 -m unittest discover -s narration-check/tests
python3 -m unittest discover -s yaml-guards/tests
python3 yaml-guards/check.py parse '**/action.yml' '**/action.yaml' 'templates/*.yml' 'templates/*.yaml' '.github/workflows/*.yml' '.github/workflows/*.yaml'
bash yaml-guards/workflow-guards.sh
python3 -m unittest discover -s read-rust-version
python3 narration-check/scripts/check-narration-comments.py --self-test
python3 narration-check/scripts/check-narration-comments.py --all
shellcheck */*.sh
actionlint -color -pyflakes= -ignore 'unexpected key "queue" for "concurrency" section\. expected one of "cancel-in-progress", "group"' -ignore 'property "(workflow_repository|workflow_sha)" is not defined in object type \{check_run_id: number; container:'
typos
```

CI runs the same checks, the pin-pair guards (attest-build-provenance,
typos, dependency-review, and the actionlint version/digest pair
repeated in `lint`, every occurrence counted so an incomplete
copy fails), the setup-rust pin guard (one value, existence,
and complete form per repeated toolchain, cache, installer,
and prebuilt-tool pin, script pins against action pins, and
and lld apt exemption shape), the release and gate suites
on macOS bash 3.2 in a continue-on-error `macos-tests` leg
whose outcome the `gate-infra-verdict` job aggregates with
the gate infra-leg fixtures (a checks-failure leg and a
timeout leg), a `lockfile-crates` fixture run and `mutants`
fixture runs (no-scope and nonempty diff) in the `test`
job, a `lint` job running the local `lint` action
(actionlint with shellcheck, typos, narration, and
dependency review on pull requests), a `maintenance` job
running the reusable workflow toolchain-pin leg against
this repository, enabled explicitly with the other jobs
disabled so the leg cannot vacate to all-skipped green, a
`codeql` job running that local action, a `rust-fixture` job running the
`setup-rust`, `rust-checks`, and `freshness` actions on a
fixture crate, plus a `fixtures` job running fixture
groups for the local `lint`, `narration-check`,
`toolchain-pin`, `docker-build`, `debug-rerun`, and
`read-rust-version` actions and a negative-fixture group
whose steps must all fail, with every outcome asserted.
Group order in the `fixtures` job is load-bearing: `lint`
runs first on the clean checkout, the real `toolchain-pin`
requests run before the `debug-rerun` group, whose stub
`curl` stays on PATH for subsequent steps, and
`read-rust-version` runs last because it exports
`RUSTUP_TOOLCHAIN`. The `freshness` and `assets-drift`
scripts run against stub `cargo` binaries in their tests: the
shared repository has no Cargo project for them to check.

## Rules

- Comments state current fact or why, short. No storytelling
  comments: process history and pending-state phrasing belong in the pull request body. The
  narration check scans this tree, including workflow and test comments.
- A composite action reads sibling files through
  `github.action_path`/.. (the runner downloads the whole
  repository at the pinned SHA) and fails closed when a sibling
  is missing. A sibling action is never a `uses:` step: a
  relative `uses:` resolves against the consuming checkout.
- Workflow and action pins are full commit SHAs with the version in
  a comment. The actionlint binary is pinned by version and sha256 digest; the
  pin-bump workflow tracks upstream releases weekly and proposes the bump,
  version and digest together in both copies and the README. Dependabot
  proposes the other updates, grouping the codeql init/analyze pair, the
  attest-build-provenance pin pair, and the typos and dependency-review pins repeated in
  `lint` so each pair moves together. A CI guard checks each copy of every repeated
  pin complete, the actionlint pair included, counts every occurrence
  so an incomplete copy fails, and holds the copies to one value.
- Fail closed: an empty or unresolvable `lockfile-crates` `base`,
  an empty `output` or one naming the Cargo.lock, no Cargo.lock at the base or `HEAD` exit non-zero.
  An unknown, empty, or repeated `freshness` check, a
  `freshness` lockfile check holding an own-crate requirement in
  any shape but plain `X.Y.Z`, an own-crate requirement
  differing from the single `Cargo.lock` version of that crate,
  a missing or repeated lock entry for a judged own-crate
  requirement, malformed TOML, a missing `Cargo.lock` or
  manifest, a symlinked scan-path component, manifest,
  directory, or `Cargo.lock`, a `workspace = true` entry
  inside `workspace.dependencies` itself, an inherited own
  crate with no matching root-manifest
  `workspace.dependencies` definition, a missing `toml-lock.py`
  sibling, or no Python 3.11 or newer interpreter as `python3`
  or `python`, `deny-args`
  outside the cargo-deny check categories,
  an invalid `codeql` language, build mode, upload value, or
  language/build-mode pair,
  `manual` without a `build-command` that builds or a `build-command` outside `manual`, an invalid
  `dependency-review` severity, comment mode, license expression, or package URL, a missing
  `dependency-review` config file, an invalid `typos` `isolated` value or missing config file, an
  invalid `assets-drift` generator, package, feature, mode, or asset directory, a symlinked,
  overlapping, or `.git`- or `target`-component asset directory, dirty asset directories, an
  unreadable entry outside the asset directories, an `output-dir` overlapping a committed asset
  directory or holding an entry outside the asset directory base names, generated output outside the
  asset directories, a malformed `debug-rerun` repository, run id, attempt, or conclusion, and a
  `toolchain-pin` file list naming no file, a `files` entry matching no file, an unreadable or
  invalid-YAML workflow file, a duplicate mapping key, a non-string job or step `uses:` value, a
  ref-less dtolnay uses value, a non-SHA pin, more than one pin, or a future-dated pin exit
  non-zero. `toolchain-pin` parses workflow YAML with PyYAML and exits non-zero when `python3`
  cannot import it. The `yaml-guards` checker parses the templates, actions, and
  workflows for the suites' absence and count guards (no paths-filtered trigger, no
  false condition, continue-on-error only on the named leg, input defaults, repeated
  pin occurrences), so a quoted, spaced, flow, anchored, or block-scalar spelling of
  a guarded key fails the same way; it exits non-zero on invalid YAML, a duplicate
  mapping key, or a `python3` that cannot import PyYAML. Positive exact-line greps
  stay: a respelling there fails the test instead of evading it. An empty or installation-token `post-release-bump` token, a non-bare released or
  next version, a dirty checkout, a bump changing nothing, and a change outside the allowed paths
  exit non-zero; a pre-release or an already-moved main is a no-op success. An empty or
  installation-token `lockfile-refresh` token, a token without push or pull-requests write, a dirty
  checkout, a reused branch carrying anything besides a
  modified root `Cargo.lock` and own-crate alignment in
  modified `Cargo.toml` files, a refresh changing anything
  else, a diverged own-crate requirement in an unrewritable
  shape, a symlinked or hardlinked manifest, a symlinked
  directory or root `Cargo.lock`, a missing `toml-lock.py`
  sibling, and no Python 3.11 or newer interpreter as
  `python3` or `python` exit
  non-zero; `[patch]` own-crate entries are not judged or
  aligned; a fresh lockfile with aligned own-crate
  requirements is a no-op success that deletes the reused
  branch. An unknown, empty, or repeated `rust-checks` check, an
  invalid `rust-checks` toolchain, components, or cache boolean,
  cache inputs set with cache off, sccache set with the rust
  cache on, cache-restore-only contradicting
  cache-save-if-main false, an invalid `cache-audit`
  repository, limit, budget, stale-days, or fail-over-budget
  value, an empty `cache-audit` token, a malformed cache
  list, a set-but-ungated extra or
  generator leg, an invalid generator name, feature, or extra-test
  line, an invalid `rust-deny` audit or all-features value, a
  `mutants` args token naming the shard, scope, output,
  copy-vcs or directory, an invalid or empty `mutants`
  copy-vcs boolean, a no-test mode (`--list`, `--iterate`, `--check`),
  a meta flag, a bare `--`, a positional token, a trailing flag
  missing its value, or a flag outside the pinned
  cargo-mutants flag table, a `mutants` shard count over
  `max-shards`, an empty, invalid or oversized budget cap,
  `budget-minutes` on a run scope without GNU timeout
  (`timeout`, `gtimeout` or `gnutimeout` naming GNU
  coreutils; a no-scope diff needs none), mutants outcome
  counts not adding up to the shard list count on a completed
  run, mutants per-file and combined list counts disagreeing
  after one recount, a mutants report
  shard result outside
  the result set, an empty mutants
  report event, a malformed mutants report repository, run
  URL, attempt, job result or expected-shard count, missing
  or malformed shard count files in a mutants report, an
  empty `mutants` cache boolean, cache inputs set with cache off or empty
  with cache on, an invalid `mutants` rotate-slice boolean, a missing,
  invalid or oversized rotation index with rotation on, a rotation index
  with rotation off, shard count files in a mutants report that
  disagree on the rotation/window pair or carry a malformed
  count, rotation or window value, rotation combined with `diff-base` or an
  `--in-diff`/`-D` args token, an all-zero or
  unresolvable `diff-base`, a missing or wrong-version
  cargo-mutants binary, an
  absolute or `..` or missing manifest, a non-Linux-x86_64
  `rust-deny` runner, a `sign-artifacts` glob matching no file, a
  missing signing key, a fingerprint that is not a usable signing
  subkey, primary secret material in the import, and a
  `crates-publish` unknown registry state exit non-zero.
  An option-like or unresolvable `paths-filter` base exits 2, and an empty diff, an
  all-zero base, and a rename or copy with a code side classify as code, never docs-only.
  An unknown or empty `gate` result exits 2; `failure`, `cancelled`, and `abandoned` fail the gate. A `gate` infra-results entry that is unknown, repeated, malformed, or impossible exits 2; its `failure` outcome or result fails the gate, a success result with a skipped or empty outcome fails it, and a cancelled or abandoned result or cancelled outcome warns and passes. An
  unknown, empty, or repeated `lint` check exits 2; the typos and dependency-review
  sibling validators run at the checkout root and only for a selected check, every
  selected check runs after an installer or validator failure, and the result step names
  each failed step, installer and validators included. `lint/local-lint.sh` mirrors the
  action inputs, defaults, validators, and aggregation against a consumer checkout; a
  selected `dependency-review` validates its inputs and reports a named skip there, the
  exit status reflects the local legs, and a missing tool fails its leg naming the tool
  and the remedy; a missing `git` fails the narration leg and otherwise names the
  remedy and treats the working directory as the checkout root, recursive globs need
  bash 4, and local tool versions are unpinned against the CI pins. A `maintenance` pins entry
  missing or blank in `name`, `upstream`, `current-command`, `update-command`,
  `paths`, or `branch`, an `upstream` that is not `owner/name`, a `paths` value
  with no non-blank line, an invalid `branch` or one naming the default branch
  or `lockfile-refresh`, and an `auto-merge` other than true or false exit
  non-zero before checkout; its enable inputs default true, its
  `automation-token` secret is required, and its jobs carry no `needs` between
  them. An invalid
  or explicitly empty
  `docker-build` `push`, `load`, `provenance`, `cache-scope`, `cache-mode`,
  `cache-write`, `cache-restore`, `cache-save-if-main`, or `context`,
  an invalid `platforms` list, `push` without `tags`, and a missing
  Dockerfile exit 2. Signing and
  attestation have no opt-out: `release-package` rejects a missing or empty binary or file, a
  reserved Windows tar entry name, and an empty nested directory; `release-checksums` rejects a
  directory holding anything but the exact asset set and a count other than `expected-count`;
  `release-publish` rejects an unsigned, unattested, or checksum-uncovered asset, a signature not
  verifying against the pinned subkey, a public key holding more than one key or secret material,
  an attestation bundle not covering the validated bytes at the tag ref, and a published set other
  than the exact intended one. Empty `dependency-review` severity
  and comment inputs are valid: they leave the config file, or the upstream default, in force. A
  guarded `debug-rerun` run (other conclusion, later attempt, itself) is a no-op success.
  `read-rust-version` exits 2 on a missing manifest, a missing, empty, or malformed version, package
  and workspace versions that differ, and inheritance naming a workspace the package is not a member
  of. For `narration-check`, an unresolvable base, a missing allowlist file, an invalid path or
  allowlist entry, a `paths` entry matching no file, and an absolute or `..` allowlist-file path
  exit 2; an all-zero base scans the whole tree at HEAD, and the scan runs from the repository root.
  Its pattern set is bounded and heuristic: a clean scan means no listed shape matched, and review
  still owns paraphrases. Allowlist entries name one exact path, never a pattern. The `codeql`
  build-command check is bounded and heuristic the same way: it rejects recognizably no-op-only
  commands in common spellings and fails closed on malformed input, and an unrecognized command, an
  unlisted tool subcommand or wrapper, or a name that does not resolve from a literal assignment
  counts as building, with review owning those shapes. Its tables do not grow to chase adversarial
  spellings.
- Releases are SemVer tags; the major tag moves to the newest
  release in its line. A breaking input, output, or check-semantics change bumps the major version.
- A check belongs here only when consuming repositories run it
  identically. Repository-specific config (for example `typos.toml`) stays in the consuming
  repository.
