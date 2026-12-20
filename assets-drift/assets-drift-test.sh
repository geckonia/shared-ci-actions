#!/usr/bin/env bash
# Tests for assets-drift.sh with a stub cargo. The stub copies the
# STUB_ASSETS tree into the output directory argument, or into the
# working directory in in-place mode (no argument).
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/stub/man" "$tmp/stub/completions"
printf 'page\n' > "$tmp/stub/man/tool.1"
printf 'complete\n' > "$tmp/stub/completions/tool.bash"
cat > "$tmp/bin/cargo" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CARGO_LOG"
out="."
for arg in "$@"; do
  if [ "$arg" = "--" ]; then
    out="next"
  elif [ "$out" = "next" ]; then
    out="$arg"
  fi
done
if [ "$out" = "." ]; then
  out="${STUB_INPLACE_PARENT:-.}"
fi
if [ -n "${STUB_SKIP_MAN:-}" ]; then
  cp -r -- "$STUB_ASSETS/completions" "$out/"
else
  cp -r -- "$STUB_ASSETS/man" "$STUB_ASSETS/completions" "$out/"
fi
if [ -n "${STUB_EXTRA_IGNORED:-}" ]; then
  printf 'extra\n' > "$out/man/extra.1"
fi
if [ -n "${STUB_EXTRA_OUTPUT:-}" ]; then
  mkdir -p "$out/extra-dir"
  printf 'extra\n' > "$out/extra-dir/page"
fi
if [ -n "${STUB_EXTRA_CWD:-}" ]; then
  mkdir -p extra-dir
  printf 'extra\n' > extra-dir/page
fi
if [ -n "${STUB_WRITE_TRACKED:-}" ]; then
  printf 'changed\n' > tracked.txt
fi
if [ -n "${STUB_EVAL:-}" ]; then
  eval "$STUB_EVAL"
fi
STUB
chmod +x "$tmp/bin/cargo"
export PATH="$tmp/bin:$PATH"
export CARGO_LOG="$tmp/cargo.log"
export STUB_ASSETS="$tmp/stub"
export INPUT_FEATURES=gen

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

make_repo() {
  local repo="$1"
  mkdir -p "$repo/crates/tool/man" "$repo/crates/tool/completions"
  printf 'page\n' > "$repo/crates/tool/man/tool.1"
  printf 'complete\n' > "$repo/crates/tool/completions/tool.bash"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m base
}

# output-dir mode with a package and nested asset directories.
repo="$tmp/repo-output"
make_repo "$repo"
: > "$CARGO_LOG"
(cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  bash "$script_dir/assets-drift.sh") \
  || fail "output-dir mode rejected matching assets"
grep -qx "run --locked -p tool --features gen --bin tool-gen -- .*" \
  "$CARGO_LOG" || fail "output-dir cargo arguments: $(cat "$CARGO_LOG")"

# Timings reach the generator build: cargo run accepts
# --timings, so a timings job gets the generator report too.
: > "$CARGO_LOG"
(cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
  INPUT_TIMINGS=true \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  bash "$script_dir/assets-drift.sh") \
  || fail "timings run rejected matching assets"
grep -qx "run --locked -p tool --features gen --timings --bin tool-gen -- .*" \
  "$CARGO_LOG" || fail "timings cargo arguments: $(cat "$CARGO_LOG")"

# Drift in output-dir mode fails.
printf 'changed\n' > "$repo/crates/tool/man/tool.1"
git -C "$repo" commit -q -am changed
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "output-dir drift accepted"
fi
git -C "$repo" reset -q --hard HEAD~1

# An output directory overlapping the committed assets fails
# before any cargo call: an ancestor makes the generator
# overwrite the committed assets and compare them to themselves.
for output_dir in . crates crates/tool crates/tool/man \
    crates/tool/man/gen ./crates/tool/../tool; do
  : > "$CARGO_LOG"
  if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
      INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
      INPUT_OUTPUT_DIR="$output_dir" \
      bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
    fail "overlapping output-dir accepted: $output_dir"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for output-dir: $output_dir"
done

# A supplied output directory starts empty per generated
# subdirectory: a stale asset from a previous run does not mask
# the generator stopping emitting it, and does not fail a
# matching run either.
mkdir -p "$tmp/supplied/man" "$tmp/supplied/completions"
printf 'page\n' > "$tmp/supplied/man/tool.1"
printf 'stale\n' > "$tmp/supplied/man/stale.1"
(cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  INPUT_OUTPUT_DIR="$tmp/supplied" \
  bash "$script_dir/assets-drift.sh") \
  || fail "supplied output-dir with stale file rejected"
mkdir -p "$tmp/supplied/man"
printf 'page\n' > "$tmp/supplied/man/tool.1"
if (cd "$repo" && STUB_SKIP_MAN=1 INPUT_GEN_BIN=tool-gen \
    INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    INPUT_OUTPUT_DIR="$tmp/supplied" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "stale supplied output masked stopped emission"
fi

# A mode change on a committed asset fails output-dir mode.
chmod +x "$repo/crates/tool/man/tool.1"
git -C "$repo" add -A
git -C "$repo" commit -q -m mode
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "mode drift accepted"
fi
chmod -x "$repo/crates/tool/man/tool.1"
git -C "$repo" add -A
git -C "$repo" commit -q -m mode-revert

# A dirty asset directory fails before regeneration, and the
# uncommitted edit survives.
printf 'dirty\n' > "$repo/crates/tool/man/tool.1"
: > "$CARGO_LOG"
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "dirty asset directory accepted"
fi
[ ! -s "$CARGO_LOG" ] || fail "cargo called for dirty assets"
grep -qx dirty "$repo/crates/tool/man/tool.1" \
  || fail "dirty asset edit destroyed"
git -C "$repo" checkout -q -- crates/tool/man/tool.1

# in-place mode regenerates and passes on a clean tree.
repo="$tmp/repo-inplace"
make_repo "$repo"
(cd "$repo" && STUB_INPLACE_PARENT=crates/tool INPUT_GEN_BIN=tool-gen \
  INPUT_PACKAGE=tool INPUT_MODE=in-place \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  bash "$script_dir/assets-drift.sh") \
  || fail "in-place mode rejected matching assets"

# in-place mode fails when regeneration changes a committed asset:
# the stub writes the stub page over a different committed page.
repo="$tmp/repo-inplace-drift"
make_repo "$repo"
printf 'other\n' > "$repo/crates/tool/man/tool.1"
git -C "$repo" commit -q -am other
if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool INPUT_GEN_BIN=tool-gen \
    INPUT_PACKAGE=tool INPUT_MODE=in-place \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "in-place drift accepted"
fi

# in-place mode fails on a generated file matching a .gitignore
# pattern: ignored is still uncommitted.
repo="$tmp/repo-inplace-ignored"
make_repo "$repo"
printf 'extra.1\n' > "$repo/.gitignore"
git -C "$repo" add -A
git -C "$repo" commit -q -m ignore
if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool STUB_EXTRA_IGNORED=1 \
    INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool INPUT_MODE=in-place \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "ignored generated asset accepted"
fi

# Invalid inputs fail before any cargo call.
repo="$tmp/repo-invalid"
make_repo "$repo"
for spec in \
  "INPUT_GEN_BIN=../tool" \
  "INPUT_GEN_BIN=-tool" \
  "INPUT_GEN_BIN=tool-gen INPUT_MODE=" \
  "INPUT_GEN_BIN=tool-gen INPUT_MODE=sideways" \
  "INPUT_GEN_BIN=tool-gen INPUT_ASSET_DIRS=../man" \
  "INPUT_GEN_BIN=tool-gen INPUT_ASSET_DIRS=missing" \
  "INPUT_GEN_BIN=tool-gen INPUT_ASSET_DIRS=crates/tool/man,crates/tool/man" \
  "INPUT_GEN_BIN=tool-gen INPUT_FEATURES=gen,../x" \
  "INPUT_GEN_BIN=tool-gen INPUT_TIMINGS=yes"; do
  : > "$CARGO_LOG"
  # The unquoted expansion splits the NAME=value list for env.
  # shellcheck disable=SC2086
  if (cd "$repo" && env $spec bash "$script_dir/assets-drift.sh") \
      > /dev/null 2>&1; then
    fail "invalid input accepted: $spec"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for invalid input: $spec"
done

# A generated top-level directory outside the asset directories
# fails in output-dir mode, whether it lands in the output
# directory or in the working tree.
repo="$tmp/repo-extra-output"
make_repo "$repo"
if (cd "$repo" && STUB_EXTRA_OUTPUT=1 INPUT_GEN_BIN=tool-gen \
    INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "extra generated directory in output accepted"
fi
repo="$tmp/repo-extra-cwd"
make_repo "$repo"
if (cd "$repo" && STUB_EXTRA_CWD=1 INPUT_GEN_BIN=tool-gen \
    INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "extra generated directory in working tree accepted"
fi

# The same extra directory fails in in-place mode, and a tracked
# file outside the asset directories changing fails both modes.
repo="$tmp/repo-extra-inplace"
make_repo "$repo"
if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool STUB_EXTRA_CWD=1 \
    INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool INPUT_MODE=in-place \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "extra generated directory accepted in in-place mode"
fi
repo="$tmp/repo-tracked"
make_repo "$repo"
printf 'tracked\n' > "$repo/tracked.txt"
git -C "$repo" add -A
git -C "$repo" commit -q -m tracked
if (cd "$repo" && STUB_WRITE_TRACKED=1 INPUT_GEN_BIN=tool-gen \
    INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "tracked file change outside assets accepted"
fi
git -C "$repo" checkout -q -- tracked.txt
if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool \
    STUB_WRITE_TRACKED=1 INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_MODE=in-place \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "tracked file change accepted in in-place mode"
fi

# A supplied output directory holding an entry outside the asset
# directories fails before any cargo call.
repo="$tmp/repo-supplied-extra"
make_repo "$repo"
mkdir -p "$tmp/supplied-extra/man" "$tmp/supplied-extra/extra-dir"
: > "$CARGO_LOG"
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    INPUT_OUTPUT_DIR="$tmp/supplied-extra" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "supplied output-dir extra entry accepted"
fi
[ ! -s "$CARGO_LOG" ] || fail "cargo called for supplied extra entry"

# A dash-named output directory is a path, not an option.
repo="$tmp/repo-dash-output"
make_repo "$repo"
(cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  INPUT_OUTPUT_DIR=-out \
  bash "$script_dir/assets-drift.sh") \
  || fail "dash output-dir rejected"

# A working-tree change outside the asset directories fails in
# both modes, in existing directories and for untracked and
# ignored files alike: creating, modifying, and deleting one is
# generated output nobody committed or compared. The fixture
# holds a pre-existing untracked directory and ignored file; an
# unchanged run over them passes.
outside_repo() {
  local repo="$1"
  make_repo "$repo"
  mkdir -p "$repo/src" "$repo/scratch"
  printf '*.gen\n' > "$repo/.gitignore"
  printf 'keep\n' > "$repo/src/keep.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m src
  printf 'old\n' > "$repo/scratch/old.txt"
  printf 'old\n' > "$repo/src/old.gen"
  mkdir -p "$repo/sub/.git"
  printf 'old\n' > "$repo/sub/.git/config"
}
outside_case() {
  local name="$1" mode="$2" stub_eval="$3"
  repo="$tmp/repo-outside-$name"
  outside_repo "$repo"
  if [ "$mode" = "in-place" ]; then
    if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool \
        STUB_EVAL="$stub_eval" INPUT_GEN_BIN=tool-gen \
        INPUT_PACKAGE=tool INPUT_MODE=in-place \
        INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
        bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
      fail "outside change accepted in in-place mode: $name"
    fi
  else
    if (cd "$repo" && STUB_EVAL="$stub_eval" INPUT_GEN_BIN=tool-gen \
        INPUT_PACKAGE=tool \
        INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
        bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
      fail "outside change accepted in output-dir mode: $name"
    fi
  fi
}
repo="$tmp/repo-outside-clean"
outside_repo "$repo"
(cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
  INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
  bash "$script_dir/assets-drift.sh") \
  || fail "pre-existing untracked and ignored files rejected"
outside_case ignored-create output-dir \
  "printf 'evil\n' > src/evil.gen"
outside_case ignored-create-inplace in-place \
  "printf 'evil\n' > src/evil.gen"
outside_case untracked-add output-dir \
  "printf 'evil\n' > scratch/evil.txt"
outside_case untracked-modify in-place \
  "printf 'changed\n' > scratch/old.txt"
outside_case untracked-delete output-dir \
  "rm scratch/old.txt"
outside_case ignored-modify in-place \
  "printf 'changed\n' > src/old.gen"
outside_case ignored-delete output-dir \
  "rm src/old.gen"
outside_case asset-modify output-dir \
  "printf 'changed\n' > crates/tool/man/tool.1"
# A mode-only change, a touch, a hard link into the excluded
# target directory, a replacement with identical contents, and a
# change inside a nested .git directory are working-tree changes
# outside the asset directories in both modes.
outside_case mode-file output-dir "chmod 600 src/keep.txt"
outside_case mode-file-inplace in-place "chmod 600 scratch/old.txt"
outside_case setuid output-dir "chmod u+s src/keep.txt"
outside_case mode-dir in-place "chmod 700 src"
outside_case touch-file output-dir \
  "python3 -c 'import os; os.utime(\"src/keep.txt\", (1000000000, 1000000000))'"
outside_case hardlink output-dir \
  "mkdir -p target; ln src/keep.txt target/link"
outside_case replace-identical in-place \
  "rm scratch/old.txt; printf 'old\\n' > scratch/old.txt"
outside_case nested-git-modify in-place \
  "printf 'evil\\n' > sub/.git/config"
outside_case nested-git-delete output-dir "rm sub/.git/config"
outside_case nested-git-create output-dir \
  "mkdir -p scratch/.git; printf 'x\\n' > scratch/.git/config"
if python3 -c 'import os, sys; sys.exit(0 if hasattr(os, "setxattr") else 1)'; then
  outside_case xattr output-dir \
    "python3 -c 'import os; os.setxattr(\"src/keep.txt\", \"user.test\", b\"evil\")'"
fi

# An entry outside the asset directories that cannot be read
# fails before any cargo call in both modes: what cannot be read
# cannot be shown unchanged, and a generator chmodding it back
# after a change would leave no trace in the snapshot. The
# committed assets survive the in-place failure.
for mode in output-dir in-place; do
  repo="$tmp/repo-unreadable-$mode"
  outside_repo "$repo"
  chmod 000 "$repo/src/keep.txt"
  : > "$CARGO_LOG"
  if [ "$mode" = "in-place" ]; then
    if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool \
        INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
        INPUT_MODE=in-place \
        INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
        bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
      fail "unreadable file accepted in in-place mode"
    fi
  else
    if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
        INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
        bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
      fail "unreadable file accepted in output-dir mode"
    fi
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for unreadable: $mode"
  grep -qx page "$repo/crates/tool/man/tool.1" \
    || fail "committed assets destroyed for unreadable: $mode"
  chmod 644 "$repo/src/keep.txt"
done
repo="$tmp/repo-unreadable-dir"
outside_repo "$repo"
chmod 000 "$repo/scratch"
: > "$CARGO_LOG"
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "unreadable directory accepted"
fi
[ ! -s "$CARGO_LOG" ] || fail "cargo called for unreadable directory"
chmod 755 "$repo/scratch"

# A .git file naming the git directory is a working-tree entry:
# rewriting it fails, unlike the checkout's own .git directory,
# whose index the caller's git commands refresh.
repo="$tmp/repo-git-file"
make_repo "$repo"
mv "$repo/.git" "$tmp/gitdir-file"
printf 'gitdir: %s\n' "$tmp/gitdir-file" > "$repo/.git"
if (cd "$repo" && STUB_EVAL='printf "gitdir: /evil\n" > .git' \
    INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail ".git file change accepted"
fi

# Dot and empty components in an asset directory spelling name
# the same directory in both modes.
for spelling in "./man ./completions" "man/ completions/" \
    "man/. completions/."; do
  repo="$tmp/repo-spelling"
  rm -rf "$repo"
  mkdir -p "$repo/man" "$repo/completions"
  printf 'page\n' > "$repo/man/tool.1"
  printf 'complete\n' > "$repo/completions/tool.bash"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m base
  (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_MODE=in-place \
    INPUT_ASSET_DIRS="$spelling" \
    bash "$script_dir/assets-drift.sh") \
    || fail "in-place asset spelling rejected: $spelling"
  (cd "$repo" && INPUT_GEN_BIN=tool-gen \
    INPUT_ASSET_DIRS="$spelling" \
    bash "$script_dir/assets-drift.sh") \
    || fail "output-dir asset spelling rejected: $spelling"
done

# A symlinked asset directory fails before any cargo call, with
# or without a trailing slash, and the link target survives. A
# symlink component above the asset directory fails the same way.
for spelling in manlink manlink/ linkdir/man; do
  repo="$tmp/repo-symlink-asset"
  rm -rf "$repo" "$tmp/victim"
  make_repo "$repo"
  mkdir -p "$tmp/victim"
  printf 'keep\n' > "$tmp/victim/keep.txt"
  ln -s "$tmp/victim" "$repo/manlink"
  ln -s crates/tool "$repo/linkdir"
  : > "$CARGO_LOG"
  if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
      INPUT_MODE=in-place \
      INPUT_ASSET_DIRS="$spelling crates/tool/completions" \
      bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
    fail "symlinked asset directory accepted: $spelling"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for symlink: $spelling"
  grep -qx keep "$tmp/victim/keep.txt" \
    || fail "symlink target destroyed: $spelling"
done

# A .git asset directory fails before any cargo call in both
# modes, at the top level, under it, and nested: in-place
# removal would destroy repository metadata. The .git
# directory survives.
repo="$tmp/repo-git-assets"
make_repo "$repo"
mkdir -p "$repo/sub/.git"
for dirs in ".git" ".git/hooks" "./.git" "sub/.git" \
    "sub/.git/hooks"; do
  for mode in output-dir in-place; do
    : > "$CARGO_LOG"
    if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
        INPUT_MODE="$mode" INPUT_ASSET_DIRS="$dirs" \
        bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
      fail ".git asset-dirs accepted: $dirs ($mode)"
    fi
    [ ! -s "$CARGO_LOG" ] \
      || fail "cargo called for .git asset-dirs: $dirs ($mode)"
  done
done
[ -d "$repo/.git" ] || fail ".git directory destroyed"

# Cargo target output inside the tree passes in both modes, at
# the top level and nested: it is build output, not generated
# assets outside the asset directories.
for mode in output-dir in-place; do
  repo="$tmp/repo-nested-target-$mode"
  outside_repo "$repo"
  if [ "$mode" = "in-place" ]; then
    (cd "$repo" && STUB_INPLACE_PARENT=crates/tool \
      STUB_EVAL='mkdir -p crates/foo/target/debug target; printf "bin\n" > crates/foo/target/debug/tool; printf "bin\n" > target/tool' \
      INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
      INPUT_MODE=in-place \
      INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
      bash "$script_dir/assets-drift.sh") \
      || fail "nested target output rejected in in-place mode"
  else
    (cd "$repo" && \
      STUB_EVAL='mkdir -p crates/foo/target/debug target; printf "bin\n" > crates/foo/target/debug/tool; printf "bin\n" > target/tool' \
      INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
      INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
      bash "$script_dir/assets-drift.sh") \
      || fail "nested target output rejected in output-dir mode"
  fi
done

# An asset directory with a target component fails before any
# cargo call in both modes, nested or trailing: the snapshot
# exempts target directories, so assets under one could change
# uncompared.
repo="$tmp/repo-target-assets"
make_repo "$repo"
mkdir -p "$repo/crates/target/man" "$repo/crates/man/target"
for dirs in "crates/target/man" "crates/target" \
    "crates/man/target" "target"; do
  for mode in output-dir in-place; do
    : > "$CARGO_LOG"
    if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
        INPUT_MODE="$mode" INPUT_ASSET_DIRS="$dirs" \
        bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
      fail "target-component asset-dirs accepted: $dirs ($mode)"
    fi
    [ ! -s "$CARGO_LOG" ] \
      || fail "cargo called for target asset-dirs: $dirs ($mode)"
  done
done

# A tracked file under a target directory is source, not build
# output: the generator changing one fails in both modes, at
# the top level and nested, even though untracked target output
# passes above.
for mode in output-dir in-place; do
  repo="$tmp/repo-tracked-target-$mode"
  make_repo "$repo"
  mkdir -p "$repo/target" "$repo/sub/target"
  printf 'keep\n' > "$repo/target/keep.txt"
  printf 'keep\n' > "$repo/sub/target/keep.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m tracked-target
  for tracked in target/keep.txt sub/target/keep.txt; do
    if [ "$mode" = "in-place" ]; then
      if (cd "$repo" && STUB_INPLACE_PARENT=crates/tool \
          STUB_EVAL="printf 'changed\\n' > $tracked" \
          INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
          INPUT_MODE=in-place \
          INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
          bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
        fail "tracked $tracked change accepted in in-place mode"
      fi
    else
      if (cd "$repo" && \
          STUB_EVAL="printf 'changed\\n' > $tracked" \
          INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
          INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
          bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
        fail "tracked $tracked change accepted in output-dir mode"
      fi
    fi
    git -C "$repo" checkout -q -- "$tracked"
  done
done

# Overlapping asset directories and spellings naming the working
# directory itself fail before any cargo call.
repo="$tmp/repo-overlap-assets"
make_repo "$repo"
for dirs in "crates/tool crates/tool/man" "." "./" "crates/.." \
    "target/man"; do
  : > "$CARGO_LOG"
  if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
      INPUT_ASSET_DIRS="$dirs" \
      bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
    fail "overlapping asset-dirs accepted: $dirs"
  fi
  [ ! -s "$CARGO_LOG" ] || fail "cargo called for asset-dirs: $dirs"
done

# A generated asset directory that is a symlink to the committed
# assets compares against itself and fails.
repo="$tmp/repo-generated-symlink"
make_repo "$repo"
if (cd "$repo" && INPUT_GEN_BIN=tool-gen INPUT_PACKAGE=tool \
    STUB_EVAL='rm -rf "$out/man"; ln -s "$PWD/crates/tool/man" "$out/man"' \
    INPUT_ASSET_DIRS="crates/tool/man crates/tool/completions" \
    bash "$script_dir/assets-drift.sh") > /dev/null 2>&1; then
  fail "generated symlink asset directory accepted"
fi

# Validate: empty features shares the default generation, the
# gen default is unset-only, and cache-workspaces reaches the
# validator (whitespace, or set with cache off, fails).
gen_fragment=$(CACHE_KEY_FEATURES=gen \
  python3 "$script_dir/../setup-rust/cache-key.py")
: > "$tmp/out"
ACTION_PATH="$script_dir" ASSETS_FEATURES='' \
  GITHUB_OUTPUT="$tmp/out" GITHUB_ENV="$tmp/env" \
  bash "$script_dir/validate.sh" > /dev/null 2>&1 \
  || fail "validate empty features"
grep -qx 'shared-key=rust-default' "$tmp/out" \
  || fail "validate empty features fragment: $(cat "$tmp/out")"
: > "$tmp/out"
ACTION_PATH="$script_dir" \
  GITHUB_OUTPUT="$tmp/out" GITHUB_ENV="$tmp/env" \
  bash "$script_dir/validate.sh" > /dev/null 2>&1 \
  || fail "validate unset features"
grep -qx "shared-key=rust-$gen_fragment" "$tmp/out" \
  || fail "validate unset features fragment: $(cat "$tmp/out")"
ACTION_PATH="$script_dir" CACHE_WORKSPACES='   ' \
  bash "$script_dir/validate.sh" > /dev/null 2>&1 \
  && fail "validate whitespace cache-workspaces accepted"
ACTION_PATH="$script_dir" CACHE=false \
  CACHE_WORKSPACES='fixture -> target' \
  bash "$script_dir/validate.sh" > /dev/null 2>&1 \
  && fail "validate cache-workspaces with cache off accepted"
ACTION_PATH="$script_dir" CACHE=false \
  GITHUB_OUTPUT="$tmp/out" GITHUB_ENV="$tmp/env" \
  bash "$script_dir/validate.sh" > /dev/null 2>&1 \
  || fail "validate cache off defaults"
# shellcheck disable=SC2016
grep -q 'CACHE_WORKSPACES: ${{ inputs.cache-workspaces }}' \
  "$script_dir/action.yml" \
  || fail "cache-workspaces not forwarded to validator"
ACTION_PATH="$script_dir" CACHE_RESTORE_ONLY=true \
  GITHUB_OUTPUT="$tmp/out" GITHUB_ENV="$tmp/env" \
  bash "$script_dir/validate.sh" > /dev/null 2>&1 \
  || fail "validate restore-only"
ACTION_PATH="$script_dir" CACHE=false CACHE_RESTORE_ONLY=true \
  bash "$script_dir/validate.sh" > /dev/null 2>&1 \
  && fail "validate restore-only with cache off accepted"


# The validate step pins the setup-rust inputs this action
# does not forward against an inherited job environment.
grep -qF 'TARGETS: ""' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: TARGETS"
grep -qF 'CACHE_ON_FAILURE: "true"' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: CACHE_ON_FAILURE"
grep -qF 'CACHE_SAVE_IF_MAIN: "true"' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: CACHE_SAVE_IF_MAIN"
grep -qF 'CACHE_TARGETS: "true"' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: CACHE_TARGETS"
grep -qF 'CACHE_PREFIX_KEY: ""' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: CACHE_PREFIX_KEY"
grep -qF 'SCCACHE: "false"' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: SCCACHE"
grep -qF 'LINKER: "none"' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: LINKER"
grep -qF 'NEXTEST: "false"' "$script_dir/action.yml" \
  || fail "action does not pin inherited job env: NEXTEST"

echo "assets-drift tests passed"
