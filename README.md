# shared-ci-actions

Composite GitHub Actions shared by the Geckonia repositories. Each
action is a subdirectory; consuming repositories pin a full commit
SHA with the release version in a comment and keep their own
workflow name, job name, permissions, and concurrency, so required
status checks keep their names.

## Actions

### `actionlint`

Installs actionlint 1.7.12 by sha256 digest, asserts shellcheck is
present, runs `actionlint -color`, then shellchecks the scripts the
`shellcheck-globs` input names (default
`scripts/*.sh .github/workflows/*.sh`). A glob with no match
contributes no file; no matched file at all fails the step. An
empty `shellcheck-globs` skips the shellcheck step.

```yaml
      - uses: actions/checkout@<full-commit-sha> # v7.0.1
        with:
          persist-credentials: false
      - uses: geckonia/shared-ci-actions/actionlint@<full-commit-sha> # v1.0.0
```

### `typos`

Runs crate-ci/typos v1.53.0, pinned by full commit SHA. The
consuming repository `typos.toml` is auto-discovered; `files`,
`config`, and `isolated` inputs pass through. Changes are never
written back.

```yaml
      - uses: geckonia/shared-ci-actions/typos@<full-commit-sha> # v1.0.0
```

### `lockfile-crates`

Writes the Cargo.lock package changes against a base ref to a file,
one line per package: `- <name> <old> -> <new>` for a version
change, `- <name> <new> (new)` for an added package, and
`- <name> <old> (removed)` for a dropped package. The list is
parsed from `git diff <base>...HEAD -- Cargo.lock` by
`lockfile-crates/lockfile-crates.awk`; the base ref must exist in
the checkout, so the consuming checkout needs full history.

```yaml
      - uses: geckonia/shared-ci-actions/lockfile-crates@<full-commit-sha> # v1.0.0
        with:
          base: origin/main
          output: /tmp/updated.txt
```

## Inputs

| Action | Input | Default | Meaning |
|---|---|---|---|
| `actionlint` | `shellcheck-globs` | `scripts/*.sh .github/workflows/*.sh` | Space-separated globs for the shellcheck step. Empty skips it. |
| `actionlint` | `working-directory` | `.` | Directory holding the checkout to check. |
| `typos` | `files` | empty | Files or patterns to check. Empty checks the tree. |
| `typos` | `config` | empty | Custom config file. Empty auto-discovers `typos.toml`. |
| `typos` | `isolated` | `false` | Ignore implicit configuration files. |
| `lockfile-crates` | `base` | required | Base ref for the Cargo.lock diff. |
| `lockfile-crates` | `output` | `updated-crates.txt` | Path the crate list is written to. |
| `lockfile-crates` | `working-directory` | `.` | Directory holding the git checkout to diff. |

## Releases

Releases are SemVer tags (`v1.0.0`, with `v1` naming the newest
release in the line). Pin the full commit SHA for an immutable
reference, with the release version in a comment. A breaking input,
output, or check-semantics change bumps the major version.

## License

Apache-2.0; see `LICENSE`.
