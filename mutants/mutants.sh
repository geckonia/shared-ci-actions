#!/usr/bin/env bash
# One cargo-mutants shard. Shard membership is fixed by index
# before any shuffle, so the run is diffable week to week.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }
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

# Budget caps: shard count, mutant count, and wall clock. A
# scheduled full-workspace run names its caps in the workflow;
# a run over a cap fails with that named.
max_shards=${MUTANTS_MAX_SHARDS:-32}
[[ $max_shards =~ ^[1-9][0-9]*$ ]] || fail "max-shards '$max_shards' is not a positive number"
[ "$MUTANTS_SHARDS" -le "$max_shards" ] \
  || fail "shards $MUTANTS_SHARDS is over the max-shards cap $max_shards"
max_mutants=${MUTANTS_MAX_MUTANTS:-}
if [ -n "$max_mutants" ]; then
  [[ $max_mutants =~ ^[1-9][0-9]*$ ]] || fail "max-mutants '$max_mutants' is not a positive number"
fi
budget_minutes=${MUTANTS_BUDGET_MINUTES:-}
if [ -n "$budget_minutes" ]; then
  [[ $budget_minutes =~ ^[1-9][0-9]*$ ]] || fail "budget-minutes '$budget_minutes' is not a positive number"
fi
case "${MUTANTS_CACHE:-true}" in
  true|false) ;;
  *) fail "invalid cache input: ${MUTANTS_CACHE:-}" ;;
esac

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
    --shard|--shard=*|--file|--file=*|--output|--output=*|\
    --list|--list-files|--dir|--dir=*|--iterate|--check|\
    --Zmutate-file|--Zmutate-file=*|--completions|--completions=*|\
    --emit-schema|--emit-schema=*|--help|--version|--)
      fail "args must not name $token; use the shard/shards/files/working-directory inputs" ;;
    --config|--features|--re|--regex|--examine-re|--examine-regex|--exclude|\
    --exclude-re|--exclude-regex|--in-diff|--package|--skip-calls|\
    --skip-calls-defaults|--manifest-path|--profile|--error)
      # Scope-selecting flags: the flag and its value reach --list.
      list_args+=("$token"); list_next=1 ;;
    --config=*|--features=*|--re=*|--regex=*|--examine-re=*|--examine-regex=*|\
    --exclude=*|--exclude-re=*|--exclude-regex=*|--in-diff=*|\
    --package=*|--skip-calls=*|--skip-calls-defaults=*|\
    --manifest-path=*|--profile=*|--error=*|\
    --no-config|--no-default-features|--all-features|--workspace)
      list_args+=("$token") ;;
    --cap-lints|--copy-target|--copy-vcs|--copy_git|--gitignore|\
    --level|--baseline|--build-timeout-multiplier|--build-timeout|\
    --cargo-arg|--jobs|--jobserver|\
    --jobserver-tasks|--minimum-test-timeout|--timeout|\
    --timeout-multiplier|--test-tool|\
    --annotations|--colors|--line-col|--test-package|\
    --test-workspace)
      # Run-only flags: their values stay out of --list.
      skip_next=1 ;;
    --cap-lints=*|--copy-target=*|--copy-vcs=*|--copy_git=*|\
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
      # Combined shorts: booleans v/V, scope values F/e/E/D/p,
      # run-only values L/C/j/t, refused f/o/d/h. A value short
      # takes the rest of the token or the next token as its value.
      rest=${token#-}
      while [ -n "$rest" ]; do
        char=${rest%"${rest#?}"}
        rest=${rest#?}
        case "$char" in
          v|V) ;;
          f|o|d|h)
            fail "args must not name -$char; use the shard/shards/files/working-directory inputs" ;;
          F|e|E|D|p)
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

cd "${WORKING_DIRECTORY:-.}"
scope_files=(); scope_canonical=()
while IFS= read -r path; do
  path=${path#"${path%%[![:space:]]*}"}; path=${path%"${path##*[![:space:]]}"}
  [ -n "$path" ] || continue
  [ -f "$path" ] || fail "scope file $path not found"
  canonical=$(python3 -c 'import os,sys; st=os.stat(sys.argv[1]); print(st.st_dev, st.st_ino)' "$path" 2>/dev/null) \
    || canonical=$path
  duplicate=0
  for seen in ${scope_canonical[@]+"${scope_canonical[@]}"}; do
    [ "$seen" = "$canonical" ] && duplicate=1
  done
  if [ "$duplicate" -eq 0 ]; then
    scope_files+=("$path"); scope_canonical+=("$canonical")
  fi
done <<<"${MUTANTS_FILES:-}"
# Diff scope: changed Rust files against the base, intersected
# with the files scope when both name a scope. Deleted files
# leave the scope; an unresolvable or all-zero base fails.
diff_base=${MUTANTS_DIFF_BASE:-}
if [ -n "$diff_base" ]; then
  if [ -n "$(printf '%s' "$diff_base" | tr -d '0')" ]; then :; else
    fail "diff-base is all zeros; name a real base ref"
  fi
  changed=$(git diff --name-only "$diff_base...HEAD" -- '*.rs' 2>/dev/null) \
    || fail "cannot diff against diff-base $diff_base"
  diff_files=()
  while IFS= read -r path; do
    [ -n "$path" ] && [ -f "$path" ] || continue
    if [ "${#scope_files[@]}" -gt 0 ]; then
      in_scope=0
      for scoped in "${scope_files[@]}"; do
        [ "$scoped" = "$path" ] && in_scope=1
      done
      [ "$in_scope" -eq 1 ] || continue
    fi
    diff_files+=("$path")
  done <<< "$changed"
  scope_files=(${diff_files[@]+"${diff_files[@]}"})
fi
file_args=()
for path in ${scope_files[@]+"${scope_files[@]}"}; do
  file_args+=(--file "$path")
done
if [ "${MUTANTS_VALIDATE_ONLY:-}" = 1 ]; then
  exit 0
fi

# Summary text accumulates in a file and flushes in the main
# shell: a pipeline subshell would lose the write-failure flag.
summary_tmp=$(mktemp)
trap 'rm -f "$summary_tmp"' EXIT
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
  : >"$summary_tmp"
}
output_failed=0
emit_outputs() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  if ! printf '%s\n' "$@" >>"$GITHUB_OUTPUT"; then
    [ "$output_failed" -eq 1 ] \
      || echo "::warning::cannot write the action outputs" >&2
    output_failed=1
  fi
}
md_escape() {
  local text=$1
  text=${text//\\/\\\\}
  text=${text//|/\\|}
  text=${text//\`/\\\`}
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

# The action installs the pinned prebuilt binary. Run it by
# installed path, never as cargo mutants: a .cargo/config.toml
# alias named mutants shadows the external subcommand and
# replaces the check.
mutants_bin="${CARGO_HOME:-$HOME/.cargo}/bin/cargo-mutants"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) mutants_bin="$mutants_bin.exe" ;;
esac
if [ ! -x "$mutants_bin" ]; then
  echo '- cargo-mutants is not installed; the shard did not run.' | summary
  flush_summary
  emit_outputs "result=tool-failed" "exit-code=1" \
    "caught=0" "missed=0" "timeout=0" "unviable=0"
  echo "::error::cargo-mutants is not installed at $mutants_bin" >&2
  exit 1
fi
installed_version=$("$mutants_bin" --version 2>/dev/null || true)
case "$installed_version" in
  *"$MUTANTS_VERSION"*) ;;
  *)
    echo "- cargo-mutants version '$installed_version' is not the pin $MUTANTS_VERSION; the shard did not run." | summary
    flush_summary
    emit_outputs "result=tool-failed" "exit-code=1" \
      "caught=0" "missed=0" "timeout=0" "unviable=0"
    echo "::error::cargo-mutants version '$installed_version' is not $MUTANTS_VERSION" >&2
    exit 1
    ;;
esac

# An empty diff scope is a no-op success with its own result:
# no changed Rust file means nothing to mutate, and the
# summary says so instead of borrowing a caught verdict.
if [ -n "$diff_base" ] && [ "${#scope_files[@]}" -eq 0 ]; then
  {
    echo '## diff scope'
    echo
    echo '- No changed Rust file in scope; nothing was mutated.'
  } | summary
  flush_summary
  emit_outputs "result=no-scope" "exit-code=0" \
    "caught=0" "missed=0" "timeout=0" "unviable=0"
  exit 0
fi

# --list does not build. It opens the summary so the scope size is
# visible beside the verdict; a list failure is a tool failure and
# never borrows the survivor (2) or timeout (3) exit.
list_failed=0
if [ "${#scope_files[@]}" -gt 0 ]; then
  {
    echo '| file | mutants |'
    echo '| --- | --- |'
  } | summary
  total=0
  for path in ${scope_files[@]+"${scope_files[@]}"}; do
    if listing=$("$mutants_bin" --list ${list_args[@]+"${list_args[@]}"} --file "$path"); then
      n=$(printf '%s' "$listing" | awk 'END { print NR }')
      [ -n "$listing" ] || n=0
      total=$((total + n))
      echo "| $(md_escape "$path") | $n |" | summary
    else
      list_failed=1
      echo "| $(md_escape "$path") | list failed |" | summary
    fi
  done
  if [ "$list_failed" -eq 0 ]; then
    { echo "| total | $total |"; echo; } | summary
  fi
else
  if listing=$("$mutants_bin" --list ${list_args[@]+"${list_args[@]}"}); then
    total=$(printf '%s' "$listing" | awk 'END { print NR }')
    [ -n "$listing" ] || total=0
    { echo "total mutants: $total"; echo; } | summary
  else
    list_failed=1
  fi
fi
flush_summary
if [ "$list_failed" -eq 1 ]; then
  echo '- cargo-mutants --list failed; the shard did not run.' | summary
  flush_summary
  emit_outputs "result=tool-failed" "exit-code=1" \
    "caught=0" "missed=0" "timeout=0" "unviable=0"
  echo "::error::cargo-mutants --list failed" >&2
  exit 1
fi

if [ -n "$max_mutants" ] && [ "${total:-0}" -gt "$max_mutants" ]; then
  echo "- Scope holds $total mutants, over the max-mutants cap $max_mutants; the shard did not run." | summary
  flush_summary
  emit_outputs "result=budget-exceeded" "exit-code=1" \
    "caught=0" "missed=0" "timeout=0" "unviable=0"
  echo "::error::scope holds $total mutants, over the max-mutants cap $max_mutants" >&2
  exit 1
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
  echo '- A stale mutants.out could not be removed; the shard did not run.' | summary
  flush_summary
  emit_outputs "result=tool-failed" "exit-code=1" \
    "caught=0" "missed=0" "timeout=0" "unviable=0"
  echo "::error::cannot remove stale mutants.out" >&2
  exit 1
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
if [ -n "$budget_minutes" ]; then
  if ! command -v timeout > /dev/null; then
    echo '- budget-minutes needs the timeout command; the shard did not run.' | summary
    flush_summary
    emit_outputs "result=tool-failed" "exit-code=1" \
      "caught=0" "missed=0" "timeout=0" "unviable=0"
    echo "::error::budget-minutes needs the timeout command" >&2
    exit 1
  fi
  timeout --signal=TERM "${budget_minutes}m" \
    "$mutants_bin" ${run_args[@]+"${run_args[@]}"} --output . \
    --shard "$MUTANTS_SHARD/$MUTANTS_SHARDS" ${file_args[@]+"${file_args[@]}"} || rc=$?
else
  "$mutants_bin" ${run_args[@]+"${run_args[@]}"} --output . \
    --shard "$MUTANTS_SHARD/$MUTANTS_SHARDS" ${file_args[@]+"${file_args[@]}"} || rc=$?
fi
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
# Counts contradicting a zero exit raise it, timeout ahead of
# survivor as cargo-mutants itself reports them.
if [ "$rc" -eq 0 ] && [ "$timedout" -gt 0 ]; then
  rc=3
elif [ "$rc" -eq 0 ] && [ "$missed" -gt 0 ]; then
  rc=2
fi
budget_exceeded=0
if [ -n "$budget_minutes" ] && [ "$rc" -eq 124 ]; then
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
    || [ "$counts_failed" -eq 1 ]; }; then
  final_rc=1
fi
if [ "$counts_failed" -eq 1 ] && [ "$result" = caught ]; then
  result=tool-failed
fi
emit_outputs "result=$result" "exit-code=$final_rc" \
  "caught=$caught" "missed=$missed" \
  "timeout=$timedout" "unviable=$unviable"
if [ "$final_rc" -eq 0 ] && [ "$output_failed" -eq 1 ]; then
  exit 1
fi
exit "$final_rc"
