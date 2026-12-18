# AGENTS.md

Composite GitHub Actions shared by the Geckonia repositories:
`actionlint/`, `typos/`, and `lockfile-crates/`. Each sub-action is
pinned by consuming repositories at a full commit SHA with the
release version in a comment. Inputs reach the shell through the
environment, never through shell interpolation.

## Gate

Run before pushing:

```sh
bash lockfile-crates/lockfile-crates-test.sh
shellcheck lockfile-crates/*.sh
actionlint -color
typos
```

CI runs the same checks plus the narration check and a fixture run
of the `lockfile-crates` action.

## Rules

- Comments state current fact or why, short. No storytelling
  comments: process history and pending-state phrasing belong in
  the pull request body. The narration check scans this tree,
  including workflow and test comments.
- Workflow and action pins are full commit SHAs with the version in
  a comment. The actionlint binary is pinned by version and sha256
  digest. Dependabot proposes updates.
- Fail closed: an empty `base` or `output` input and a
  `shellcheck-globs` value matching no file exit non-zero.
- Releases are SemVer tags; the major tag moves to the newest
  release in its line. A breaking input, output, or check-semantics
  change bumps the major version.
- A check belongs here only when consuming repositories run it
  identically. Repository-specific config (for example `typos.toml`)
  stays in the consuming repository.
