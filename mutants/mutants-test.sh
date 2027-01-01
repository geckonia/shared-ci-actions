#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/bin" "$tmp/src" "$tmp/cargo-home/bin"
echo 'fn main() {}' >"$tmp/src/lib.rs"
echo 'fn other() {}' >"$tmp/src/other.rs"
cat >"$tmp/cargo-home/bin/cargo-mutants" <<'EOF'
#!/usr/bin/env bash
# The real binary is a cargo subcommand: argv[1] is mutants.
if [ "${1:-}" != mutants ]; then
  echo "error: unexpected argument '${1:-}'" >&2
  exit 2
fi
shift
if [ "${1:-}" = --version ]; then
  echo "cargo-mutants ${STUB_VERSION:-25.3.1}"
  exit 0
fi
printf 'mutants %s\n' "$*" >>"$CARGO_LOG"
for arg in "$@"; do
  if [ "$arg" = "--list" ]; then
    if [ "${LIST_RC:-0}" -ne 0 ]; then exit "$LIST_RC"; fi
    if [ -e "$CARGO_LOG.fail-next-list" ]; then
      fail_skip=$(cat "$CARGO_LOG.fail-next-list")
      if [ "$fail_skip" -gt 0 ]; then
        echo $((fail_skip - 1)) >"$CARGO_LOG.fail-next-list"
      else
        rm -f "$CARGO_LOG.fail-next-list"
        exit 2
      fi
    fi
    case " $* " in
      *" --shard "*)
        if [ "${LIST_SHARD_RC:-0}" -ne 0 ]; then exit "$LIST_SHARD_RC"; fi
        # With a sized scope the shard list models the pinned
        # tool's shard share sizes: shares differing by at most
        # one, earlier shards taking the remainder. Membership
        # order is the tool's; only the sizes are modelled.
        if [ -n "${LIST_TOTAL_COUNT:-}" ] \
            || [ -n "${LIST_LIB_COUNT:-}" ] \
            || [ -n "${LIST_OTHER_COUNT:-}" ]; then
          total=${LIST_TOTAL_COUNT:-$(( ${LIST_LIB_COUNT:-0} + ${LIST_OTHER_COUNT:-0} ))}
          shard_k=; shard_n=; prev=
          for a in "$@"; do
            if [ "$prev" = --shard ]; then
              shard_k=${a%%/*}; shard_n=${a##*/}
            fi
            prev=$a
          done
          n=$(( total / shard_n ))
          [ "$shard_k" -lt $(( total % shard_n )) ] && n=$((n + 1))
        else
          n=${LIST_SHARD_COUNT:-1}
        fi
        i=0
        while [ "$i" -lt "$n" ]; do
          echo "shard mutant $i"; i=$((i + 1))
        done
        exit 0
        ;;
    esac
    # The combined list sums the per-file counts; a list naming
    # no file is the whole-workspace count. LIST_DROP_ONCE and
    # LIST_DROP_ALWAYS model an enumeration naming at most one
    # file returning one mutant short, once or every time;
    # LIST_DROP_COMBINED_ONCE/ALWAYS shorten only a multi-file
    # combined listing, leaving per-file counts correct, and
    # LIST_DROP_WORKSPACE_TOTAL_ALWAYS shortens the first of
    # each whole-workspace pair (the total, not its cross-check)
    # on every enumeration. LIST_FAIL_RECOUNT fails the first
    # listing of the recount a dropped count provokes: armed by
    # a combined drop at once, or by a workspace total drop
    # after the cross-check that establishes the disagreement.
    n=0; file_count=0
    for a in "$@"; do
      case "$a" in
        --file=src/lib.rs)
          n=$((n + ${LIST_LIB_COUNT:-3})); file_count=$((file_count + 1)) ;;
        --file=src/other.rs)
          n=$((n + ${LIST_OTHER_COUNT:-2})); file_count=$((file_count + 1)) ;;
        --file=*) n=$((n + 1)); file_count=$((file_count + 1)) ;;
      esac
    done
    if [ "$file_count" -eq 0 ]; then
      n=${LIST_TOTAL_COUNT:-5}
    fi
    if [ "$file_count" -ge 2 ]; then
      if [ "${LIST_DROP_COMBINED_ALWAYS:-0}" = 1 ]; then
        n=$((n - 1))
      elif [ "${LIST_DROP_COMBINED_ONCE:-0}" = 1 ] \
          && [ ! -e "$CARGO_LOG.drop-combined-once" ]; then
        : >"$CARGO_LOG.drop-combined-once"
        n=$((n - 1))
        if [ "${LIST_FAIL_RECOUNT:-0}" = 1 ]; then
          echo 0 >"$CARGO_LOG.fail-next-list"
        fi
      fi
    elif [ "$file_count" -eq 0 ] \
        && [ "${LIST_DROP_WORKSPACE_TOTAL_ALWAYS:-0}" = 1 ]; then
      workspace_listings=0
      [ -e "$CARGO_LOG.workspace-listings" ] \
        && workspace_listings=$(cat "$CARGO_LOG.workspace-listings")
      workspace_listings=$((workspace_listings + 1))
      echo "$workspace_listings" >"$CARGO_LOG.workspace-listings"
      [ $((workspace_listings % 2)) -eq 1 ] && n=$((n - 1))
    elif [ "${LIST_DROP_ALWAYS:-0}" = 1 ]; then
      n=$((n - 1))
    elif [ "${LIST_DROP_ONCE:-0}" = 1 ] \
        && [ ! -e "$CARGO_LOG.drop-once" ]; then
      : >"$CARGO_LOG.drop-once"
      n=$((n - 1))
      if [ "$file_count" -eq 0 ] \
          && [ "${LIST_FAIL_RECOUNT:-0}" = 1 ]; then
        echo 1 >"$CARGO_LOG.fail-next-list"
      fi
    fi
    i=0
    while [ "$i" -lt "$n" ]; do
      echo "m$i"; i=$((i + 1))
    done
    exit 0
  fi
done
mkdir -p mutants.out
emit() {
  local name=$1 count=$2 i
  : >"mutants.out/$name.txt"
  for ((i = 1; i <= count; i++)); do
    echo "$name mutant $i" >>"mutants.out/$name.txt"
  done
}
emit caught "${CAUGHT:-2}"
emit missed "${MISSED:-0}"
emit timeout "${TIMEDOUT:-0}"
emit unviable "${UNVIABLE:-1}"
if [ "${UNREADABLE_CAUGHT:-0}" -eq 1 ]; then
  chmod 000 mutants.out/caught.txt
fi
if [ "${UNREADABLE_MISSED:-0}" -eq 1 ]; then
  chmod 000 mutants.out/missed.txt
fi
if [ "${CAUGHT_DIR:-0}" -eq 1 ]; then
  rm mutants.out/caught.txt; mkdir mutants.out/caught.txt
fi
if [ "${MISSED_UNTERMINATED:-0}" -eq 1 ]; then
  printf 'missed mutant unterminated' >mutants.out/missed.txt
fi
exit "${MUTANTS_RC:-0}"
EOF
chmod +x "$tmp/cargo-home/bin/cargo-mutants"
run() {
  (cd "$tmp" && PATH="${PATH_OVERRIDE-$tmp/bin:$PATH}" CARGO_LOG="$tmp/cargo.log" \
    CARGO_HOME="$tmp/cargo-home" \
    GITHUB_STEP_SUMMARY="${SUMMARY-$tmp/summary.md}" \
    GITHUB_OUTPUT="${OUTPUT-$tmp/output.txt}" \
    MUTANTS_VERSION=25.3.1 MUTANTS_SHARD="${SHARD-1}" MUTANTS_SHARDS="${SHARDS-16}" \
    MUTANTS_ROTATE_SLICE="${ROTATE-false}" MUTANTS_ROTATION="${ROTATION-}" \
    MUTANTS_FILES="${FILES-src/lib.rs}" \
    MUTANTS_ARGS="${ARGS---no-shuffle}" WORKING_DIRECTORY="${WD-.}" \
    MUTANTS_DIFF_BASE="${DIFF_BASE:-}" \
    MUTANTS_MAX_SHARDS="${MAX_SHARDS-16}" \
    MUTANTS_MAX_MUTANTS="${MAX_MUTANTS-12}" \
    MUTANTS_BUDGET_MINUTES="${BUDGET-45}" \
    MUTANTS_CACHE="${CACHE-true}" \
    MUTANTS_CACHE_SHARED_KEY="${CACHE_SHARED_KEY-rust}" \
    MUTANTS_CACHE_WORKSPACES="${CACHE_WORKSPACES-. -> target}" \
    MUTANTS_COPY_VCS="${COPY_VCS-true}" \
    MUTANTS_VALIDATE_ONLY="${VALIDATE_ONLY:-}" \
    TMPDIR=/tmp \
    LIST_SHARD_COUNT="${LIST_SHARD_COUNT:-3}" \
    LIST_TOTAL_COUNT="${LIST_TOTAL_COUNT:-}" \
    LIST_LIB_COUNT="${LIST_LIB_COUNT:-}" \
    LIST_OTHER_COUNT="${LIST_OTHER_COUNT:-}" \
    LIST_SHARD_RC="${LIST_SHARD_RC:-0}" \
    LIST_DROP_ONCE="${LIST_DROP_ONCE:-0}" \
    LIST_DROP_ALWAYS="${LIST_DROP_ALWAYS:-0}" \
    LIST_DROP_COMBINED_ONCE="${LIST_DROP_COMBINED_ONCE:-0}" \
    LIST_DROP_COMBINED_ALWAYS="${LIST_DROP_COMBINED_ALWAYS:-0}" \
    LIST_DROP_WORKSPACE_TOTAL_ALWAYS="${LIST_DROP_WORKSPACE_TOTAL_ALWAYS:-0}" \
    LIST_FAIL_RECOUNT="${LIST_FAIL_RECOUNT:-0}" \
    STUB_TIMEOUT_RC="${STUB_TIMEOUT_RC:-124}" \
    STUB_VERSION="${STUB_VERSION:-25.3.1}" LIST_RC="${LIST_RC:-0}" \
    MUTANTS_RC="${MUTANTS_RC:-0}" CAUGHT="${CAUGHT:-2}" \
    MISSED="${MISSED:-0}" TIMEDOUT="${TIMEDOUT:-0}" \
    UNVIABLE="${UNVIABLE:-1}" \
    MISSED_UNTERMINATED="${MISSED_UNTERMINATED:-0}" \
    UNREADABLE_CAUGHT="${UNREADABLE_CAUGHT:-0}" \
    UNREADABLE_MISSED="${UNREADABLE_MISSED:-0}" \
    CAUGHT_DIR="${CAUGHT_DIR:-0}" \
    bash "$here/mutants.sh")
}
reset_case() {
  : >"$tmp/cargo.log"; : >"$tmp/summary.md"; : >"$tmp/output.txt"
  rm -rf "$tmp/mutants.out" "$tmp/sub/mutants.out"
  rm -f "$tmp/bin/timeout" "$tmp/bin/gtimeout" "$tmp/bin/gnutimeout" "$tmp/bin/date" "$tmp/bin/python3" "$tmp/bin/stat" "$tmp/bin/mktemp" "$tmp/cargo.log.date-count" "$tmp/cargo.log.drop-once" "$tmp/cargo.log.drop-combined-once" "$tmp/cargo.log.fail-next-list" "$tmp/cargo.log.workspace-listings"
  unset SUMMARY OUTPUT SHARD SHARDS ROTATE ROTATION FILES ARGS DIFF_BASE MAX_SHARDS MAX_MUTANTS BUDGET STUB_VERSION LIST_RC MUTANTS_RC \
    CAUGHT MISSED TIMEDOUT UNVIABLE MISSED_UNTERMINATED UNREADABLE_CAUGHT UNREADABLE_MISSED CAUGHT_DIR \
    WD CACHE CACHE_SHARED_KEY CACHE_WORKSPACES COPY_VCS VALIDATE_ONLY LIST_SHARD_COUNT LIST_TOTAL_COUNT LIST_LIB_COUNT LIST_OTHER_COUNT LIST_SHARD_RC LIST_DROP_ONCE LIST_DROP_ALWAYS LIST_DROP_COMBINED_ONCE LIST_DROP_COMBINED_ALWAYS LIST_DROP_WORKSPACE_TOTAL_ALWAYS LIST_FAIL_RECOUNT STUB_TIMEOUT_RC PATH_OVERRIDE
}
expect_rc() {
  local want=$1; shift
  set +e; run >"$tmp/log" 2>&1; local rc=$?; set -e
  [ "$rc" -eq "$want" ] || { cat "$tmp/log"; fail "exit $rc, want $want"; }
}
grep_q() { grep -qF -- "$1" "$2" || { cat "$2"; fail "missing '$1' in $2"; }; }

# Happy path: per-file list counts, summary, outputs.
reset_case; expect_rc 0
grep -qx 'mutants --list --file=src/lib.rs' "$tmp/cargo.log" || fail "list run"
grep -qx 'mutants --list --shard 1/16 --file=src/lib.rs' "$tmp/cargo.log" || fail "shard list run"
grep_q 'shard mutants: 3' "$tmp/summary.md"
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' "$tmp/cargo.log" || fail "shard run"
grep_q '| src/lib.rs | 3 |' "$tmp/summary.md"
grep_q '| total | 3 |' "$tmp/summary.md"
grep_q 'shard 1/16 (exit 0)' "$tmp/summary.md"
grep_q 'Every tested mutant in this shard was caught (2 caught, 1 unviable).' "$tmp/summary.md"
grep_q '| 2 | 0 | 0 | 1 |' "$tmp/summary.md"
grep_q 'result=caught' "$tmp/output.txt"
grep_q 'exit-code=0' "$tmp/output.txt"
grep_q 'caught=2' "$tmp/output.txt"
grep_q 'missed=0' "$tmp/output.txt"
grep_q 'timeout=0' "$tmp/output.txt"
grep_q 'unviable=1' "$tmp/output.txt"

# Survivors: exit 2 preserved, named in summary and outputs.
reset_case; MUTANTS_RC=2 MISSED=2 LIST_SHARD_COUNT=5 expect_rc 2
grep_q '2 survived: behaviour pinned by no test.' "$tmp/summary.md"
[ "$(grep -c '^result=' "$tmp/output.txt")" -eq 1 ] \
  || fail "exit trap repeated an emitted result"
grep_q '### missed' "$tmp/summary.md"
grep_q 'missed mutant 2' "$tmp/summary.md"
grep_q 'result=survivors' "$tmp/output.txt"
grep_q 'exit-code=2' "$tmp/output.txt"
grep_q 'missed=2' "$tmp/output.txt"
grep -q 'timed out' "$tmp/summary.md" && fail "survivor run claims timeouts"

# Timeouts: exit 3 preserved, distinct from survivors.
reset_case; MUTANTS_RC=3 TIMEDOUT=1 LIST_SHARD_COUNT=4 expect_rc 3
grep_q '1 timed out: neither caught nor survivors.' "$tmp/summary.md"
grep_q '### timeout' "$tmp/summary.md"
grep_q 'result=timeouts' "$tmp/output.txt"
grep_q 'exit-code=3' "$tmp/output.txt"
grep_q 'timeout=1' "$tmp/output.txt"
grep -q 'survived' "$tmp/summary.md" && fail "timeout run claims survivors"

# Both: cargo reports the timeout ahead (exit 3); the summary and
# result must still name the survivor behind it.
reset_case; MUTANTS_RC=3 MISSED=1 TIMEDOUT=1 LIST_SHARD_COUNT=5 expect_rc 3
grep_q '1 survived' "$tmp/summary.md"
grep_q '1 timed out' "$tmp/summary.md"
grep_q 'result=survivors-and-timeouts' "$tmp/output.txt"

# Baseline failure and tool failure stay distinct.
reset_case; MUTANTS_RC=4 CAUGHT=0 UNVIABLE=0 expect_rc 4
grep_q 'The unmutated tests failed' "$tmp/summary.md"
grep_q 'result=baseline-failed' "$tmp/output.txt"
reset_case; MUTANTS_RC=4 MISSED=1 expect_rc 4
grep_q 'result=baseline-failed' "$tmp/output.txt"
reset_case; MUTANTS_RC=5 CAUGHT=0 UNVIABLE=0 expect_rc 5
grep_q 'cargo-mutants itself failed' "$tmp/summary.md"
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'exit-code=5' "$tmp/output.txt"

# Counts contradicting a zero exit raise it: a survivor or timeout
# in the counts never leaves a green shard.
reset_case; MUTANTS_RC=0 MISSED=1 LIST_SHARD_COUNT=4 expect_rc 2
grep_q 'result=survivors' "$tmp/output.txt"
grep_q 'exit-code=2' "$tmp/output.txt"
reset_case; MUTANTS_RC=0 MISSED=1 TIMEDOUT=1 LIST_SHARD_COUNT=5 expect_rc 3
grep_q 'result=survivors-and-timeouts' "$tmp/output.txt"

# Whole workspace: total list count, no --file anywhere.
reset_case; FILES='' expect_rc 0
grep -qx 'mutants --list' "$tmp/cargo.log" || fail "workspace list"
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16' "$tmp/cargo.log" || fail "workspace shard run"
grep_q 'total mutants: 5' "$tmp/summary.md"
grep_q 'workspace shard 1/16 (exit 0)' "$tmp/summary.md"

# Duplicate scope files count once.
reset_case; FILES=$'src/lib.rs\nsrc/lib.rs\nsrc/other.rs' expect_rc 0
grep_q '| total | 5 |' "$tmp/summary.md"
[ "$(grep -c -- '--file=src/lib.rs' "$tmp/cargo.log")" -eq 4 ] \
  || { cat "$tmp/cargo.log"; fail "duplicate file not deduped"; }

reset_case; FILES=$'src/lib.rs\n./src/lib.rs' expect_rc 0
grep_q '| total | 3 |' "$tmp/summary.md"

ln -sf lib.rs "$tmp/src/link.rs"
reset_case; FILES=$'src/lib.rs\nsrc/link.rs' expect_rc 0
grep_q '| total | 3 |' "$tmp/summary.md"

# An alias named before its target does not take the scope slot:
# the non-symlink spelling is the one cargo-mutants lists.
ln -sf lib.rs "$tmp/src/aaa.rs"
reset_case; FILES=$'src/aaa.rs\nsrc/lib.rs' expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "alias-first files dedup"; }
grep -q 'aaa.rs' "$tmp/cargo.log" && fail "alias scoped instead of target"
rm -f "$tmp/src/aaa.rs"
# Hardlink names are both real names; keeping both keeps the
# module spelling in scope whichever one it is.
ln "$tmp/src/other.rs" "$tmp/src/aaa-hard.rs"
reset_case; FILES=$'src/aaa-hard.rs\nsrc/other.rs' expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/aaa-hard.rs --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "hardlink names both scoped"; }
rm -f "$tmp/src/aaa-hard.rs"

# Scope spelling matrix: every accepted spelling of one file
# canonicalises to the working-directory-relative name, and
# outside or non-regular scope fails closed with outputs.
ln -s src "$tmp/linkdir"
ln -s lib.rs "$tmp/src/alias.rs"
for spelling in src/lib.rs ./src/lib.rs src/./lib.rs src//lib.rs \
    src/../src/lib.rs "$tmp/src/lib.rs" linkdir/lib.rs src/alias.rs; do
  reset_case; FILES=$spelling expect_rc 0
  grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs" \
    "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "spelling $spelling not canonical"; }
done
printf "fn outside() {}\n" >"$tmp-outside.rs"
ln -s "../../$(basename "$tmp")-outside.rs" "$tmp/src/outside-link.rs"
mkfifo "$tmp/src/pipe.rs"
for spelling in "../$(basename "$tmp")-outside.rs" "$tmp-outside.rs" \
    src/outside-link.rs src src/pipe.rs; do
  reset_case; FILES=$spelling expect_rc 1
  grep_q "result=tool-failed" "$tmp/output.txt"
  grep_q "exit-code=1" "$tmp/output.txt"
  [ ! -s "$tmp/cargo.log" ] || fail "outside/non-regular scope $spelling ran"
done
rm -rf "$tmp/linkdir" "$tmp/src/alias.rs" "$tmp/src/outside-link.rs" \
  "$tmp/src/pipe.rs" "$tmp-outside.rs"
# A hardlink alias alone scopes every tree name of the inode:
# the module spelling is one of them, whichever was named.
ln "$tmp/src/other.rs" "$tmp/src/aaa-hard.rs"
for spelling in src/aaa-hard.rs src/other.rs; do
  reset_case; FILES=$spelling expect_rc 0
  grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/aaa-hard.rs --file=src/other.rs" \
    "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "hardlink $spelling names"; }
done
rm -f "$tmp/src/aaa-hard.rs"
# Hardlink names are every tree name: nested .git/target/
# mutants.out and non-.rs names count, whichever name is named.
mkdir -p "$tmp/src/target" "$tmp/src/mutants.out" "$tmp/src/.git"
ln "$tmp/src/other.rs" "$tmp/src/target/mod.rs"
ln "$tmp/src/other.rs" "$tmp/src/mutants.out/mod.rs"
ln "$tmp/src/other.rs" "$tmp/src/.git/mod.rs"
ln "$tmp/src/other.rs" "$tmp/src/MOD.RS"
ln "$tmp/src/other.rs" "$tmp/src/mod.txt"
for spelling in src/other.rs src/target/mod.rs src/mod.txt; do
  reset_case; FILES=$spelling expect_rc 0
  grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/.git/mod.rs --file=src/MOD.RS --file=src/mod.txt --file=src/mutants.out/mod.rs --file=src/other.rs --file=src/target/mod.rs" \
    "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "hardlink tree names $spelling"; }
done
rm -rf "$tmp/src/target" "$tmp/src/mutants.out" "$tmp/src/.git" \
  "$tmp/src/MOD.RS" "$tmp/src/mod.txt"
# Top-level .git/target names are not module names: naming one
# scopes the same remaining names as naming the module file,
# and a hardlink with only pruned names fails closed.
mkdir -p "$tmp/target" "$tmp/.git"
ln "$tmp/src/other.rs" "$tmp/target/mod.rs"
ln "$tmp/src/other.rs" "$tmp/.git/mod.rs"
for spelling in src/other.rs target/mod.rs .git/mod.rs; do
  reset_case; FILES=$spelling expect_rc 0
  grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/other.rs" \
    "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "pruned hardlink name $spelling"; }
done
rm -rf "$tmp/target" "$tmp/.git"
mkdir -p "$tmp/target"
echo 'fn a() {}' >"$tmp/target/a.rs"
ln "$tmp/target/a.rs" "$tmp/target/b.rs"
reset_case; FILES=target/a.rs expect_rc 1
grep_q "result=tool-failed" "$tmp/output.txt"
[ ! -s "$tmp/cargo.log" ] || fail "only-pruned hardlink ran"
rm -rf "$tmp/target"
# A plain (single-link) name at or under a pruned top-level
# directory fails closed the same way, in validate scope too:
# mutants.out is removed as stale output before the run, and
# .git/target hold no source to mutate. Nested names, a
# surviving hardlink name and a symlink out of mutants.out
# still scope.
mkdir -p "$tmp/src/mutants.out"
echo 'fn a() {}' >"$tmp/src/mutants.out/mod.rs"
ln -s ../mutants.out/mod.rs "$tmp/src/pruned-link.rs"
for spelling in mutants.out/mod.rs mutants.out/caught.txt \
    target/mod.rs .git/mod.rs ./mutants.out/mod.rs \
    "$tmp/mutants.out/mod.rs" src/pruned-link.rs; do
  reset_case
  mkdir -p "$tmp/mutants.out" "$tmp/target" "$tmp/.git"
  echo 'fn a() {}' >"$tmp/mutants.out/mod.rs"
  echo 'fn a() {}' >"$tmp/mutants.out/caught.txt"
  echo 'fn a() {}' >"$tmp/target/mod.rs"
  echo 'fn a() {}' >"$tmp/.git/mod.rs"
  FILES=$spelling expect_rc 1
  grep_q "result=tool-failed" "$tmp/output.txt"
  grep_q "no name outside them" "$tmp/log"
  [ ! -s "$tmp/cargo.log" ] || fail "plain pruned scope $spelling ran"
done
reset_case
mkdir -p "$tmp/mutants.out"; echo 'fn a() {}' >"$tmp/mutants.out/mod.rs"
FILES=mutants.out/mod.rs VALIDATE_ONLY=1 expect_rc 1
grep_q "result=tool-failed" "$tmp/output.txt"
grep -q 'scope=' "$tmp/output.txt" \
  && fail "validate-only pruned scope emitted a scope"
[ ! -s "$tmp/cargo.log" ] || fail "validate-only pruned scope ran"
reset_case; echo 'fn a() {}' >"$tmp/mutants.out"
FILES=mutants.out expect_rc 1
grep_q "no name outside them" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "plain mutants.out file ran"
rm -f "$tmp/mutants.out"
reset_case; FILES=src/mutants.out/mod.rs expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/mutants.out/mod.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "nested mutants.out scope"; }
ln "$tmp/src/other.rs" "$tmp/target/hard.rs"
reset_case; FILES=target/hard.rs expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/other.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "pruned hardlink survivor scope"; }
reset_case
mkdir -p "$tmp/mutants.out"; ln -s ../src/lib.rs "$tmp/mutants.out/link.rs"
FILES=mutants.out/link.rs expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "symlink out of mutants.out scope"; }
rm -rf "$tmp/target" "$tmp/.git" "$tmp/src/mutants.out" \
  "$tmp/src/pruned-link.rs"
# An unreadable directory makes the walk incomplete: a
# hardlinked scope file fails closed instead of scoping the
# names that happened to be readable.
mkdir -p "$tmp/secret"
ln "$tmp/src/other.rs" "$tmp/secret/mod.rs"
chmod 000 "$tmp/secret"
reset_case; FILES=src/other.rs expect_rc 1
grep_q "result=tool-failed" "$tmp/output.txt"
grep_q "cannot be listed completely" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "incomplete hardlink walk ran"
chmod 755 "$tmp/secret"; rm -rf "$tmp/secret"
# Scope order is canonical: input order and spelling cannot
# change the argv for one scope set.
for files in $'src/lib.rs\nsrc/other.rs' $'src/other.rs\nsrc/lib.rs' \
    $'./src/other.rs\nsrc/../src/lib.rs'; do
  reset_case; FILES=$files expect_rc 0
  grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs --file=src/other.rs" \
    "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "scope order $files"; }
done
# Trimmed lines still name their file, but a distinct file
# whose name carries the whitespace makes the spelling
# ambiguous and fails closed.
reset_case; FILES='  src/lib.rs  ' expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "trimmed scope line"; }
printf 'fn space() {}\n' >"$tmp/src/lib.rs "
reset_case; FILES='src/lib.rs ' expect_rc 1
grep_q "result=tool-failed" "$tmp/output.txt"
grep_q "leading or trailing whitespace" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "whitespace-named scope ran"
rm -f "$tmp/src/lib.rs "
# A padded line is refused when any whitespace variant of the
# trimmed name exists, not only the exact typed spelling:
# one-sided, both-sided, tab and longer-run variants, and a
# variant of a glob-character path.
mkdir -p "$tmp/ src" "$tmp/  src" "$tmp/$(printf '\tsrc')"
printf 'fn space() {}\n' >"$tmp/ src/lib.rs"
reset_case; FILES=' src/lib.rs ' expect_rc 1
grep_q "leading or trailing whitespace" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "leading-variant whitespace scope ran"
rm -f "$tmp/ src/lib.rs"
printf 'fn space() {}\n' >"$tmp/src/lib.rs "
reset_case; FILES=' src/lib.rs ' expect_rc 1
[ ! -s "$tmp/cargo.log" ] || fail "trailing-variant whitespace scope ran"
rm -f "$tmp/src/lib.rs "
printf 'fn space() {}\n' >"$tmp/ src/lib.rs "
reset_case; FILES='src/lib.rs ' expect_rc 1
[ ! -s "$tmp/cargo.log" ] || fail "both-variant whitespace scope ran"
rm -f "$tmp/ src/lib.rs "
printf 'fn space() {}\n' >"$tmp/$(printf '\tsrc')/lib.rs"
reset_case; FILES=' src/lib.rs ' expect_rc 1
[ ! -s "$tmp/cargo.log" ] || fail "tab-variant whitespace scope ran"
rm -f "$tmp/$(printf '\tsrc')/lib.rs"
printf 'fn space() {}\n' >"$tmp/  src/lib.rs"
reset_case; FILES=' src/lib.rs ' expect_rc 1
[ ! -s "$tmp/cargo.log" ] || fail "longer-run whitespace scope ran"
rm -rf "$tmp/ src" "$tmp/  src" "${tmp:?}/$(printf '\tsrc')"
mkdir -p "$tmp/[x]/src" "$tmp/  [x]/src"
echo 'fn bracket() {}' >"$tmp/[x]/src/lib.rs"
echo 'fn bracket() {}' >"$tmp/  [x]/src/lib.rs"
reset_case; FILES=' [x]/src/lib.rs ' expect_rc 1
[ ! -s "$tmp/cargo.log" ] || fail "glob-path whitespace scope ran"
rm -rf "$tmp/[x]" "$tmp/  [x]"
reset_case; FILES=' src/lib.rs ' expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "padded line without variant"; }
# Unhandled failures before the run still emit a verdict.
# The mktemp failure is stubbed: BSD mktemp ignores a bogus
# TMPDIR and creates the file in the Darwin temp directory,
# so a bogus TMPDIR cannot trigger the failure there.
# The trap emits the actual exit code, not a collapsed 1: an
# unhandled non-1 failure reports that code in the outputs.
reset_case
cat >"$tmp/bin/mktemp" <<'STUB'
#!/usr/bin/env bash
exit 7
STUB
chmod +x "$tmp/bin/mktemp"
expect_rc 7
grep_q "result=tool-failed" "$tmp/output.txt"
grep_q "exit-code=7" "$tmp/output.txt"
grep_q "caught=0" "$tmp/output.txt"
rm -f "$tmp/bin/mktemp"
reset_case; WD=missing-dir expect_rc 1
grep_q "result=tool-failed" "$tmp/output.txt"
grep_q "cannot enter working directory" "$tmp/log"
# Every failure path emits result, exit code and counts.
reset_case; CACHE="" expect_rc 1
grep_q "result=tool-failed" "$tmp/output.txt"
[ "$(grep -c '^result=' "$tmp/output.txt")" -eq 1 ] \
  || fail "exit trap repeated a failure result"
grep_q "exit-code=1" "$tmp/output.txt"
grep_q "caught=0" "$tmp/output.txt"

# Scope paths reach cargo-mutants as literal globs in attached
# form: a dash path is not flags, metacharacters match only
# themselves.
mkdir -p "$tmp/[x]/src"
echo 'fn bracket() {}' >"$tmp/[x]/src/lib.rs"
echo 'fn root() {}' >"$tmp/-root.rs"
echo 'fn brace() {}' >"$tmp/src/{a,b}.rs"
echo 'fn star() {}' >"$tmp/src/star*.rs"
echo 'fn question() {}' >"$tmp/src/q?.rs"
echo 'fn close() {}' >"$tmp/src/a]b.rs"
printf 'fn backslash() {}\n' >"$tmp/src/back\\slash.rs"
reset_case; FILES=$'[x]/src/lib.rs\n-root.rs\nsrc/{a,b}.rs\nsrc/star*.rs\nsrc/q?.rs\nsrc/a]b.rs\nsrc/back\\slash.rs' expect_rc 0
grep -qxF 'mutants --list --file=[[]x[]]/src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "bracket path list glob"; }
grep -qxF 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=-root.rs --file=[[]x[]]/src/lib.rs --file=src/a[]]b.rs --file=src/back\\slash.rs --file=src/q[?].rs --file=src/star[*].rs --file=src/[{]a,b[}].rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "literal scope globs"; }
rm -rf "$tmp/[x]" "$tmp/-root.rs" "$tmp/src/{a,b}.rs" "$tmp/src/star*.rs" \
  "$tmp/src/q?.rs" "$tmp/src/a]b.rs" "$tmp/src/back\\slash.rs"

# Scope-selecting args reach --list; run-only args do not.
reset_case; ARGS='--no-shuffle --exclude-re foo --jobs 4' expect_rc 0
grep -qx 'mutants --list --exclude-re foo --file=src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "list args"; }
grep -qx 'mutants --no-shuffle --exclude-re foo --jobs 4 --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || fail "run args"

reset_case; ARGS='--no-shuffle --regex foo --exclude-regex bar' expect_rc 0
grep -qx 'mutants --list --regex foo --exclude-regex bar --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "alias list args"; }
reset_case; ARGS='-v -j4 --line-col false' expect_rc 0
grep -qx 'mutants --list --file=src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "run-only args leaked into list"; }
reset_case; ARGS='--examine-regex foo --no-copy-target' expect_rc 0
grep -qx 'mutants --list --examine-regex foo --file=src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "examine-regex list args"; }
reset_case; ARGS='--error anyhow' expect_rc 0
grep -qx 'mutants --list --error anyhow --file=src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "--error list args"; }
reset_case; ARGS='--error=anyhow' expect_rc 0
grep -qx 'mutants --list --error=anyhow --file=src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "--error= list args"; }
reset_case; ARGS='-vpfoo' expect_rc 0
grep -qx 'mutants --list -pfoo --file=src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "combined short list args"; }

# Args naming shard/file/output/list/dir desync the summary: refused
# before anything runs.
for bad in '--shard 0/2' '--file=src/other.rs' '-f src/other.rs' \
    '--output elsewhere' '-o elsewhere' '--list' '--list-files' \
    '--dir elsewhere' '-d elsewhere' '--iterate' '--check' \
    '-vfsrc/other.rs' '-Voelsewhere' '-vh' '-V' '-vV' '--bogus' '-Z' \
    '-- --test-threads=1' 'positional' '--exclude-re' \
    '--sharding round-robin' '--sharding=round-robin' \
    '--cargo-test-arg --locked'; do
  reset_case; ARGS=$bad expect_rc 1
  grep -q '^mutants ' "$tmp/cargo.log" && fail "args '$bad' reached cargo"
done

# A failing --list is a tool failure, never a survivor/timeout exit,
# and the shard does not run.
reset_case; LIST_RC=2 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep -q -- '--shard' "$tmp/cargo.log" && fail "shard ran after list failure"

# Stale mutants.out from an earlier run must not leak into counts.
reset_case
mkdir -p "$tmp/mutants.out"; echo 'stale survivor' >"$tmp/mutants.out/missed.txt"
MUTANTS_RC=4 CAUGHT=0 UNVIABLE=0 expect_rc 4
grep_q 'missed=0' "$tmp/output.txt"
grep -q 'stale survivor' "$tmp/summary.md" && fail "stale counts leaked"

# An unterminated final line still counts.
reset_case; MUTANTS_RC=2 MISSED=1 MISSED_UNTERMINATED=1 LIST_SHARD_COUNT=4 expect_rc 2
grep_q 'missed=1' "$tmp/output.txt"
grep_q 'missed mutant unterminated' "$tmp/summary.md"

# No summary/output environment: still runs, exit preserved.
reset_case; SUMMARY='' OUTPUT='' MUTANTS_RC=2 MISSED=1 LIST_SHARD_COUNT=4 expect_rc 2

# Unwritable summary never masks the mutant exit; on a clean run it
# fails the step instead of passing silently.
reset_case; SUMMARY="$tmp/no-such-dir/summary.md" MUTANTS_RC=2 MISSED=1 LIST_SHARD_COUNT=4 expect_rc 2
reset_case; SUMMARY="$tmp/no-such-dir/summary.md" expect_rc 1
reset_case; OUTPUT=/dev/full expect_rc 1
reset_case; OUTPUT=/dev/full MUTANTS_RC=2 MISSED=1 LIST_SHARD_COUNT=4 expect_rc 2

reset_case; STUB_VERSION=25.3.10 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep -q -- '--list' "$tmp/cargo.log" && fail "list ran after version prefix match"
reset_case; STUB_VERSION=0.0.0 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'is not the pin' "$tmp/summary.md"
grep -q -- '--list' "$tmp/cargo.log" && fail "list ran after version mismatch"

reset_case; echo stale >"$tmp/mutants.out"; expect_rc 0
grep_q 'result=caught' "$tmp/output.txt"

reset_case; UNREADABLE_CAUGHT=1 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'exit-code=1' "$tmp/output.txt"
grep_q 'unreadable' "$tmp/summary.md"
chmod 644 "$tmp/mutants.out/caught.txt"

reset_case; SUMMARY="$tmp/no-such-dir/summary.md" expect_rc 1
grep_q 'exit-code=1' "$tmp/output.txt"

reset_case; MUTANTS_RC=2 MISSED=1 UNREADABLE_MISSED=1 expect_rc 2
grep_q 'result=survivors' "$tmp/output.txt"
grep_q '(unreadable)' "$tmp/summary.md"
chmod 644 "$tmp/mutants.out/missed.txt"

reset_case; CAUGHT_DIR=1 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"

reset_case
mkdir -p "$tmp/mutants.out"; echo stale >"$tmp/mutants.out/stale.txt"
chmod 500 "$tmp/mutants.out"
expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'stale mutants.out could not be removed' "$tmp/summary.md"
chmod 700 "$tmp/mutants.out"

# Tool failure outranks partial counts.
reset_case; MUTANTS_RC=70 MISSED=1 expect_rc 70
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'cargo-mutants itself failed' "$tmp/summary.md"
grep_q 'missed=1' "$tmp/output.txt"
grep_q '1 survived' "$tmp/summary.md"

# Zero tested is not all caught.
reset_case; CAUGHT=0 UNVIABLE=0 LIST_SHARD_COUNT=0 expect_rc 0
grep_q 'No mutant was tested in this shard.' "$tmp/summary.md"
grep -q 'was caught' "$tmp/summary.md" && fail "empty shard claims caught"
reset_case; CAUGHT=0 UNVIABLE=2 LIST_SHARD_COUNT=2 expect_rc 0
grep_q 'No mutant was tested in this shard: 2 unviable.' "$tmp/summary.md"
grep -q 'was caught' "$tmp/summary.md" && fail "all-unviable shard claims caught"
reset_case; CAUGHT=3 UNVIABLE=0 expect_rc 0
grep_q 'Every mutant in this shard was caught (3 caught).' "$tmp/summary.md"

# Outcome counts reconcile with the shard list on a completed
# run: zero, short, or over counts are a tool failure, never a
# caught verdict.
reset_case; CAUGHT=0 UNVIABLE=0 LIST_SHARD_COUNT=1 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'do not add up to the 1 mutants' "$tmp/summary.md"
reset_case; CAUGHT=1 UNVIABLE=1 LIST_SHARD_COUNT=3 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
reset_case; CAUGHT=3 UNVIABLE=1 LIST_SHARD_COUNT=3 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
reset_case; MUTANTS_RC=2 MISSED=1 LIST_SHARD_COUNT=5 expect_rc 2
grep_q 'result=tool-failed' "$tmp/output.txt"

# Exit-code evidence joins the counts in the result.
reset_case; MUTANTS_RC=3 MISSED=1 TIMEDOUT=0 LIST_SHARD_COUNT=4 expect_rc 3
grep_q 'result=survivors-and-timeouts' "$tmp/output.txt"
reset_case; MUTANTS_RC=2 MISSED=0 TIMEDOUT=1 LIST_SHARD_COUNT=4 expect_rc 2
grep_q 'result=survivors-and-timeouts' "$tmp/output.txt"

reset_case; SHARD=16 expect_rc 1

# Shard cap fails before the tool runs, with the budget result.
reset_case; MAX_SHARDS=8 expect_rc 1
[ ! -s "$tmp/cargo.log" ] || fail "shard cap reached the tool"
grep_q 'result=budget-exceeded' "$tmp/output.txt"
grep_q 'over the max-shards cap 8' "$tmp/summary.md"
reset_case; MAX_SHARDS=8 VALIDATE_ONLY=1 expect_rc 1
grep_q 'result=budget-exceeded' "$tmp/output.txt"
reset_case; MAX_SHARDS=bogus expect_rc 1
reset_case; MAX_MUTANTS=bogus expect_rc 1
reset_case; BUDGET=bogus expect_rc 1
reset_case; MAX_SHARDS=99999999999999999999999 expect_rc 1
grep_q 'max-shards' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "oversized max-shards reached the tool"
reset_case; MAX_MUTANTS=99999999999999999999999 expect_rc 1
grep_q 'max-mutants' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "oversized max-mutants reached the tool"
reset_case; BUDGET=99999999999999999999999 expect_rc 1
grep_q 'budget-minutes' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "oversized budget-minutes reached the tool"

# Cache inputs validate like rust-checks: set with cache off, or
# empty with cache on, fails before the tool runs.
reset_case; CACHE=false CACHE_WORKSPACES='sub -> sub/target' expect_rc 1
grep_q 'cache inputs are set but cache is false' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "cache inputs reached the tool"
reset_case; CACHE=false CACHE_SHARED_KEY=other expect_rc 1
reset_case; CACHE=true CACHE_WORKSPACES='' expect_rc 1
grep_q 'cache-workspaces is empty' "$tmp/log"
reset_case; CACHE=true CACHE_SHARED_KEY=' ' expect_rc 1
grep_q 'cache-shared-key is empty' "$tmp/log"
reset_case; CACHE=false expect_rc 0
# An empty cache boolean is invalid, not the default: the action
# cache step keys on the exact string true.
reset_case; CACHE='' expect_rc 1
grep_q 'invalid cache input' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "empty cache reached the tool"
reset_case; CACHE='' CACHE_SHARED_KEY=other expect_rc 1
reset_case; MAX_SHARDS='' expect_rc 1
# An empty cap is invalid, not uncapped: a larger run raises
# the number explicitly.
reset_case; MAX_MUTANTS='' expect_rc 1
grep_q "max-mutants '' is not a positive number" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "empty max-mutants reached the tool"
reset_case; BUDGET='' expect_rc 1
grep_q "budget-minutes '' is not a positive number" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "empty budget-minutes reached the tool"
# The default mutant cap refuses a shard over 12 before the
# run, so a repin preserving a mega-run fails named instead
# of spending.
reset_case; LIST_SHARD_COUNT=13 expect_rc 1
grep_q 'result=budget-exceeded' "$tmp/output.txt"
grep_q 'Shard holds 13 mutants, over the max-mutants cap 12' "$tmp/summary.md"
grep -q -- '--output' "$tmp/cargo.log" && fail "shard ran over the default mutant cap"
# Rotating slice: a scope over the shards x cap budget runs a
# window of virtual shards sized to the cap by construction,
# and the window advances by the shard count each rotation so
# successive rotations cover the scope. 116 mutants at 8 shards
# and cap 12 is 10 virtual shards of 12 or 11; without rotation
# the same scope is the cap refusal above at shard size 15.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=116 \
  ROTATE=true ROTATION=0 CAUGHT=12 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --list --shard 0/10 --file=src/lib.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "rotating slice list shard"; }
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 0/10 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "rotating slice run shard"; }
grep_q 'shard mutants: 12' "$tmp/summary.md"
grep_q 'slice rotation 0: virtual shard 0/10 of 116 scope mutants' "$tmp/summary.md"
grep_q 'result=caught' "$tmp/output.txt"
# The applied rotation and window outputs name the slice
# every shard of the run covers, in matrix order.
grep -qx 'rotation=0' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "applied rotation output"; }
grep -qx 'window=0,1,2,3,4,5,6,7/10' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "applied window output"; }
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=116 \
  ROTATE=true ROTATION=1 CAUGHT=11 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 8/10 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "rotation 1 window"; }
grep_q 'shard mutants: 11' "$tmp/summary.md"
grep -qx 'rotation=1' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "rotation 1 applied output"; }
grep -qx 'window=8,9,0,1,2,3,4,5/10' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "rotation 1 window output"; }
reset_case; SHARD=7 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=116 \
  ROTATE=true ROTATION=2 CAUGHT=12 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 3/10 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "rotation 2 wraps the window"; }
# Uneven file sizes sum to the same scope total and window.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 \
  FILES=$'src/lib.rs\nsrc/other.rs' LIST_LIB_COUNT=100 LIST_OTHER_COUNT=16 \
  ROTATE=true ROTATION=0 CAUGHT=12 UNVIABLE=0 expect_rc 0
grep_q '| total | 116 |' "$tmp/summary.md"
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 0/10 --file=src/lib.rs --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "uneven files window"; }
# The scope total is the combined list count, cross-checked
# against the per-file sum: a per-file enumeration returning
# short once recounts and the window uses the agreed total,
# and a persistent disagreement fails closed before the run
# instead of sizing a window no other shard computes.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 \
  FILES=$'src/lib.rs\nsrc/other.rs' LIST_LIB_COUNT=100 LIST_OTHER_COUNT=16 \
  LIST_DROP_ONCE=1 ROTATE=true ROTATION=0 CAUGHT=12 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --list --file=src/lib.rs --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "combined list run"; }
grep_q '| total | 116 |' "$tmp/summary.md"
grep -qx 'window=0,1,2,3,4,5,6,7/10' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "recount window output"; }
grep_q 'recounted' "$tmp/summary.md"
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 \
  FILES=$'src/lib.rs\nsrc/other.rs' LIST_LIB_COUNT=100 LIST_OTHER_COUNT=16 \
  LIST_DROP_ALWAYS=1 ROTATE=true ROTATION=0 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'mutant list counts disagree: cross-check enumeration holds 114, combined list holds 116' "$tmp/log"
grep_q '| src/lib.rs | 99 |' "$tmp/summary.md"
grep_q '| src/other.rs | 15 |' "$tmp/summary.md"
grep_q '| total (disputed, combined list) | 116 |' "$tmp/summary.md"
grep -qF '| total |' "$tmp/summary.md" \
  && fail "disputed total presented as the per-file sum"
grep -q -- '--shard' "$tmp/cargo.log" && fail "disagreeing lists listed a shard"
grep -q -- '--output' "$tmp/cargo.log" && fail "disagreeing lists ran the shard"
# The combined listing itself can return short while the
# per-file counts are correct: 109 against a cap of 12 is 10
# virtual shards, the short 108 only 9, so the window catches
# sizing from the stale first count. A persistent short
# combined count fails closed with its total labelled disputed
# under the correct per-file rows.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 \
  FILES=$'src/lib.rs\nsrc/other.rs' LIST_LIB_COUNT=100 LIST_OTHER_COUNT=9 \
  LIST_DROP_COMBINED_ONCE=1 ROTATE=true ROTATION=0 CAUGHT=11 UNVIABLE=0 expect_rc 0
grep_q '| src/lib.rs | 100 |' "$tmp/summary.md"
grep_q '| src/other.rs | 9 |' "$tmp/summary.md"
grep_q '| total | 109 |' "$tmp/summary.md"
grep -qx 'window=0,1,2,3,4,5,6,7/10' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "short combined recount window output"; }
grep_q 'recounted' "$tmp/summary.md"
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 0/10 --file=src/lib.rs --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "short combined recount shard"; }
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 \
  FILES=$'src/lib.rs\nsrc/other.rs' LIST_LIB_COUNT=100 LIST_OTHER_COUNT=9 \
  LIST_DROP_COMBINED_ALWAYS=1 ROTATE=true ROTATION=0 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'mutant list counts disagree: cross-check enumeration holds 109, combined list holds 108' "$tmp/log"
grep_q '| src/lib.rs | 100 |' "$tmp/summary.md"
grep_q '| src/other.rs | 9 |' "$tmp/summary.md"
grep_q '| total (disputed, combined list) | 108 |' "$tmp/summary.md"
grep -qF '| total |' "$tmp/summary.md" \
  && fail "short combined total presented as the per-file sum"
grep -q -- '--shard' "$tmp/cargo.log" && fail "short combined lists listed a shard"
grep -q -- '--output' "$tmp/cargo.log" && fail "short combined lists ran the shard"
# A listing failure during the recount is a tool failure with
# no total row and no shard execution, not a disagreement.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 \
  FILES=$'src/lib.rs\nsrc/other.rs' LIST_LIB_COUNT=100 LIST_OTHER_COUNT=9 \
  LIST_DROP_COMBINED_ONCE=1 LIST_FAIL_RECOUNT=1 \
  ROTATE=true ROTATION=0 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'cargo-mutants --list failed; the shard did not run' "$tmp/log"
grep_q 'recount failed' "$tmp/summary.md"
grep -q '; recounted' "$tmp/summary.md" \
  && fail "failed recount reported as recounted"
grep -qF '| total' "$tmp/summary.md" \
  && fail "failed recount presented a total row"
grep -q -- '--shard' "$tmp/cargo.log" && fail "failed recount listed a shard"
grep -q -- '--output' "$tmp/cargo.log" && fail "failed recount ran the shard"
# Exactly the budget needs no virtual shards; one mutant over
# it rotates into a ninth virtual shard the next rotation runs.
reset_case; SHARD=7 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=96 \
  ROTATE=true ROTATION=0 CAUGHT=12 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 7/8 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "exact budget shard"; }
# Exactly the budget runs the whole scope: no window was
# selected, so the applied outputs stay empty.
grep -qx 'rotation=' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "exact budget rotation output"; }
grep -qx 'window=' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "exact budget window output"; }
reset_case; SHARD=7 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=97 \
  ROTATE=true ROTATION=0 CAUGHT=10 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 7/9 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "97th mutant virtual shard"; }
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=97 \
  ROTATE=true ROTATION=1 CAUGHT=10 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 8/9 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "97th mutant next rotation"; }
# Undersized scope names the waste instead of hiding it:
# the baseline dominates and the budget goes unspent.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=51 \
  ROTATE=true ROTATION=0 CAUGHT=7 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 0/8 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "underfilled shard"; }
grep_q 'slice underfilled: 51 scope mutants against a budget of 96' "$tmp/summary.md"
grep -qx 'rotation=' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "underfilled rotation output"; }
grep -qx 'window=' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "underfilled window output"; }
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 FILES='' LIST_TOTAL_COUNT=51 \
  ROTATE=true ROTATION=0 CAUGHT=7 UNVIABLE=0 expect_rc 0
grep_q 'slice underfilled: 51 workspace mutants against a budget of 96' "$tmp/summary.md"
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=0 \
  ROTATE=true ROTATION=0 CAUGHT=0 UNVIABLE=0 expect_rc 0
grep_q 'slice underfilled: 0 scope mutants against a budget of 96' "$tmp/summary.md"
# Without rotation the oversized scope still fails the cap.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=116 expect_rc 1
grep_q 'result=budget-exceeded' "$tmp/output.txt"
grep_q 'Shard holds 15 mutants, over the max-mutants cap 12' "$tmp/summary.md"
grep -qx 'rotation=' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "unrotated rotation output"; }
grep -q -- '--output' "$tmp/cargo.log" && fail "unrotated oversized shard ran"
# Rotation inputs fail closed: a diff scope never rotates (the
# changed files run whole or the cap refuses), rotation needs
# its index, and an index without rotation is refused.
reset_case; ROTATE=true ROTATION=0 DIFF_BASE=HEAD expect_rc 1
grep_q 'rotate-slice does not combine with diff-base' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "diff rotation reached the tool"
reset_case; ROTATE=true expect_rc 1
grep_q "rotation '' is not a non-negative number" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "missing rotation reached the tool"
reset_case; ROTATE=true ROTATION=-1 expect_rc 1
reset_case; ROTATION=3 expect_rc 1
grep_q 'rotation is set but rotate-slice is false' "$tmp/log"
reset_case; ROTATE=yes ROTATION=0 expect_rc 1
grep_q 'invalid rotate-slice input: yes' "$tmp/log"
reset_case; ROTATE='' ROTATION=0 expect_rc 1
grep_q 'invalid rotate-slice input:' "$tmp/log"
reset_case; ROTATE=true ROTATION=0000000001 SHARD=0 SHARDS=8 MAX_SHARDS=8 \
  LIST_LIB_COUNT=116 CAUGHT=11 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 8/10 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "leading-zero rotation"; }
grep -qx 'rotation=1' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "leading-zero rotation output"; }
reset_case; ROTATE=true ROTATION=9999999999 expect_rc 1
grep_q 'is too large' "$tmp/log"
# A diff scope named in args refuses rotation like diff-base.
reset_case; ROTATE=true ROTATION=0 ARGS='--no-shuffle --in-diff=change.patch' \
  LIST_LIB_COUNT=116 expect_rc 1
grep_q 'rotate-slice does not combine with --in-diff in args' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "args diff rotation reached the tool"
reset_case; ROTATE=true ROTATION=0 ARGS='--no-shuffle --in-diff change.patch' expect_rc 1
grep_q 'rotate-slice does not combine with --in-diff in args' "$tmp/log"
reset_case; ROTATE=true ROTATION=0 ARGS='--no-shuffle -Dchange.patch' expect_rc 1
grep_q 'rotate-slice does not combine with -D in args' "$tmp/log"
reset_case; ROTATE=true ROTATION=0 ARGS='--no-shuffle -D change.patch' expect_rc 1
grep_q 'rotate-slice does not combine with -D in args' "$tmp/log"
# gcd window: 134 mutants is 12 virtual shards against 8
# matrix shards; rotations 0 and 1 cover all twelve.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=134 \
  ROTATE=true ROTATION=0 CAUGHT=12 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 0/12 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "gcd window rotation 0"; }
reset_case; SHARD=3 SHARDS=8 MAX_SHARDS=8 LIST_LIB_COUNT=134 \
  ROTATE=true ROTATION=1 CAUGHT=11 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 11/12 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "gcd window rotation 1"; }
# Whole-workspace scope rotates the same way.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 FILES='' LIST_TOTAL_COUNT=116 \
  ROTATE=true ROTATION=1 CAUGHT=11 UNVIABLE=0 expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 8/10' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "workspace rotation"; }
grep_q 'slice rotation 1: virtual shard 8/10 of 116 scope mutants' "$tmp/summary.md"
# A whole-workspace scope cross-checks the combined list
# against a second combined enumeration: one short count
# recounts and the window uses the agreed total.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 FILES='' LIST_TOTAL_COUNT=116 \
  LIST_DROP_ONCE=1 ROTATE=true ROTATION=1 CAUGHT=11 UNVIABLE=0 expect_rc 0
grep_q 'recounted' "$tmp/summary.md"
grep -qx 'window=8,9,0,1,2,3,4,5/10' "$tmp/output.txt" \
  || { cat "$tmp/output.txt"; fail "workspace recount window output"; }
# A whole-workspace total short on every enumeration stays
# disputed against its cross-check: the summary labels it and
# the shard does not run.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 FILES='' LIST_TOTAL_COUNT=116 \
  LIST_DROP_WORKSPACE_TOTAL_ALWAYS=1 ROTATE=true ROTATION=1 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'mutant list counts disagree: cross-check enumeration holds 116, combined list holds 115' "$tmp/log"
grep_q 'total mutants (disputed, combined list): 115' "$tmp/summary.md"
grep -qF 'total mutants:' "$tmp/summary.md" \
  && fail "disputed workspace total presented as agreed"
grep -q -- '--shard' "$tmp/cargo.log" && fail "disputed workspace lists listed a shard"
grep -q -- '--output' "$tmp/cargo.log" && fail "disputed workspace lists ran the shard"
# A listing failure during a workspace recount is a tool
# failure with no total line and no shard execution.
reset_case; SHARD=0 SHARDS=8 MAX_SHARDS=8 FILES='' LIST_TOTAL_COUNT=116 \
  LIST_DROP_ONCE=1 LIST_FAIL_RECOUNT=1 ROTATE=true ROTATION=1 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'cargo-mutants --list failed; the shard did not run' "$tmp/log"
grep_q 'recount failed' "$tmp/summary.md"
grep -q '; recounted' "$tmp/summary.md" \
  && fail "failed workspace recount reported as recounted"
grep -qF 'total mutants' "$tmp/summary.md" \
  && fail "failed workspace recount presented a total"
grep -q -- '--shard' "$tmp/cargo.log" && fail "failed workspace recount listed a shard"
grep -q -- '--output' "$tmp/cargo.log" && fail "failed workspace recount ran the shard"
# The default budget wraps the run: the stub timeout records
# its argv and execs the shard command.
reset_case
cat >"$tmp/bin/timeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (GNU coreutils) 9.5"; exit 0; fi
printf 'timeout %s\n' "$*" >>"$CARGO_LOG"
shift 3
exec "$@"
STUB
chmod +x "$tmp/bin/timeout"
expect_rc 0
grep_q 'timeout --signal=TERM --kill-after=10s 45m' "$tmp/cargo.log"
grep_q 'result=caught' "$tmp/output.txt"
# Unset cap inputs take the script defaults, matching the
# action defaults: 17 shards over the 16 cap, and a shard
# over the 12-mutant cap, both fail budget-exceeded.
# Clean environment: an inherited job environment (validate
# mode, cache, diff base, stub controls) must not leak into
# these run cases; the caps and budget stay unset so the
# script defaults are what is tested.
reset_case
set +e
(cd "$tmp" && env -i PATH="$tmp/bin:$PATH" HOME="$tmp" \
  CARGO_LOG="$tmp/cargo.log" CARGO_HOME="$tmp/cargo-home" \
  GITHUB_STEP_SUMMARY="$tmp/summary.md" \
  GITHUB_OUTPUT="$tmp/output.txt" MUTANTS_VERSION=25.3.1 \
  MUTANTS_SHARD=0 MUTANTS_SHARDS=17 MUTANTS_FILES=src/lib.rs \
  MUTANTS_ARGS=--no-shuffle WORKING_DIRECTORY=. \
  bash "$here/mutants.sh") \
  >"$tmp/log" 2>&1
rc=$?
set -e
[ "$rc" -eq 1 ] || { cat "$tmp/log"; fail "unset max-shards exit $rc, want 1"; }
grep_q 'over the max-shards cap 16' "$tmp/summary.md"
reset_case
set +e
(cd "$tmp" && env -i PATH="$tmp/bin:$PATH" HOME="$tmp" \
  CARGO_LOG="$tmp/cargo.log" CARGO_HOME="$tmp/cargo-home" \
  GITHUB_STEP_SUMMARY="$tmp/summary.md" \
  GITHUB_OUTPUT="$tmp/output.txt" MUTANTS_VERSION=25.3.1 \
  MUTANTS_SHARD=1 MUTANTS_SHARDS=16 MUTANTS_FILES=src/lib.rs \
  MUTANTS_ARGS=--no-shuffle WORKING_DIRECTORY=. \
  LIST_SHARD_COUNT=13 \
  bash "$here/mutants.sh") \
  >"$tmp/log" 2>&1
rc=$?
set -e
[ "$rc" -eq 1 ] || { cat "$tmp/log"; fail "unset max-mutants exit $rc, want 1"; }
grep_q 'over the max-mutants cap 12' "$tmp/summary.md"
# A working directory named '-' is that directory, not OLDPWD.
reset_case; WD='-' expect_rc 1
mkdir -p "$tmp/-/src"
echo 'fn dash() {}' >"$tmp/-/src/lib.rs"
reset_case; WD='-' expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "dash working directory"; }
rm -rf "$tmp/-"

# No inode identity available fails closed instead of comparing
# path spellings that never match; stat alone still identifies.
reset_case
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/python3"
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/stat"
chmod +x "$tmp/bin/python3" "$tmp/bin/stat"
expect_rc 1
grep_q 'cannot identify scope file' "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "unidentified scope reached the tool"
reset_case
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin/python3"
chmod +x "$tmp/bin/python3"
expect_rc 0
reset_case
printf '#!/bin/sh\nexit 127\n' >"$tmp/bin/python3"
chmod +x "$tmp/bin/python3"
FILES=$'src/other.rs\nsrc/lib.rs' expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs --file=src/other.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "fallback scope order"; }
ln "$tmp/src/other.rs" "$tmp/src/aaa-hard.rs"
for spelling in src/aaa-hard.rs src/other.rs; do
  reset_case
  printf '#!/bin/sh\nexit 127\n' >"$tmp/bin/python3"
  chmod +x "$tmp/bin/python3"
  FILES=$spelling expect_rc 1
  grep_q "result=tool-failed" "$tmp/output.txt"
  grep_q "cannot be listed completely" "$tmp/log"
  [ ! -s "$tmp/cargo.log" ] || fail "fallback hardlink $spelling ran"
done
rm -f "$tmp/src/aaa-hard.rs"
# Without python3 a plain pruned name still fails closed.
mkdir -p "$tmp/target" "$tmp/.git"
echo 'fn a() {}' >"$tmp/target/mod.rs"
echo 'fn a() {}' >"$tmp/.git/mod.rs"
for spelling in mutants.out/mod.rs target/mod.rs .git/mod.rs; do
  reset_case
  mkdir -p "$tmp/mutants.out"; echo 'fn a() {}' >"$tmp/mutants.out/mod.rs"
  printf '#!/bin/sh\nexit 127\n' >"$tmp/bin/python3"
  chmod +x "$tmp/bin/python3"
  FILES=$spelling expect_rc 1
  grep_q "result=tool-failed" "$tmp/output.txt"
  grep_q "no name outside them" "$tmp/log"
  [ ! -s "$tmp/cargo.log" ] || fail "fallback plain pruned $spelling ran"
done
rm -rf "$tmp/target" "$tmp/.git"

# Mutant cap reads the shard share, not the scope total: a scope
# of 3 over 16 shards is under a cap of 2, a shard share of 3 is
# over it and stops before the run.
reset_case; MAX_MUTANTS=2 LIST_SHARD_COUNT=2 CAUGHT=1 expect_rc 0
reset_case; LIST_SHARD_COUNT=3 MAX_MUTANTS=2 expect_rc 1
grep_q 'result=budget-exceeded' "$tmp/output.txt"
grep_q 'Shard holds 3 mutants, over the max-mutants cap 2' "$tmp/summary.md"
grep -q -- '--output' "$tmp/cargo.log" && fail "shard ran over mutant cap"
reset_case; LIST_SHARD_RC=2 expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep -q -- '--output' "$tmp/cargo.log" && fail "shard ran after shard list failure"

# Budget execution: GNU timeout with a kill-after grace. A natural
# 124 inside the budget is a tool failure; a 124 or 137 at or past
# the budget is budget-exceeded.
reset_case
cat >"$tmp/bin/timeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (GNU coreutils) 9.5"; exit 0; fi
printf 'timeout %s\n' "$*" >>"$CARGO_LOG"
exit "${STUB_TIMEOUT_RC:-124}"
STUB
chmod +x "$tmp/bin/timeout"
BUDGET=1 STUB_TIMEOUT_RC=124 expect_rc 124
grep_q 'timeout --signal=TERM --kill-after=10s 1m' "$tmp/cargo.log"
grep_q 'result=tool-failed' "$tmp/output.txt"
grep -q 'budget-exceeded' "$tmp/output.txt" && fail "natural 124 read as budget"
cat >"$tmp/bin/date" <<'STUB'
#!/usr/bin/env bash
count_file=$CARGO_LOG.date-count
n=0; [ -f "$count_file" ] && n=$(cat "$count_file")
n=$((n + 1)); echo "$n" >"$count_file"
if [ "$n" -eq 1 ]; then echo 1000; else echo 1061; fi
STUB
chmod +x "$tmp/bin/date"
BUDGET=1 STUB_TIMEOUT_RC=124 expect_rc 1
grep_q 'result=budget-exceeded' "$tmp/output.txt"
grep_q 'exit-code=1' "$tmp/output.txt"
grep_q 'over its 1-minute budget' "$tmp/summary.md"
rm -f "$tmp/cargo.log.date-count"
BUDGET=1 STUB_TIMEOUT_RC=137 expect_rc 1
grep_q 'result=budget-exceeded' "$tmp/output.txt"
reset_case
cat >"$tmp/bin/timeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (GNU coreutils) 9.5"; exit 0; fi
printf 'timeout %s\n' "$*" >>"$CARGO_LOG"
exit "${STUB_TIMEOUT_RC:-124}"
STUB
chmod +x "$tmp/bin/timeout"
BUDGET=1 STUB_TIMEOUT_RC=137 expect_rc 137
grep_q 'result=tool-failed' "$tmp/output.txt"
reset_case

# A non-GNU timeout is refused by name in validate, before
# install and cache spend, and in the run step before the tool
# runs: presence alone would let it fail the run as a
# cargo-mutants failure. Every candidate is stubbed non-GNU,
# so a GNU gtimeout or gnutimeout on the host PATH cannot
# qualify the case. gtimeout naming GNU coreutils is accepted
# and is the binary the budget wraps the run in.
for validate_only in 1 ''; do
  reset_case
  for candidate in timeout gtimeout gnutimeout; do
    cat >"$tmp/bin/$candidate" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "timeout (busybox) 1.36"; exit 0 ;;
  --signal=*) echo "timeout: unrecognized option: signal" >&2; exit 1 ;;
esac
shift; exec "$@"
STUB
  done
  chmod +x "$tmp/bin/timeout" "$tmp/bin/gtimeout" "$tmp/bin/gnutimeout"
  VALIDATE_ONLY=$validate_only expect_rc 1
  grep_q 'budget-minutes needs GNU timeout (coreutils timeout, gtimeout or gnutimeout)' "$tmp/log"
  grep_q 'result=tool-failed' "$tmp/output.txt"
  grep -q 'scope=' "$tmp/output.txt" \
    && fail "non-GNU timeout validate emitted a scope"
  [ ! -s "$tmp/cargo.log" ] || fail "non-GNU timeout reached the tool"
done
reset_case
cat >"$tmp/bin/timeout" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "timeout (busybox) 1.36"; exit 0 ;;
  --signal=*) echo "timeout: unrecognized option: signal" >&2; exit 1 ;;
esac
shift; exec "$@"
STUB
cat >"$tmp/bin/gtimeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (GNU coreutils) 9.5"; exit 0; fi
printf 'gtimeout %s\n' "$*" >>"$CARGO_LOG"
shift 3; exec "$@"
STUB
chmod +x "$tmp/bin/timeout" "$tmp/bin/gtimeout"
expect_rc 0
grep_q 'gtimeout --signal=TERM --kill-after=10s 45m' "$tmp/cargo.log"
grep_q 'result=caught' "$tmp/output.txt"
# A uutils timeout is not GNU timeout: its kill-after KILL
# reaches only the direct child, not the process group.
# gnutimeout naming GNU coreutils is accepted and is the
# binary the budget wraps the run in. gtimeout is stubbed
# non-GNU so a GNU host gtimeout cannot qualify first.
reset_case
cat >"$tmp/bin/gtimeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (busybox) 1.36"; exit 0; fi
printf 'gtimeout %s\n' "$*" >>"$CARGO_LOG"
shift 3; exec "$@"
STUB
cat >"$tmp/bin/timeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (uutils coreutils) 0.10.0"; exit 0; fi
printf 'timeout %s\n' "$*" >>"$CARGO_LOG"
shift 3; exec "$@"
STUB
cat >"$tmp/bin/gnutimeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (GNU coreutils) 9.7"; exit 0; fi
printf 'gnutimeout %s\n' "$*" >>"$CARGO_LOG"
shift 3; exec "$@"
STUB
chmod +x "$tmp/bin/timeout" "$tmp/bin/gtimeout" "$tmp/bin/gnutimeout"
expect_rc 0
grep_q 'gnutimeout --signal=TERM --kill-after=10s 45m' "$tmp/cargo.log"
grep -q '^timeout ' "$tmp/cargo.log" && fail "uutils timeout wrapped the run"
grep_q 'result=caught' "$tmp/output.txt"

# Diff scope: changed Rust files only, intersected with files.
rm -f "$tmp/src/link.rs"
git -C "$tmp" init -b main -q
git -C "$tmp" config user.name Test
git -C "$tmp" config user.email test@example.invalid
git -C "$tmp" add src/lib.rs src/other.rs
git -C "$tmp" commit -q -m base
diff_base=$(git -C "$tmp" rev-parse HEAD)
echo 'fn changed() {}' >> "$tmp/src/other.rs"
printf 'notes\n' > "$tmp/README.md"
git -C "$tmp" add src README.md
git -C "$tmp" commit -q -m change
reset_case; FILES='' DIFF_BASE=$diff_base expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "diff scope run"; }
reset_case; FILES='src/lib.rs' DIFF_BASE=$diff_base expect_rc 0
grep_q 'result=no-scope' "$tmp/output.txt"
grep_q 'No changed Rust file in scope' "$tmp/summary.md"
grep -q -- '--shard' "$tmp/cargo.log" && fail "no-scope shard ran"
reset_case; DIFF_BASE=missing-ref expect_rc 1
reset_case; DIFF_BASE=0000000000000000000000000000000000000000 expect_rc 1
# An option-shaped base is refused, never passed to git diff.
reset_case; FILES='' DIFF_BASE="--output=$tmp/pwn" expect_rc 1
[ ! -e "$tmp/pwn" ] || fail "diff-base option injection wrote a file"
reset_case; FILES='' DIFF_BASE='HEAD^{tree}' expect_rc 1
# A non-canonical files spelling still intersects the diff.
reset_case; FILES='./src/other.rs' DIFF_BASE=$diff_base expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "non-canonical files intersection"; }
# Validate-only reports the scope so install and cache can skip
# an empty diff; no-scope needs no installed binary.
reset_case; FILES='src/lib.rs' DIFF_BASE=$diff_base VALIDATE_ONLY=1 expect_rc 0
grep_q 'scope=no-scope' "$tmp/output.txt"
[ ! -s "$tmp/cargo.log" ] || fail "validate-only reached the tool"
reset_case; FILES='' DIFF_BASE=$diff_base VALIDATE_ONLY=1 expect_rc 0
grep_q 'scope=run' "$tmp/output.txt"
mv "$tmp/cargo-home/bin/cargo-mutants" "$tmp/cargo-mutants-aside"
reset_case; FILES='src/lib.rs' DIFF_BASE=$diff_base expect_rc 0
grep_q 'result=no-scope' "$tmp/output.txt"
mv "$tmp/cargo-mutants-aside" "$tmp/cargo-home/bin/cargo-mutants"
# No timeout on PATH at all: the no-scope no-op still succeeds
# in validate and in the run step, a run scope fails validate
# naming GNU timeout, and gtimeout alone qualifies.
mkdir -p "$tmp/restricted"
for tool in bash mktemp sed tr git python3 cat rm uname dirname \
    basename stat readlink awk date mkdir chmod; do
  ln -sf "$(command -v "$tool")" "$tmp/restricted/$tool"
done
reset_case; PATH_OVERRIDE="$tmp/restricted" FILES='src/lib.rs' \
  DIFF_BASE=$diff_base VALIDATE_ONLY=1 expect_rc 0
grep_q 'scope=no-scope' "$tmp/output.txt"
reset_case; PATH_OVERRIDE="$tmp/restricted" FILES='src/lib.rs' \
  DIFF_BASE=$diff_base expect_rc 0
grep_q 'result=no-scope' "$tmp/output.txt"
reset_case; PATH_OVERRIDE="$tmp/restricted" FILES='' \
  DIFF_BASE=$diff_base VALIDATE_ONLY=1 expect_rc 1
grep_q 'budget-minutes needs GNU timeout' "$tmp/log"
grep -q 'scope=' "$tmp/output.txt" \
  && fail "timeout-less run scope emitted a scope"
cat >"$tmp/restricted/gtimeout" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then echo "timeout (GNU coreutils) 9.5"; exit 0; fi
printf 'gtimeout %s\n' "$*" >>"$CARGO_LOG"
shift 3; exec "$@"
STUB
chmod +x "$tmp/restricted/gtimeout"
reset_case; PATH_OVERRIDE="$tmp/restricted" expect_rc 0
grep_q 'gtimeout --signal=TERM --kill-after=10s 45m' "$tmp/cargo.log"
grep_q 'result=caught' "$tmp/output.txt"
rm -f "$tmp/restricted/gtimeout"
# A no-scope or validate verdict that cannot be emitted is not
# a green shard with empty outputs.
reset_case; FILES='src/lib.rs' DIFF_BASE=$diff_base OUTPUT=/dev/full expect_rc 1
[ ! -s "$tmp/cargo.log" ] || fail "no-scope emit failure ran"
reset_case; FILES='src/lib.rs' DIFF_BASE=$diff_base VALIDATE_ONLY=1 OUTPUT=/dev/full expect_rc 1
reset_case; FILES='' DIFF_BASE=$diff_base VALIDATE_ONLY=1 OUTPUT=/dev/full expect_rc 1
reset_case; FILES='src/lib.rs' DIFF_BASE=$diff_base SUMMARY=/dev/full expect_rc 1
grep_q 'result=no-scope' "$tmp/output.txt"
grep_q 'exit-code=1' "$tmp/output.txt"
# A non-ASCII changed path stays in scope, unquoted.
prev=$(git -C "$tmp" rev-parse HEAD)
printf 'fn cafe() {}\n' >"$tmp/src/café.rs"
git -C "$tmp" add src/café.rs
git -C "$tmp" commit -q -m cafe
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qF -- '--file=src/café.rs' "$tmp/cargo.log" \
  || { cat "$tmp/cargo.log"; fail "non-ASCII diff path dropped"; }
# A newline in a changed filename stays on one summary row
# and heading; the argv name itself is unchanged.
prev=$(git -C "$tmp" rev-parse HEAD)
printf 'fn nl() {}\n' >"$tmp/src/$(printf 'new\nline.rs')"
git -C "$tmp" add src
git -C "$tmp" commit -q -m newline-name
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep_q '| src/new<br>line.rs |' "$tmp/summary.md"
grep_q "## \`src/new<br>line.rs\` shard" "$tmp/summary.md"
# A symlinked changed file dedups against its target in diff scope.
prev=$(git -C "$tmp" rev-parse HEAD)
ln -s lib.rs "$tmp/src/link.rs"
echo 'fn changed() {}' >>"$tmp/src/lib.rs"
git -C "$tmp" add src/lib.rs src/link.rs
git -C "$tmp" commit -q -m link
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "diff symlink dedup run"; }
grep -q 'link.rs' "$tmp/cargo.log" && fail "diff symlink scoped twice"
grep_q '| total | 3 |' "$tmp/summary.md"
# An alias sorting before its target does not drop the target,
# with or without a files scope naming the target.
prev=$(git -C "$tmp" rev-parse HEAD)
ln -s lib.rs "$tmp/src/aaa.rs"
echo 'fn changed() {}' >>"$tmp/src/lib.rs"
git -C "$tmp" add src/lib.rs src/aaa.rs
git -C "$tmp" commit -q -m alias-first
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "alias-first diff dedup"; }
grep -q 'aaa.rs' "$tmp/cargo.log" && fail "diff alias scoped instead of target"
reset_case; FILES='src/lib.rs' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "alias-first intersection"; }
grep -q 'aaa.rs' "$tmp/cargo.log" && fail "intersection alias scoped instead of target"
# Naming the alias in files still scopes its changed target.
reset_case; FILES='src/aaa.rs' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "alias-named intersection"; }
grep -q 'aaa.rs' "$tmp/cargo.log" && fail "named alias scoped instead of target"
# A hardlink alias sorting before its target: the files-named
# spelling wins the intersection; diff scope alone keeps both
# real names so the module spelling stays in scope.
prev=$(git -C "$tmp" rev-parse HEAD)
ln "$tmp/src/other.rs" "$tmp/src/aaa-hard.rs"
echo 'fn changed() {}' >>"$tmp/src/other.rs"
git -C "$tmp" add src/other.rs src/aaa-hard.rs
git -C "$tmp" commit -q -m hardlink-alias
reset_case; FILES='src/other.rs' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/aaa-hard.rs --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "hardlink intersection spelling"; }
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/aaa-hard.rs --file=src/other.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "hardlink diff names both scoped"; }

# Intersection spelling matrix: identical argv for every
# files spelling of the changed inode, in either input order.
ln -s src "$tmp/linkdir"
for spelling in src/other.rs ./src/other.rs src/./other.rs \
    src//other.rs "$tmp/src/other.rs" linkdir/other.rs src/aaa-hard.rs; do
  reset_case; FILES=$spelling DIFF_BASE=$prev expect_rc 0
  grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/aaa-hard.rs --file=src/other.rs" \
    "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "intersection spelling $spelling"; }
done
for files in $'src/aaa-hard.rs\nsrc/other.rs' $'src/other.rs\nsrc/aaa-hard.rs'; do
  reset_case; FILES=$files DIFF_BASE=$prev expect_rc 0
  grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/aaa-hard.rs --file=src/other.rs" \
    "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "intersection order $files"; }
done
rm -rf "$tmp/linkdir"
# One scope set, one argv: diff-only, intersection in either
# files order, and files-only all sort to the same --file list.
rm -f "$tmp/src/aaa-hard.rs"
prev=$(git -C "$tmp" rev-parse HEAD)
echo 'fn changed() {}' >>"$tmp/src/lib.rs"
echo 'fn changed() {}' >>"$tmp/src/other.rs"
git -C "$tmp" add src/lib.rs src/other.rs
git -C "$tmp" commit -q -m both-changed
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs --file=src/other.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "diff scope order"; }
reset_case; FILES=$'src/other.rs\nsrc/lib.rs' DIFF_BASE=$prev expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs --file=src/other.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "intersection scope order"; }
reset_case; FILES=$'src/other.rs\nsrc/lib.rs' expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs --file=src/other.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "files scope order"; }
# A changed hardlinked file scopes its nested tree names in
# diff scope too, and an incomplete walk fails the diff scope.
mkdir -p "$tmp/src/target"
ln "$tmp/src/other.rs" "$tmp/src/target/mod.rs"
prev=$(git -C "$tmp" rev-parse HEAD)
echo 'fn changed() {}' >>"$tmp/src/other.rs"
git -C "$tmp" add src/other.rs
git -C "$tmp" commit -q -m nested-hardlink
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qx "mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/other.rs --file=src/target/mod.rs" \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "diff nested hardlink names"; }
rm -rf "$tmp/src/target"
mkdir -p "$tmp/secret"
ln "$tmp/src/other.rs" "$tmp/secret/mod.rs"
chmod 000 "$tmp/secret"
prev=$(git -C "$tmp" rev-parse HEAD)
echo 'fn changed() {}' >>"$tmp/src/other.rs"
git -C "$tmp" add src/other.rs
git -C "$tmp" commit -q -m unreadable-hardlink
reset_case; FILES='' DIFF_BASE=$prev expect_rc 1
grep_q "result=tool-failed" "$tmp/output.txt"
grep_q "cannot be listed completely" "$tmp/log"
[ ! -s "$tmp/cargo.log" ] || fail "diff incomplete hardlink walk ran"
chmod 755 "$tmp/secret"; rm -rf "$tmp/secret"
# Glob metacharacters and a dash in changed paths stay literal.
prev=$(git -C "$tmp" rev-parse HEAD)
mkdir -p "$tmp/[x]/src"
printf 'fn bracket() {}\n' >"$tmp/[x]/src/lib.rs"
printf 'fn root() {}\n' >"$tmp/-root.rs"
git -C "$tmp" add '[x]/src/lib.rs' -- -root.rs
git -C "$tmp" commit -q -m glob-paths
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qxF 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=-root.rs --file=[[]x[]]/src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "diff literal scope globs"; }
# A non-root working directory scopes to its own subtree, with
# paths relative to it.
prev=$(git -C "$tmp" rev-parse HEAD)
mkdir -p "$tmp/sub/src"
printf 'fn sub() {}\n' >"$tmp/sub/src/lib.rs"
echo 'fn outside() {}' >>"$tmp/src/other.rs"
git -C "$tmp" add sub/src/lib.rs src/other.rs
git -C "$tmp" commit -q -m sub
reset_case; WD=sub FILES='' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "subdir diff scope run"; }
grep -q 'other.rs' "$tmp/cargo.log" && fail "diff scope escaped working directory"
reset_case; WD=sub FILES='./src/lib.rs' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "subdir files intersection"; }
# A deleted Rust file leaves the scope.
prev=$(git -C "$tmp" rev-parse HEAD)
git -C "$tmp" rm -q src/other.rs
git -C "$tmp" commit -q -m delete
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep_q 'result=no-scope' "$tmp/output.txt"
# A changed nested mutants.out file is in diff scope; a
# changed plain file at or under a pruned top-level directory
# fails closed in diff and validate scope.
prev=$(git -C "$tmp" rev-parse HEAD)
mkdir -p "$tmp/src/mutants.out"
printf 'fn nested() {}\n' >"$tmp/src/mutants.out/mod.rs"
git -C "$tmp" add src/mutants.out/mod.rs
git -C "$tmp" commit -q -m nested-mutants-out
reset_case; FILES='' DIFF_BASE=$prev expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/mutants.out/mod.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "diff nested mutants.out scope"; }
for pruned in mutants.out target; do
  prev=$(git -C "$tmp" rev-parse HEAD)
  mkdir -p "$tmp/$pruned"
  printf 'fn pruned() {}\n' >"$tmp/$pruned/mod.rs"
  git -C "$tmp" add -f "$pruned/mod.rs"
  git -C "$tmp" commit -q -m "pruned-$pruned"
  reset_case
  mkdir -p "$tmp/$pruned"; printf 'fn pruned() {}\n' >"$tmp/$pruned/mod.rs"
  FILES='' DIFF_BASE=$prev expect_rc 1
  grep_q "result=tool-failed" "$tmp/output.txt"
  grep_q "no name outside them" "$tmp/log"
  [ ! -s "$tmp/cargo.log" ] || fail "diff plain pruned $pruned ran"
  reset_case
  mkdir -p "$tmp/$pruned"; printf 'fn pruned() {}\n' >"$tmp/$pruned/mod.rs"
  FILES='' DIFF_BASE=$prev VALIDATE_ONLY=1 expect_rc 1
  grep_q "result=tool-failed" "$tmp/output.txt"
  grep -q 'scope=' "$tmp/output.txt" \
    && fail "validate diff pruned $pruned emitted a scope"
  [ ! -s "$tmp/cargo.log" ] || fail "validate diff pruned $pruned ran"
done

grep -qF 'steps.validate.outputs.result' "$here/action.yml" \
  || fail "shard-cap result not read from validate step"
grep -qF "'tool-failed'" "$here/action.yml" \
  || fail "install/cache failure result not named"
[ "$(python3 "$here/../yaml-guards/check.py" value-count \
    "$here/action.yml" "steps.mutants.outcome == 'failure'")" -eq 6 ] \
  || fail "mutants step failure not synthesised in every output"
grep -qF "steps.mutants.outputs.result || steps.validate.outputs.result || ((steps.validate.outcome" "$here/action.yml" \
  || fail "emitted outputs do not take precedence over synthesis"
python3 "$here/../yaml-guards/check.py" no-value-contains \
  "$here/action.yml" "validate.outputs.result == 'budget-exceeded'" \
  || fail "shard cap reruns the mutants step"
# Parsed env counts: a quoted or spaced env key is the same
# key to GitHub and invisible to a plain-spelling count.
[ "$(python3 "$here/../yaml-guards/check.py" env-count \
    "$here/action.yml" MUTANTS_VALIDATE_ONLY 1)" -eq 1 ] \
  || fail "validate step does not pin validate-only on"
[ "$(python3 "$here/../yaml-guards/check.py" env-count \
    "$here/action.yml" MUTANTS_VALIDATE_ONLY 0)" -eq 1 ] \
  || fail "run step does not pin validate-only off against inherited job env"
[ "$(python3 "$here/../yaml-guards/check.py" env-values \
    MUTANTS_VALIDATE_ONLY "$here/action.yml" \
    | wc -l | tr -d ' ')" -eq 2 ] \
  || fail "validate-only env occurrences"
reset_case; VALIDATE_ONLY=yes expect_rc 1
grep_q 'result=tool-failed' "$tmp/output.txt"
grep_q 'invalid MUTANTS_VALIDATE_ONLY' "$tmp/log"

# Copy-vcs: the baseline copy carries .git by default, so tests
# that read the checkout repository (worktree add HEAD) pass
# unmutated; false opts out, anything else fails validation,
# and args naming it are refused for the input.
reset_case; COPY_VCS=false expect_rc 0
grep -qx 'mutants --no-shuffle --copy-vcs=false --output . --shard 1/16 --file=src/lib.rs' "$tmp/cargo.log" || fail "copy-vcs false run"
reset_case; COPY_VCS=yes expect_rc 1
grep_q 'invalid copy-vcs input' "$tmp/log"
reset_case; COPY_VCS='' expect_rc 1
grep_q 'invalid copy-vcs input' "$tmp/log"
reset_case; ARGS='--no-shuffle --copy-vcs=false' expect_rc 1
grep_q 'args must not name --copy-vcs=false; use the copy-vcs input' "$tmp/log"
reset_case; ARGS='--no-shuffle --copy_git true' expect_rc 1
grep_q 'args must not name --copy_git; use the copy-vcs input' "$tmp/log"
# shellcheck disable=SC2016 # literal action expression
[ "$(python3 "$here/../yaml-guards/check.py" env-count \
    "$here/action.yml" MUTANTS_COPY_VCS \
    '${{ inputs.copy-vcs }}')" -eq 2 ] \
  || fail "action does not pass copy-vcs to both steps"
[ "$(python3 "$here/../yaml-guards/check.py" env-values \
    MUTANTS_COPY_VCS "$here/action.yml" \
    | wc -l | tr -d ' ')" -eq 2 ] \
  || fail "copy-vcs env occurrences"
# Step blocks are extracted before asserting wiring: a
# whole-file count passes with a line moved to another
# step, and the harness supplies the variables itself, so
# a disconnected action breaks the scheduled template
# without failing a script test.
action_step() {
  awk -v id="    - id: $1" '
    $0 == id { in_step = 1; print; next }
    in_step && /^    - / { exit }
    in_step { print }
  ' "$here/action.yml"
}
validate_step=$(action_step validate)
mutants_run_step=$(action_step mutants)
install_step=$(action_step install)
cache_step=$(action_step cache)
for step in validate mutants install cache; do
  [ -n "$(action_step "$step")" ] || fail "action has no $step step"
done
# shellcheck disable=SC2016 # literal action expressions
for wiring in \
    '        MUTANTS_VERSION: ${{ inputs.version }}' \
    '        MUTANTS_SHARD: ${{ inputs.shard }}' \
    '        MUTANTS_SHARDS: ${{ inputs.shards }}' \
    '        MUTANTS_FILES: ${{ inputs.files }}' \
    '        MUTANTS_ARGS: ${{ inputs.args }}' \
    '        MUTANTS_DIFF_BASE: ${{ inputs.diff-base }}' \
    '        MUTANTS_MAX_SHARDS: ${{ inputs.max-shards }}' \
    '        MUTANTS_MAX_MUTANTS: ${{ inputs.max-mutants }}' \
    '        MUTANTS_BUDGET_MINUTES: ${{ inputs.budget-minutes }}' \
    '        MUTANTS_ROTATE_SLICE: ${{ inputs.rotate-slice }}' \
    '        MUTANTS_ROTATION: ${{ inputs.rotation }}' \
    '        MUTANTS_CACHE: ${{ inputs.cache }}' \
    '        MUTANTS_CACHE_SHARED_KEY: ${{ inputs.cache-shared-key }}' \
    '        MUTANTS_CACHE_WORKSPACES: ${{ inputs.cache-workspaces }}' \
    '        MUTANTS_COPY_VCS: ${{ inputs.copy-vcs }}' \
    '        WORKING_DIRECTORY: ${{ inputs.working-directory }}'; do
  grep -qxF "$wiring" <<<"$validate_step" \
    || fail "validate step does not pass $wiring"
  grep -qxF "$wiring" <<<"$mutants_run_step" \
    || fail "run step does not pass $wiring"
done
grep -qxF '        MUTANTS_VALIDATE_ONLY: "1"' <<<"$validate_step" \
  || fail "validate step does not pin validate-only on"
grep -qxF '        MUTANTS_VALIDATE_ONLY: "0"' <<<"$mutants_run_step" \
  || fail "run step does not pin validate-only off"
# Install and cache steps consume their inputs in place.
# shellcheck disable=SC2016 # literal action expressions
for line in \
    "      if: \${{ steps.validate.outcome == 'success' && steps.validate.outputs.scope != 'no-scope' }}" \
    '        tool: cargo-mutants@${{ inputs.version }}' \
    '        fallback: none'; do
  grep -qxF "$line" <<<"$install_step" \
    || fail "install step does not wire: $line"
done
# shellcheck disable=SC2016 # literal action expressions
for line in \
    "      if: \${{ inputs.cache == 'true' && !startsWith(github.ref, 'refs/tags/') && steps.validate.outcome == 'success' && steps.validate.outputs.scope != 'no-scope' }}" \
    '        workspaces: ${{ inputs.cache-workspaces }}' \
    '        shared-key: ${{ inputs.cache-shared-key }}' \
    "        save-if: \${{ github.ref == 'refs/heads/main' }}"; do
  grep -qxF "$line" <<<"$cache_step" \
    || fail "cache step does not wire: $line"
done
# Each output carries its exact value line inside its own
# block, synthesised fallback included: a substring check
# passes with fallbacks swapped between keys.
output_block() {
  awk -v key="  $1:" '
    /^outputs:/ { in_outputs = 1; next }
    in_outputs && /^runs:/ { exit }
    in_outputs && $0 == key { in_block = 1; print; next }
    in_block && /^  [a-z]/ { exit }
    in_block { print }
  ' "$here/action.yml"
}
assert_output_value() {
  local block
  block=$(output_block "$1")
  [ -n "$block" ] || fail "action has no $1 output"
  grep -qxF "    value: $2" <<<"$block" \
    || fail "action $1 output value is not: $2"
}
# shellcheck disable=SC2016 # literal action expressions
synth="((steps.validate.outcome == 'failure' || steps.install.outcome == 'failure' || steps.cache.outcome == 'failure' || steps.mutants.outcome == 'failure')"
assert_output_value result \
  "\${{ steps.mutants.outputs.result || steps.validate.outputs.result || $synth && 'tool-failed') || '' }}"
assert_output_value exit-code \
  "\${{ steps.mutants.outputs.exit-code || steps.validate.outputs.exit-code || $synth && '1') || '' }}"
for output in caught missed timeout unviable; do
  assert_output_value "$output" \
    "\${{ steps.mutants.outputs.$output || steps.validate.outputs.$output || $synth && '0') || '' }}"
done
assert_output_value rotation \
  "\${{ steps.mutants.outputs.rotation || steps.validate.outputs.rotation || '' }}"
assert_output_value window \
  "\${{ steps.mutants.outputs.window || steps.validate.outputs.window || '' }}"
# The scheduled template passes every input inside the
# mutants step's with block: lines moved to another step
# or block leave the run unrotated or uncapped.
mutants_with=$(awk '
  /- id: mutants/ { in_step = 1 }
  in_step && /^      - / && !/- id: mutants/ { exit }
  in_step && /^        with:/ { in_with = 1; next }
  in_with && /^        [a-z]/ { exit }
  in_with { print }
' "$here/../templates/mutants.yml")
[ -n "$mutants_with" ] || fail "mutants template mutants step has no with block"
# shellcheck disable=SC2016 # literal template expressions
for line in \
    '          shard: ${{ matrix.shard }}' \
    '          shards: "8"' \
    '          max-shards: "8"' \
    '          max-mutants: "12"' \
    '          budget-minutes: "45"' \
    '          rotate-slice: "true"' \
    '          rotation: ${{ github.run_number }}' \
    '          cache: "false"'; do
  grep -qxF "$line" <<<"$mutants_with" \
    || fail "mutants template with block does not pass: $line"
done
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}
# Structural backstop: the action file is pinned whole, so
# a key moved between blocks or a default flipped fails
# even where no named assertion covers it. Regenerate
# after an intentional change: sha256sum mutants/action.yml
test "$(sha256_stdin <"$here/action.yml")" \
  = 490434a78a72411c5a76459f63f4397dad5f1bfef66dff000f53aa6bd40f49ea \
  || fail "action file changed; update the pin if intentional"
# The default is true at both layers: the action input and
# the script's unset-env default. Flipping either silently
# reintroduces the baseline failure, so both are pinned.
sed -n '/^  copy-vcs:/,/^  working-directory:/p' "$here/action.yml" \
  >"$tmp/copy-vcs-input.txt"
grep -qx '    default: "true"' "$tmp/copy-vcs-input.txt" \
  || fail "copy-vcs action default is not true"
reset_case
set +e
(cd "$tmp" && env -i PATH="$tmp/bin:$PATH" HOME="$tmp" \
  CARGO_LOG="$tmp/cargo.log" CARGO_HOME="$tmp/cargo-home" \
  GITHUB_STEP_SUMMARY="$tmp/summary.md" \
  GITHUB_OUTPUT="$tmp/output.txt" MUTANTS_VERSION=25.3.1 \
  MUTANTS_SHARD=1 MUTANTS_SHARDS=16 MUTANTS_FILES=src/lib.rs \
  MUTANTS_ARGS=--no-shuffle WORKING_DIRECTORY=. \
  LIST_SHARD_COUNT=3 \
  bash "$here/mutants.sh") \
  >"$tmp/log" 2>&1
rc=$?
set -e
[ "$rc" -eq 0 ] || { cat "$tmp/log"; fail "unset copy-vcs exit $rc, want 0"; }
grep -qx 'mutants --no-shuffle --copy-vcs=true --output . --shard 1/16 --file=src/lib.rs' \
  "$tmp/cargo.log" || { cat "$tmp/cargo.log"; fail "unset copy-vcs does not default true"; }

echo "mutants tests passed"
