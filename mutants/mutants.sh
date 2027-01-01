#!/usr/bin/env bash
# One cargo-mutants shard. Shard membership is fixed by index
# before any shuffle, so the run is diffable week to week.
set -euo pipefail
# One emitter for result and counts on every exit path: a
# failure that emitted nothing would leave the action outputs
# empty and borrow no verdict at all. The exit trap is armed
# before the first mktemp, so an unhandled set -e exit (mktemp,
# cd, a summary pipeline or flush) still emits tool-failed; an
# already emitted result takes precedence and is never repeated.
output_failed=0
result_emitted=0
summary_tmp=; norm_tmp=; diff_tmp=
emit_outputs() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  if ! printf '%s\n' "$@" >>"$GITHUB_OUTPUT"; then
    [ "$output_failed" -eq 1 ] \
      || echo "::warning::cannot write the action outputs" >&2
    output_failed=1
  fi
}
# The applied rotation and window stay empty until a window
# is actually selected: a whole-scope run reports neither, so
# its counts are never read as a slice. Every shard computes
# the same window list from the rotation, in matrix order.
applied_rotation=''
applied_window=''
emit_result() {
  emit_outputs "result=$1" "exit-code=$2" \
    "caught=$3" "missed=$4" "timeout=$5" "unviable=$6" \
    "rotation=$applied_rotation" "window=$applied_window"
  result_emitted=1
}
# shellcheck disable=SC2329 # invoked by the EXIT trap below
on_exit() {
  local rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ] && [ "$result_emitted" -eq 0 ]; then
    emit_result tool-failed "$rc" 0 0 0 0
  fi
  [ -z "$summary_tmp" ] || rm -f "$summary_tmp" || true
  [ -z "$norm_tmp" ] || rm -f "$norm_tmp" || true
  [ -z "$diff_tmp" ] || rm -f "$diff_tmp" || true
  exit "$rc"
}
trap on_exit EXIT
# Summary text accumulates in a file and flushes in the main
# shell: a pipeline subshell would lose the write-failure flag.
summary_tmp=$(mktemp)
summary_failed=0
summary() { cat >>"$summary_tmp"; }
flush_summary() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -s "$summary_tmp" ]; then
    if ! cat "$summary_tmp" >>"$GITHUB_STEP_SUMMARY"; then
      [ "$summary_failed" -eq 1 ] \
        || echo "::warning::cannot write the step summary" >&2
      summary_failed=1
    fi
  fi
  : >"$summary_tmp" 2>/dev/null || summary_failed=1
}
fail() {
  echo "::error::$*" >&2
  [ "$result_emitted" -eq 1 ] || emit_result tool-failed 1 0 0 0 0
  echo "- $*" | summary
  flush_summary
  exit 1
}
md_escape() {
  local text=$1
  text=${text//\\/\\\\}
  text=${text//|/\\|}
  text=${text//\`/\\\`}
  text=${text//$'\r'/}
  text=${text//$'\n'/<br>}
  printf '%s' "$text"
}
count() {
  if [ -f "mutants.out/$1.txt" ]; then
    awk 'END { print NR }' "mutants.out/$1.txt" 2>/dev/null || echo -1
  elif [ -e "mutants.out/$1.txt" ] || [ -L "mutants.out/$1.txt" ]; then
    echo -1
  else
    echo 0
  fi
}
# Inode identity for a scope file. No identity fails closed:
# comparing path spellings instead would let the files and diff
# scopes spell one file differently and intersect to nothing.
canonical_of() {
  local identity
  identity=$(python3 -c 'import os,sys; st=os.stat(sys.argv[1]); print(st.st_dev, st.st_ino)' "$1" 2>/dev/null) || identity=
  if [[ $identity =~ ^[0-9]+\ [0-9]+$ ]]; then
    printf '%s' "$identity"; return 0
  fi
  identity=$(stat -c '%d %i' -- "$1" 2>/dev/null) || identity=
  if [[ $identity =~ ^[0-9]+\ [0-9]+$ ]]; then
    printf '%s' "$identity"; return 0
  fi
  identity=$(stat -f '%d %i' -- "$1" 2>/dev/null) || identity=
  if [[ $identity =~ ^[0-9]+\ [0-9]+$ ]]; then
    printf '%s' "$identity"; return 0
  fi
  return 1
}
link_count_of() {
  local count
  count=$(stat -c '%h' -- "$1" 2>/dev/null) || count=
  if [[ $count =~ ^[0-9]+$ ]]; then
    printf '%s' "$count"; return 0
  fi
  count=$(stat -f '%l' -- "$1" 2>/dev/null) || count=
  if [[ $count =~ ^[0-9]+$ ]]; then
    printf '%s' "$count"; return 0
  fi
  return 1
}
# --file is a glob, so a scope path is escaped to match only
# itself: metacharacters in bracket classes, a literal backslash
# doubled off Windows where it is a separator.
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) on_windows=1 ;;
  *) on_windows=0 ;;
esac
glob_escape() {
  local path=$1 i char
  glob_escaped=
  for ((i = 0; i < ${#path}; i++)); do
    char=${path:i:1}
    case "$char" in
      '?'|'*'|'['|']'|'{'|'}') glob_escaped+="[$char]" ;;
      "\\")
        if [ "$on_windows" -eq 1 ]; then
          glob_escaped+="$char"
        else
          glob_escaped+="\\\\"
        fi
        ;;
      *) glob_escaped+="$char" ;;
    esac
  done
}
# Lines in files are trimmed, so a padded line is ambiguous
# when a whitespace variant of the trimmed name exists: the
# exact typed spelling, a one-sided variant, or any other
# leading/trailing whitespace run. The typed and one-sided
# spellings are checked by name; other runs are found by glob
# scan and kept only when they differ from the trimmed name
# by whitespace alone.
bash_glob_escape() {
  local path=$1 i char
  bash_glob_escaped=
  for ((i = 0; i < ${#path}; i++)); do
    char=${path:i:1}
    case "$char" in
      [A-Za-z0-9/._-]) bash_glob_escaped+=$char ;;
      *) bash_glob_escaped+="\\$char" ;;
    esac
  done
}
whitespace_variant_exists() {
  local path=$1 raw=$2 lead trail candidate pattern
  lead=${raw%%[![:space:]]*}
  trail=${raw##*[![:space:]]}
  for candidate in "$raw" "$lead$path" "$path$trail"; do
    if [ "$candidate" != "$path" ] \
        && { [ -e "$candidate" ] || [ -L "$candidate" ]; }; then
      return 0
    fi
  done
  bash_glob_escape "$path"
  for pattern in "[[:space:]]*$bash_glob_escaped" \
      "${bash_glob_escaped}[[:space:]]*" \
      "[[:space:]]*${bash_glob_escaped}[[:space:]]*"; do
    while IFS= read -r candidate; do
      if [ "$candidate" != "$path" ] \
          && [[ $candidate =~ ^[[:space:]]*"$path"[[:space:]]*$ ]]; then
        return 0
      fi
    done < <(compgen -G "$pattern" 2>/dev/null || true)
  done
  return 1
}
# The one scope normaliser, run at scope construction for both
# the files and the diff scope: identity is the inode, the
# spelling is the working-directory-relative real path
# cargo-mutants matches --file against. Outside the working
# directory and non-regular files fail closed. A hardlinked
# file scopes every tree name of its inode, any extension,
# sorted: the module spelling is one of them, whichever name
# was named, so no accepted spelling can scope only an alias.
# Only top-level .git, target and mutants.out are pruned, and
# names at or under them are not module names, whatever the
# link count: mutants.out is removed as stale output before
# the run, and .git and target hold no source to mutate.
# Naming one scopes the remaining names, and none remaining
# fails closed. A walk that cannot be complete (an unreadable
# directory or entry) fails closed, as does a hardlinked file
# without python3 to walk with. Sets norm_identity and
# norm_names; returns 2 outside, 3 non-regular, 4 not found,
# 5 hardlink names not listable completely, 6 no name outside
# the pruned top-level directories, 1 no identity available.
norm_tmp=$(mktemp) || fail "cannot create a temporary file; the shard did not run"
normalise_scope_path() {
  local path=$1 rc=0 field first=1
  norm_identity=; norm_names=()
  python3 - "$path" >"$norm_tmp" 2>/dev/null <<'PYEOF' || rc=$?
import os, stat, sys
wd = os.path.realpath(os.getcwd())
try:
    st = os.stat(sys.argv[1])
except OSError:
    sys.exit(4)
if not stat.S_ISREG(st.st_mode):
    sys.exit(3)
real = os.path.realpath(sys.argv[1])
rel = os.path.relpath(real, wd)
if rel == "." or rel.startswith(".." + os.sep) or os.path.isabs(rel):
    sys.exit(2)
names = {rel}
pruned = (".git", "target", "mutants.out")
if st.st_nlink > 1:
    incomplete = []
    for root, dirs, files in os.walk(wd, onerror=incomplete.append):
        if root == wd:
            dirs[:] = [d for d in dirs if d not in pruned]
        for name in files:
            fpath = os.path.join(root, name)
            try:
                fst = os.lstat(fpath)
            except OSError:
                incomplete.append(fpath)
                continue
            if not stat.S_ISREG(fst.st_mode):
                continue
            if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino):
                continue
            names.add(os.path.relpath(fpath, wd))
    if incomplete:
        sys.exit(5)
names = {n for n in names if n.split(os.sep)[0] not in pruned}
if not names:
    sys.exit(6)
out = ["%d %d" % (st.st_dev, st.st_ino)]
out += sorted(n.replace(os.sep, "/") for n in names)
sys.stdout.write("\0".join(out) + "\0")
PYEOF
  case "$rc" in
    0)
      while IFS= read -r -d '' field; do
        if [ "$first" -eq 1 ]; then
          norm_identity=$field; first=0
        else
          norm_names+=("$field")
        fi
      done <"$norm_tmp"
      [ -n "$norm_identity" ] && [ "${#norm_names[@]}" -gt 0 ]
      return
      ;;
    2|3|4|5|6) return "$rc" ;;
  esac
  # No python3: stat identity plus physical-directory spelling.
  # A hardlinked file fails closed: without the walk, naming
  # one name would scope only that alias. A plain name at or
  # under a pruned top-level directory fails closed the same
  # way as with python3.
  [ -e "$path" ] || [ -L "$path" ] || return 4
  [ -f "$path" ] || return 3
  norm_identity=$(canonical_of "$path") || return 1
  local dir base dir_abs candidate target hops=0 wd_abs links
  links=$(link_count_of "$path") || return 1
  [ "$links" -le 1 ] || return 5
  while [ -L "$path" ] && [ "$hops" -lt 40 ]; do
    dir=$(dirname -- "$path")
    dir_abs=$(cd -- "$dir" 2>/dev/null && pwd -P) || return 1
    target=$(readlink -- "$path") || return 1
    case "$target" in
      /*|[A-Za-z]:/*|[A-Za-z]:\\*) path=$target ;;
      *) path="$dir_abs/$target" ;;
    esac
    hops=$((hops + 1))
  done
  dir=$(dirname -- "$path"); base=$(basename -- "$path")
  dir_abs=$(cd -- "$dir" 2>/dev/null && pwd -P) || return 1
  candidate="$dir_abs/$base"
  wd_abs=$(pwd -P)
  case "$candidate" in
    "$wd_abs"/*) norm_names=("${candidate#"$wd_abs"/}") ;;
    *) return 2 ;;
  esac
  case "${norm_names[0]%%/*}" in
    .git|target|mutants.out) return 6 ;;
  esac
}
# Dedup scope entries on (identity, canonical name): symlink
# and spelling aliases collapse to the one canonical name,
# distinct hardlink names of an inode both stay.
dedup_scope() {
  local kept_files=() kept_canonical=() i j duplicate
  for ((i = 0; i < ${#dedup_files[@]}; i++)); do
    duplicate=0
    for ((j = 0; j < ${#kept_files[@]}; j++)); do
      if [ "${kept_canonical[j]}" = "${dedup_canonical[i]}" ] \
          && [ "${kept_files[j]}" = "${dedup_files[i]}" ]; then
        duplicate=1; break
      fi
    done
    if [ "$duplicate" -eq 0 ]; then
      kept_files+=("${dedup_files[i]}")
      kept_canonical+=("${dedup_canonical[i]}")
    fi
  done
  dedup_files=(${kept_files[@]+"${kept_files[@]}"})
  dedup_canonical=(${kept_canonical[@]+"${kept_canonical[@]}"})
}
# Canonical scope order is the byte order of the canonical
# name, identity carried with it, sorted once after scope
# construction and intersection: input order and spelling
# cannot change the argv for one scope set.
sort_scope() {
  local i j name identity old_lc_all=${LC_ALL-}
  LC_ALL=C
  for ((i = 1; i < ${#scope_files[@]}; i++)); do
    name=${scope_files[i]}; identity=${scope_canonical[i]}
    j=$((i - 1))
    while [ "$j" -ge 0 ] && [[ ${scope_files[j]} > "$name" ]]; do
      scope_files[j + 1]=${scope_files[j]}
      scope_canonical[j + 1]=${scope_canonical[j]}
      j=$((j - 1))
    done
    scope_files[j + 1]=$name; scope_canonical[j + 1]=$identity
  done
  if [ -n "$old_lc_all" ]; then
    LC_ALL=$old_lc_all
  else
    unset LC_ALL
  fi
}
case "${MUTANTS_VALIDATE_ONLY:-}" in
  ""|0|1) ;;
  *) fail "invalid MUTANTS_VALIDATE_ONLY value (want 0 or 1)" ;;
esac
[[ ${MUTANTS_VERSION:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version '${MUTANTS_VERSION:-}' is not X.Y.Z"
[[ ${MUTANTS_SHARD:-} =~ ^[0-9]+$ ]] || fail "shard '${MUTANTS_SHARD:-}' is not a number"
[[ ${MUTANTS_SHARDS:-} =~ ^[0-9]+$ ]] || fail "shards '${MUTANTS_SHARDS:-}' is not a positive number"
shard_num=$(printf '%s' "$MUTANTS_SHARD" | sed 's/^0*//'); shard_num=${shard_num:-0}
shards_num=$(printf '%s' "$MUTANTS_SHARDS" | sed 's/^0*//'); shards_num=${shards_num:-0}
[ "${#shard_num}" -le 9 ] && [ "${#shards_num}" -le 9 ] \
  || fail "shard/shards value too large"
MUTANTS_SHARD=$shard_num; MUTANTS_SHARDS=$shards_num
[ "$MUTANTS_SHARDS" -gt 0 ] || fail "shards is not a positive number"
[ "$MUTANTS_SHARD" -lt "$MUTANTS_SHARDS" ] || fail "shard $MUTANTS_SHARD is outside 0-$((MUTANTS_SHARDS - 1))"

# Budget caps: shard count, mutant count, and wall clock. The
# defaults size a shard to finish inside the template's weekly
# runner-minute budget; a larger run raises the caps explicitly
# in the workflow. A run over a cap fails with that named, and
# an empty cap is invalid, not uncapped: the default applies
# only when the input is unset.
max_shards=${MUTANTS_MAX_SHARDS-16}
[[ $max_shards =~ ^[1-9][0-9]*$ ]] || fail "max-shards '$max_shards' is not a positive number"
[ "${#max_shards}" -le 9 ] || fail "max-shards '$max_shards' is too large"
if [ "$MUTANTS_SHARDS" -gt "$max_shards" ]; then
  emit_result budget-exceeded 1 0 0 0 0
  fail "shards $MUTANTS_SHARDS is over the max-shards cap $max_shards; the shard did not run"
fi
max_mutants=${MUTANTS_MAX_MUTANTS-12}
[[ $max_mutants =~ ^[1-9][0-9]*$ ]] || fail "max-mutants '$max_mutants' is not a positive number"
[ "${#max_mutants}" -le 9 ] || fail "max-mutants '$max_mutants' is too large"
budget_minutes=${MUTANTS_BUDGET_MINUTES-45}
[[ $budget_minutes =~ ^[1-9][0-9]*$ ]] || fail "budget-minutes '$budget_minutes' is not a positive number"
[ "${#budget_minutes}" -le 9 ] || fail "budget-minutes '$budget_minutes' is too large"
# The wall-clock budget wraps the run in GNU timeout: --signal
# and --kill-after are GNU flags, and the kill-after KILL must
# reach the whole process group, so presence is not enough --
# a non-GNU timeout passes a presence check and either fails
# the run as a cargo-mutants failure or leaves TERM-ignoring
# children running past the budget. timeout, gtimeout (the
# macOS coreutils name) or gnutimeout (the GNU name where
# uutils is the default timeout) qualifies only when
# --version names GNU coreutils. Resolved once the scope is
# known to run, below: a no-scope shard needs no timeout.
timeout_bin=
require_gnu_timeout() {
  local candidate version
  for candidate in timeout gtimeout gnutimeout; do
    command -v "$candidate" > /dev/null 2>&1 || continue
    version=$("$candidate" --version 2>/dev/null) || continue
    case "$version" in
      *"(GNU coreutils)"*) timeout_bin=$candidate; return 0 ;;
    esac
  done
  fail "budget-minutes needs GNU timeout (coreutils timeout, gtimeout or gnutimeout); the shard did not run"
}
# Default only when unset: an empty cache boolean is invalid,
# not true, matching the action cache step's exact true check.
cache=${MUTANTS_CACHE-true}
case "$cache" in
  true|false) ;;
  *) fail "invalid cache input: $cache" ;;
esac
# cargo-mutants copies the tree without .git by default; a test
# suite that reads the checkout repository (git worktree add
# HEAD, rev-parse) then fails the unmutated baseline and every
# shard verdict is garbage. Copy the VCS directory by default
# so the baseline matches the checkout; copy-vcs false opts out
# for a tree whose .git is too large to copy per shard.
copy_vcs=${MUTANTS_COPY_VCS-true}
case "$copy_vcs" in
  true|false) ;;
  *) fail "invalid copy-vcs input: $copy_vcs" ;;
esac
cache_shared_key=${MUTANTS_CACHE_SHARED_KEY-rust}
cache_workspaces=${MUTANTS_CACHE_WORKSPACES-. -> target}
if [ "$cache" = true ]; then
  case "$cache_workspaces" in
    *[![:space:]]*) ;;
    *) fail "cache-workspaces is empty" ;;
  esac
  case "$cache_shared_key" in
    *[![:space:]]*) ;;
    *) fail "cache-shared-key is empty" ;;
  esac
elif [ "$cache_shared_key" != rust ] \
    || [ "$cache_workspaces" != ". -> target" ]; then
  fail "cache inputs are set but cache is false"
fi
# Rotating slice: a scope over the shards x max-mutants budget
# runs one window of virtual shards sized to the cap, and the
# window advances each rotation, so an oversized scope file is
# covered over successive runs instead of failing the cap
# every week. The caller names the rotation (the template
# passes the workflow run number, one value for every shard
# job, from a workflow whose every run rotates so the indices
# stay consecutive); a diff scope never rotates, because the
# changed files run whole or the cap refuses them.
rotate_slice=${MUTANTS_ROTATE_SLICE-false}
case "$rotate_slice" in
  true|false) ;;
  *) fail "invalid rotate-slice input: $rotate_slice" ;;
esac
rotation=${MUTANTS_ROTATION-}
if [ "$rotate_slice" = true ]; then
  [[ $rotation =~ ^[0-9]+$ ]] \
    || fail "rotation '$rotation' is not a non-negative number"
  rotation=$(printf '%s' "$rotation" | sed 's/^0*//'); rotation=${rotation:-0}
  [ "${#rotation}" -le 9 ] || fail "rotation '$rotation' is too large"
  [ -z "${MUTANTS_DIFF_BASE:-}" ] \
    || fail "rotate-slice does not combine with diff-base; the shard did not run"
elif [ -n "$rotation" ]; then
  fail "rotation is set but rotate-slice is false"
fi

# Arguments split on whitespace by design: flags, not paths. The
# shard, scope, output directory and project directory are this
# action's own inputs; naming them in args would desync the list
# counts and the summary from the run, so they are refused. The
# remaining scope-selecting arguments also reach --list; run-only
# ones do not.
set -f
# shellcheck disable=SC2206
arg_tokens=(${MUTANTS_ARGS---no-shuffle})
run_args=(); list_args=()
skip_next=0; list_next=0
for token in ${arg_tokens[@]+"${arg_tokens[@]}"}; do
  run_args+=("$token")
  if [ "$skip_next" -eq 1 ]; then skip_next=0; continue; fi
  if [ "$list_next" -eq 1 ]; then
    list_args+=("$token"); list_next=0; continue
  fi
  case "$token" in
    --copy-vcs|--copy-vcs=*|--copy_git|--copy_git=*)
      fail "args must not name $token; use the copy-vcs input" ;;
    --shard|--shard=*|--file|--file=*|--output|--output=*|\
    --list|--list-files|--dir|--dir=*|--iterate|--check|\
    --Zmutate-file|--Zmutate-file=*|--completions|--completions=*|\
    --emit-schema|--emit-schema=*|--help|--version|--)
      fail "args must not name $token; use the shard/shards/files/working-directory inputs" ;;
    --in-diff)
      # A diff scope in args is still a diff scope: rotation
      # refuses it like diff-base, so changed files run whole
      # or the cap refuses them.
      [ "$rotate_slice" = false ] \
        || fail "rotate-slice does not combine with --in-diff in args; the shard did not run"
      list_args+=("$token"); list_next=1 ;;
    --config|--features|--re|--regex|--examine-re|--examine-regex|--exclude|\
    --exclude-re|--exclude-regex|--package|--skip-calls|\
    --skip-calls-defaults|--manifest-path|--profile|--error)
      # Scope-selecting flags: the flag and its value reach --list.
      list_args+=("$token"); list_next=1 ;;
    --in-diff=*)
      [ "$rotate_slice" = false ] \
        || fail "rotate-slice does not combine with --in-diff in args; the shard did not run"
      list_args+=("$token") ;;
    --config=*|--features=*|--re=*|--regex=*|--examine-re=*|--examine-regex=*|\
    --exclude=*|--exclude-re=*|--exclude-regex=*|\
    --package=*|--skip-calls=*|--skip-calls-defaults=*|\
    --manifest-path=*|--profile=*|--error=*|\
    --no-config|--no-default-features|--all-features|--workspace)
      list_args+=("$token") ;;
    --cap-lints|--copy-target|--gitignore|\
    --level|--baseline|--build-timeout-multiplier|--build-timeout|\
    --cargo-arg|--jobs|--jobserver|\
    --jobserver-tasks|--minimum-test-timeout|--timeout|\
    --timeout-multiplier|--test-tool|\
    --annotations|--colors|--line-col|--test-package|\
    --test-workspace)
      # Run-only flags: their values stay out of --list.
      skip_next=1 ;;
    --cap-lints=*|--copy-target=*|\
    --gitignore=*|--level=*|--baseline=*|\
    --build-timeout-multiplier=*|--build-timeout=*|--cargo-arg=*|\
    --jobs=*|--jobserver=*|--jobserver-tasks=*|\
    --minimum-test-timeout=*|--timeout=*|--timeout-multiplier=*|\
    --test-tool=*|--annotations=*|\
    --colors=*|--line-col=*|--test-package=*|--test-workspace=*|\
    --in-place|--leak-dirs|--no-copy-target|--no-shuffle|--shuffle|--all-logs|\
    --caught|--json|--no-times|--unviable|--diff)
      # Run-only booleans and attached values.
      ;;
    --*)
      # The flag table matches the pinned cargo-mutants; an
      # unknown flag is refused rather than desyncing the list
      # counts from the run. Bump version and table together.
      fail "args flag $token is not in the pinned cargo-mutants flag table" ;;
    -[!-]*)
      # Combined shorts: boolean v, scope values F/e/E/D/p,
      # run-only values L/C/j/t, refused f/o/d/h/V. A value short
      # takes the rest of the token or the next token as its value.
      rest=${token#-}
      while [ -n "$rest" ]; do
        char=${rest%"${rest#?}"}
        rest=${rest#?}
        case "$char" in
          v) ;;
          f|o|d|h|V)
            fail "args must not name -$char; use the shard/shards/files/working-directory inputs" ;;
          D)
            [ "$rotate_slice" = false ] \
              || fail "rotate-slice does not combine with -D in args; the shard did not run"
            if [ -n "$rest" ]; then
              list_args+=("-$char$rest")
            else
              list_args+=("-$char"); list_next=1
            fi
            rest= ;;
          F|e|E|p)
            if [ -n "$rest" ]; then
              list_args+=("-$char$rest")
            else
              list_args+=("-$char"); list_next=1
            fi
            rest= ;;
          L|C|j|t)
            [ -n "$rest" ] || skip_next=1
            rest= ;;
          *)
            fail "args flag -$char is not in the pinned cargo-mutants flag table" ;;
        esac
      done ;;
    *)
      fail "args token '$token' is not a flag or a flag value" ;;
  esac
done
[ "$skip_next" -eq 0 ] && [ "$list_next" -eq 0 ] \
  || fail "args ends with a flag missing its value"
run_args+=("--copy-vcs=$copy_vcs")

# A relative working directory is anchored with ./ so '-' names
# that directory rather than OLDPWD and CDPATH cannot redirect it.
working_directory=${WORKING_DIRECTORY:-.}
case "$working_directory" in
  /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;;
  *) working_directory="./$working_directory" ;;
esac
cd -- "$working_directory" \
  || fail "cannot enter working directory $working_directory; the shard did not run"
scope_files=(); scope_canonical=()
while IFS= read -r raw_path; do
  path=${raw_path#"${raw_path%%[![:space:]]*}"}
  path=${path%"${path##*[![:space:]]}"}
  [ -n "$path" ] || continue
  # Lines are trimmed, so a name with leading or trailing
  # whitespace cannot be named: when a whitespace variant of
  # the trimmed name exists, the padded line would silently
  # scope a different file.
  if [ "$raw_path" != "$path" ] \
      && whitespace_variant_exists "$path" "$raw_path"; then
    fail "scope file '$raw_path' has leading or trailing whitespace; such a name cannot be named in files"
  fi
  rc=0; normalise_scope_path "$path" || rc=$?
  case "$rc" in
    0) ;;
    2) fail "scope file $path is outside the working directory" ;;
    3) fail "scope file $path is not a regular file" ;;
    4) fail "scope file $path not found" ;;
    5) fail "scope file $path is hardlinked and its tree names cannot be listed completely; the shard did not run" ;;
    6) fail "scope file $path is at or under top-level .git, target or mutants.out and has no name outside them; the shard did not run" ;;
    *) fail "cannot identify scope file $path: no python3 or stat inode identity" ;;
  esac
  for name in "${norm_names[@]}"; do
    scope_files+=("$name"); scope_canonical+=("$norm_identity")
  done
done <<<"${MUTANTS_FILES:-}"
dedup_files=(${scope_files[@]+"${scope_files[@]}"})
dedup_canonical=(${scope_canonical[@]+"${scope_canonical[@]}"})
dedup_scope
scope_files=(${dedup_files[@]+"${dedup_files[@]}"})
scope_canonical=(${dedup_canonical[@]+"${dedup_canonical[@]}"})
# Diff scope: changed Rust files against the base, intersected
# with the files scope when both name a scope. Deleted files
# leave the scope; an unresolvable or all-zero base fails. The
# base resolves to a commit before it reaches git diff, so an
# option-shaped value is refused, never interpreted. Diff paths
# are repository-root-relative and NUL-separated, so non-ASCII
# names arrive unquoted; only the working directory subtree is
# in scope, named relative to it, and the intersection and dedup
# compare inodes, so ./ spellings and symlinks match their file.
diff_base=${MUTANTS_DIFF_BASE:-}
if [ -n "$diff_base" ]; then
  if [ -n "$(printf '%s' "$diff_base" | tr -d '0')" ]; then :; else
    fail "diff-base is all zeros; name a real base ref"
  fi
  base_commit=$(git rev-parse --verify --quiet --end-of-options \
    "$diff_base^{commit}" 2>/dev/null) \
    || fail "diff-base $diff_base does not resolve to a commit"
  repo_root=$(git rev-parse --show-toplevel 2>/dev/null) \
    || fail "diff-base needs a git checkout"
  prefix=$(git rev-parse --show-prefix 2>/dev/null) \
    || fail "diff-base needs a git checkout"
  diff_tmp=$(mktemp) || fail "cannot create a temporary file; the shard did not run"
  if ! git -c color.ui=never diff --no-color --no-renames \
      --name-only -z --end-of-options "$base_commit...HEAD" \
      -- '*.rs' >"$diff_tmp" 2>/dev/null; then
    rm -f "$diff_tmp"
    fail "cannot diff against diff-base $diff_base"
  fi
  diff_files=(); diff_canonical=()
  while IFS= read -r -d '' path; do
    case "$path" in
      "$prefix"*) rel=${path#"$prefix"} ;;
      *) continue ;;
    esac
    [ -n "$rel" ] && [ -f "$repo_root/$path" ] || continue
    rc=0; normalise_scope_path "$repo_root/$path" || rc=$?
    case "$rc" in
      0) ;;
      2) fail "changed file $path is outside the working directory" ;;
      3) continue ;;
      5) fail "changed file $path is hardlinked and its tree names cannot be listed completely; the shard did not run" ;;
      6) fail "changed file $path is at or under top-level .git, target or mutants.out and has no name outside them; the shard did not run" ;;
      *) fail "cannot identify changed file $path: no python3 or stat inode identity" ;;
    esac
    for name in "${norm_names[@]}"; do
      diff_files+=("$name"); diff_canonical+=("$norm_identity")
    done
  done <"$diff_tmp"
  rm -f "$diff_tmp"
  dedup_files=(${diff_files[@]+"${diff_files[@]}"})
  dedup_canonical=(${diff_canonical[@]+"${diff_canonical[@]}"})
  dedup_scope
  diff_files=(${dedup_files[@]+"${dedup_files[@]}"})
  diff_canonical=(${dedup_canonical[@]+"${dedup_canonical[@]}"})
  if [ "${#scope_files[@]}" -gt 0 ]; then
    # Intersection on identity: the diff scope's canonical
    # names win, so every files spelling of a changed inode
    # yields identical argv.
    kept_files=(); kept_canonical=()
    for ((i = 0; i < ${#diff_files[@]}; i++)); do
      for ((j = 0; j < ${#scope_files[@]}; j++)); do
        if [ "${scope_canonical[j]}" = "${diff_canonical[i]}" ]; then
          kept_files+=("${diff_files[i]}")
          kept_canonical+=("${diff_canonical[i]}")
          break
        fi
      done
    done
    diff_files=(${kept_files[@]+"${kept_files[@]}"})
    diff_canonical=(${kept_canonical[@]+"${kept_canonical[@]}"})
  fi
  scope_files=(${diff_files[@]+"${diff_files[@]}"})
  scope_canonical=(${diff_canonical[@]+"${diff_canonical[@]}"})
fi
sort_scope
# Attached --file=<glob> form: a scope path starting with '-'
# is a value, never flags.
file_args=()
for path in ${scope_files[@]+"${scope_files[@]}"}; do
  glob_escape "$path"
  file_args+=("--file=$glob_escaped")
done
if [ "${MUTANTS_VALIDATE_ONLY:-}" = 1 ]; then
  # The action reads this to skip install and cache on an empty
  # diff. A shard-cap failure above already emitted its result
  # outputs in this step, so the shard step does not rerun it.
  # GNU timeout is required only for a run scope, here, before
  # install and cache spend; a no-scope diff needs none.
  if [ -n "$diff_base" ] && [ "${#scope_files[@]}" -eq 0 ]; then
    emit_outputs "scope=no-scope"
  else
    require_gnu_timeout
    emit_outputs "scope=run"
  fi
  [ "$output_failed" -eq 0 ] || exit 1
  exit 0
fi

# An empty diff scope is a no-op success with its own result:
# no changed Rust file means nothing to mutate, and the
# summary says so instead of borrowing a caught verdict. It is
# decided before the binary check: nothing to mutate needs no
# installed tool.
if [ -n "$diff_base" ] && [ "${#scope_files[@]}" -eq 0 ]; then
  {
    echo '## diff scope'
    echo
    echo '- No changed Rust file in scope; nothing was mutated.'
  } | summary
  flush_summary
  no_scope_rc=0
  [ "$summary_failed" -eq 0 ] || no_scope_rc=1
  emit_result no-scope "$no_scope_rc" 0 0 0 0
  [ "$output_failed" -eq 0 ] || exit 1
  exit "$no_scope_rc"
fi
require_gnu_timeout

# The action installs the pinned prebuilt binary. Run it by
# installed path with its mutants subcommand argument, never
# as cargo mutants: a .cargo/config.toml alias named mutants
# shadows the external subcommand and replaces the check.
mutants_bin="${CARGO_HOME:-$HOME/.cargo}/bin/cargo-mutants"
if [ "$on_windows" -eq 1 ]; then
  mutants_bin="$mutants_bin.exe"
fi
if [ ! -x "$mutants_bin" ]; then
  fail "cargo-mutants is not installed at $mutants_bin; the shard did not run"
fi
installed_version=$("$mutants_bin" mutants --version 2>/dev/null || true)
version_name=; version_value=
read -r version_name version_value _ <<<"${installed_version%%$'\n'*}"
case "$version_name $version_value" in
  "cargo-mutants $MUTANTS_VERSION") ;;
  *)
    fail "cargo-mutants version '$installed_version' is not the pin $MUTANTS_VERSION; the shard did not run"
    ;;
esac

# --list does not build. It opens the summary so the scope size is
# visible beside the verdict; a list failure is a tool failure and
# never borrows the survivor (2) or timeout (3) exit. The scope
# total is the combined list count over the same scope argv the
# shard list and the run use, cross-checked against the
# per-file sum (a second combined enumeration for a
# whole-workspace scope, which has no per-file lists): the
# two enumerations name the same mutants, so a
# disagreement is a miscount in one of them, and sizing a slice
# window from it would desync this shard from every other shard
# of the run. A disagreement recounts once; a persistent one
# fails closed instead of running a desynced shard.
count_listing() {
  if [ -n "$1" ]; then
    listing_count=$(printf '%s' "$1" | awk 'END { print NR }')
  else
    listing_count=0
  fi
}
enumerate_scope() {
  list_failed=0; total=0; per_file_sum=0; file_counts=()
  if [ "${#scope_files[@]}" -gt 0 ]; then
    for path in ${scope_files[@]+"${scope_files[@]}"}; do
      glob_escape "$path"
      if listing=$("$mutants_bin" mutants --list ${list_args[@]+"${list_args[@]}"} "--file=$glob_escaped"); then
        count_listing "$listing"
        file_counts+=("$listing_count")
        per_file_sum=$((per_file_sum + listing_count))
      else
        list_failed=1
        file_counts+=("list failed")
      fi
    done
  fi
  if listing=$("$mutants_bin" mutants --list ${list_args[@]+"${list_args[@]}"} ${file_args[@]+"${file_args[@]}"}); then
    count_listing "$listing"
    total=$listing_count
  else
    list_failed=1
  fi
  if [ "${#scope_files[@]}" -eq 0 ]; then
    if listing=$("$mutants_bin" mutants --list ${list_args[@]+"${list_args[@]}"}); then
      count_listing "$listing"
      per_file_sum=$listing_count
    else
      list_failed=1
    fi
  fi
}
recount_note=''
enumerate_scope
if [ "$list_failed" -eq 0 ] && [ "$per_file_sum" -ne "$total" ]; then
  first_per_file_sum=$per_file_sum; first_total=$total
  enumerate_scope
  # A listing failure during the recount leaves no complete
  # second count: the note keeps the first-pass numbers and
  # reports the recount as failed, not done.
  if [ "$list_failed" -eq 1 ]; then
    recount_note="List counts disagreed on the first enumeration (cross-check enumeration holds $first_per_file_sum, combined list holds $first_total); recount failed."
  else
    recount_note="List counts disagreed on the first enumeration (cross-check enumeration holds $first_per_file_sum, combined list holds $first_total); recounted."
  fi
fi
list_disagreed=0
if [ "$list_failed" -eq 0 ] && [ "$per_file_sum" -ne "$total" ]; then
  list_disagreed=1
fi
# A disputed total is labelled as the combined count it is:
# the per-file rows sum to the cross-check enumeration, so a
# bare total row would present the disputed count as that sum.
# Both counts stay in the failure diagnostic below.
if [ "${#scope_files[@]}" -gt 0 ]; then
  {
    echo '| file | mutants |'
    echo '| --- | --- |'
    for ((i = 0; i < ${#scope_files[@]}; i++)); do
      echo "| $(md_escape "${scope_files[i]}") | ${file_counts[i]} |"
    done
    if [ "$list_failed" -eq 0 ] && [ "$list_disagreed" -eq 1 ]; then
      echo "| total (disputed, combined list) | $total |"
    elif [ "$list_failed" -eq 0 ]; then
      echo "| total | $total |"
    fi
    echo
  } | summary
elif [ "$list_failed" -eq 0 ] && [ "$list_disagreed" -eq 1 ]; then
  { echo "total mutants (disputed, combined list): $total"; echo; } | summary
elif [ "$list_failed" -eq 0 ]; then
  { echo "total mutants: $total"; echo; } | summary
fi
if [ -n "$recount_note" ]; then
  { echo "- $recount_note"; echo; } | summary
fi
# Slice sizing by construction: with rotation on and a scope
# over the shards x cap budget, the scope splits into virtual
# shards of at most the cap (ceil(total / cap) of them, shares
# differing by at most one) and this job runs the virtual
# shard its matrix index selects from the rotation's window.
# The window starts at rotation x shards modulo the virtual
# count, so successive rotations tile the scope and every
# virtual shard runs within ceil(virtual / shards) rotations.
# The cap check below is the fail-closed guard on the
# listed share.
effective_shard=$MUTANTS_SHARD
effective_shards=$MUTANTS_SHARDS
if [ "$list_failed" -eq 0 ] && [ "$list_disagreed" -eq 0 ] \
    && [ "$rotate_slice" = true ] \
    && [ "$total" -gt $((MUTANTS_SHARDS * max_mutants)) ]; then
  effective_shards=$(( (total + max_mutants - 1) / max_mutants ))
  window_start=$(( (rotation % effective_shards) \
    * (MUTANTS_SHARDS % effective_shards) % effective_shards ))
  effective_shard=$(( (window_start + MUTANTS_SHARD) % effective_shards ))
  applied_rotation=$rotation
  applied_window=''
  window_index=0
  while [ "$window_index" -lt "$MUTANTS_SHARDS" ]; do
    applied_window="${applied_window:+$applied_window,}$(( (window_start + window_index) % effective_shards ))"
    window_index=$((window_index + 1))
  done
  applied_window="$applied_window/$effective_shards"
  { echo "slice rotation $rotation: virtual shard $effective_shard/$effective_shards of $total scope mutants (budget $((MUTANTS_SHARDS * max_mutants)) a run)"; echo; } | summary
elif [ "$list_failed" -eq 0 ] && [ "$list_disagreed" -eq 0 ] \
    && [ "$rotate_slice" = true ] \
    && [ "$total" -lt $((MUTANTS_SHARDS * max_mutants)) ]; then
  # Undersized is the other sizing failure: the per-shard
  # baseline build dominates and the budget goes unspent.
  # Naming a larger file pool fills every window instead.
  if [ "${#scope_files[@]}" -gt 0 ]; then
    { echo "slice underfilled: $total scope mutants against a budget of $((MUTANTS_SHARDS * max_mutants)) a run; name more files in the pool to fill it"; echo; } | summary
  else
    { echo "slice underfilled: $total workspace mutants against a budget of $((MUTANTS_SHARDS * max_mutants)) a run"; echo; } | summary
  fi
fi
# The cap is per shard, so the shard share is listed exactly:
# --list with --shard names only this shard's mutants.
shard_total=0
if [ "$list_failed" -eq 0 ] && [ "$list_disagreed" -eq 0 ]; then
  if shard_listing=$("$mutants_bin" mutants --list ${list_args[@]+"${list_args[@]}"} \
      --shard "$effective_shard/$effective_shards" ${file_args[@]+"${file_args[@]}"}); then
    count_listing "$shard_listing"
    shard_total=$listing_count
    { echo "shard mutants: $shard_total"; echo; } | summary
  else
    list_failed=1
  fi
fi
flush_summary
if [ "$list_failed" -eq 1 ]; then
  fail "cargo-mutants --list failed; the shard did not run"
fi
if [ "$list_disagreed" -eq 1 ]; then
  fail "mutant list counts disagree: cross-check enumeration holds $per_file_sum, combined list holds $total; the shard did not run"
fi

if [ "$shard_total" -gt "$max_mutants" ]; then
  emit_result budget-exceeded 1 0 0 0 0
  fail "Shard holds $shard_total mutants, over the max-mutants cap $max_mutants; the shard did not run"
fi

# A stale mutants.out must not leak counts into this run.
stale_removed=1
if [ -L mutants.out ]; then
  rm mutants.out || stale_removed=0
elif [ -d mutants.out ]; then
  rm -rf mutants.out || stale_removed=0
elif [ -e mutants.out ]; then
  rm mutants.out || stale_removed=0
fi
if [ "$stale_removed" -eq 0 ]; then
  fail "A stale mutants.out could not be removed; the shard did not run"
fi

# Keep cargo-mutants' exit code rather than collapsing it: 2 (a
# mutant survived), 3 (one timed out, verdict unknown), 4 (the
# tests were already failing, so nothing was tested) and the rest
# (cargo-mutants broke) are four different things and only the
# first is a gap in the suite. The summary and the result output
# read the counts instead of that code, because the code reports
# a timeout ahead of a survivor and would otherwise bury one
# behind the other: a timeout is not a survivor, and neither is
# allowed to hide the other.
rc=0
# --output . pins mutants.out here: the default is the workspace
# root, and CARGO_MUTANTS_OUTPUT or a config output would move
# the counts away from where this script reads them.
elapsed=0
# TERM at the budget, KILL after a grace: a TERM-ignoring tool
# does not run past the budget without bound. Elapsed time
# tells timeout's own kill (124, or 137 after the grace) from
# a natural exit with the same code inside the budget.
start_epoch=$(date +%s)
"$timeout_bin" --signal=TERM --kill-after=10s "${budget_minutes}m" \
  "$mutants_bin" mutants ${run_args[@]+"${run_args[@]}"} --output . \
  --shard "$effective_shard/$effective_shards" ${file_args[@]+"${file_args[@]}"} || rc=$?
elapsed=$(( $(date +%s) - start_epoch ))
caught=$(count caught)
missed=$(count missed)
timedout=$(count timeout)
unviable=$(count unviable)
counts_failed=0
for value in caught missed timedout unviable; do
  if [ "${!value}" -lt 0 ]; then
    counts_failed=1
    printf -v "$value" '%s' 0
  fi
done
# A completed run accounts for every listed shard mutant in
# one outcome file. Counts that do not add up to the shard
# list mean part of the shard was never tested, whatever the
# exit code says. Baseline, budget, and tool failures already
# fail with partial counts, and unreadable counts keep their
# own handling below.
outcome_total=$((caught + missed + timedout + unviable))
counts_mismatch=0
case "$rc" in
  0|2|3)
    if [ "$counts_failed" -eq 0 ] \
        && [ "$outcome_total" -ne "$shard_total" ]; then
      counts_mismatch=1
    fi
    ;;
esac
# Counts contradicting a zero exit raise it, timeout ahead of
# survivor as cargo-mutants itself reports them.
if [ "$rc" -eq 0 ] && [ "$timedout" -gt 0 ]; then
  rc=3
elif [ "$rc" -eq 0 ] && [ "$missed" -gt 0 ]; then
  rc=2
fi
budget_exceeded=0
if { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } \
    && [ "$elapsed" -ge $((budget_minutes * 60)) ]; then
  budget_exceeded=1
fi
if [ "$budget_exceeded" -eq 1 ]; then
  result=budget-exceeded
elif [ "$rc" -eq 4 ]; then
  result=baseline-failed
elif [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ] && [ "$rc" -ne 3 ]; then
  # A tool failure outranks partial counts: the run is
  # incomplete, however many survivors it recorded first.
  result=tool-failed
elif [ "$counts_mismatch" -eq 1 ]; then
  result=tool-failed
elif { [ "$missed" -gt 0 ] || [ "$rc" -eq 2 ]; } \
    && { [ "$timedout" -gt 0 ] || [ "$rc" -eq 3 ]; }; then
  # Exit-code evidence counts beside the outcome files: an
  # unreadable timeout.txt must not hide a timeout behind a
  # survivor, or the reverse.
  result=survivors-and-timeouts
elif [ "$missed" -gt 0 ] || [ "$rc" -eq 2 ]; then
  result=survivors
elif [ "$timedout" -gt 0 ] || [ "$rc" -eq 3 ]; then
  result=timeouts
else
  result=caught
fi

if [ "${#scope_files[@]}" -gt 0 ]; then
  scope_label=$(printf '%s ' "${scope_files[@]}")
  scope_label="\`$(md_escape "${scope_label% }")\`"
else
  scope_label=workspace
fi
{
  echo "## $scope_label shard $MUTANTS_SHARD/$MUTANTS_SHARDS (exit $rc)"
  echo
  if [ "$budget_exceeded" -eq 1 ]; then
    echo "- The shard ran over its ${budget_minutes}-minute budget and stopped; counts below are partial."
  elif [ "$rc" -eq 4 ]; then
    echo '- The unmutated tests failed, so nothing was mutated and this run says nothing about coverage.'
  elif [ "$result" = tool-failed ]; then
    echo '- cargo-mutants itself failed; this run says nothing about coverage.'
  fi
  if [ "$missed" -gt 0 ]; then
    echo "- $missed survived: behaviour pinned by no test."
  fi
  if [ "$timedout" -gt 0 ]; then
    echo "- $timedout timed out: neither caught nor survivors. Each one hung, or outran the timeout floor; the verdict stays unknown until somebody reproduces it by hand."
  fi
  if [ "$counts_failed" -eq 1 ]; then
    echo '- An outcome count file was unreadable; the counts below are incomplete.'
  fi
  if [ "$counts_mismatch" -eq 1 ]; then
    echo "- Outcome counts ($outcome_total) do not add up to the $shard_total mutants listed for this shard; the run is incomplete."
  fi
  if [ "$result" = caught ] && [ "$counts_failed" -eq 0 ]; then
    if [ "$caught" -eq 0 ] && [ "$unviable" -eq 0 ]; then
      echo '- No mutant was tested in this shard.'
    elif [ "$caught" -eq 0 ]; then
      echo "- No mutant was tested in this shard: $unviable unviable."
    elif [ "$unviable" -eq 0 ]; then
      echo "- Every mutant in this shard was caught ($caught caught)."
    else
      echo "- Every tested mutant in this shard was caught ($caught caught, $unviable unviable)."
    fi
  fi
  echo
  echo '| caught | missed | timeout | unviable |'
  echo '| --- | --- | --- | --- |'
  echo "| $caught | $missed | $timedout | $unviable |"
  for class in missed timeout unviable; do
    if [ -f "mutants.out/$class.txt" ] && [ -s "mutants.out/$class.txt" ]; then
      echo
      echo "### $class"
      echo '````'
      cat "mutants.out/$class.txt" 2>/dev/null || echo '(unreadable)'
      echo
      echo '````'
    elif [ -e "mutants.out/$class.txt" ] || [ -L "mutants.out/$class.txt" ]; then
      if [ ! -f "mutants.out/$class.txt" ]; then
        echo
        echo "### $class"
        echo '(unreadable)'
      fi
    fi
  done
} | summary
flush_summary
# A summary, output or count failure never masks the mutant
# exit; on a clean run it fails the step instead of passing
# silently, and the exit-code output names that final exit.
final_rc=$rc
if [ "$budget_exceeded" -eq 1 ]; then
  final_rc=1
fi
if [ "$final_rc" -eq 0 ] && { [ "$summary_failed" -eq 1 ] \
    || [ "$counts_failed" -eq 1 ] \
    || [ "$counts_mismatch" -eq 1 ]; }; then
  final_rc=1
fi
if [ "$counts_failed" -eq 1 ] && [ "$result" = caught ]; then
  result=tool-failed
fi
emit_result "$result" "$final_rc" \
  "$caught" "$missed" "$timedout" "$unviable"
if [ "$final_rc" -eq 0 ] && [ "$output_failed" -eq 1 ]; then
  exit 1
fi
exit "$final_rc"
