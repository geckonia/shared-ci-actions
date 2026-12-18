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

### `narration-check`

Flags storytelling comments in a diff, a tree, or both: process
history, pending-state narration, and interim/temporary/workaround
phrasing in code comments. A comment states current fact or why, in
short form; process and pending-state narration belongs in the pull
request body. The checker is
`narration-check/scripts/check-narration-comments.py`, a stdlib-only
Python 3 script with a bounded, heuristic pattern set: a clean scan
means no listed shape matched, and review owns the rest. Only
comment text is scanned; code, string literals, Markdown and
plain-text prose, lockfiles, and snapshot files are not checked.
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
| `narration-check` | `base` | empty | Diff base ref. Empty uses the pull request base SHA, then the push before SHA, then `origin/main`. |
| `narration-check` | `scan` | `both` | `diff` scans added lines against the base, `all` scans every tracked file with a known comment syntax, `both` runs the two scans. |
| `narration-check` | `paths` | empty | Newline-separated repo-relative paths, directories, or globs in scope. Empty scans every path. |
| `narration-check` | `allowlist-file` | empty | Repo-relative file listing exact paths to skip, one per line. Empty skips no path by allowlist. |
| `narration-check` | `working-directory` | `.` | Directory holding the git checkout to scan. |
| `narration-check` | `self-test` | `true` | Run the checker sample self-test before scanning. |

## Releases

Releases are SemVer tags (`v1.0.0`, with `v1` naming the newest
release in the line). Pin the full commit SHA for an immutable
reference, with the release version in a comment. A breaking input,
output, or check-semantics change bumps the major version.

## License

Apache-2.0; see `LICENSE`.
