#!/usr/bin/env bash
# Run the lint checks locally against a consumer checkout, with
# the lint action inputs, defaults, validators, and result
# aggregation. Every selected check runs; the exit status names
# each failed leg. dependency-review needs the GitHub
# pull-request dependency graph, so a selected
# dependency-review validates its inputs and reports a named
# skip, and the exit status reflects the local legs. A missing
# tool fails its leg naming the tool and the install remedy.
set -uo pipefail

usage() {
  cat <<'EOF'
Usage: local-lint.sh [options]

Run the lint action checks locally against a consumer checkout.
Run from the checkout root, or name it with --working-directory.
actionlint and narration run in the working directory; typos
and the input validators run at the checkout root, where their
config paths resolve. Every selected check runs and the result
names each failed leg. dependency-review needs the GitHub
pull-request dependency graph: selected, it validates its
inputs and reports a named skip, and the exit status reflects
the local legs. The checkout root is the git top level of
the working directory, so a working directory in a
subdirectory resolves typos and validator paths at the
enclosing checkout top level; when the git lookup fails the
diagnostic is reported and the working directory is the
root, and when git is not installed the typos and
dependency-review legs name the remedy and treat the
working directory as the root, while the narration
leg fails on the missing git. Recursive shellcheck-globs
and typos-files patterns need bash 4 globstar: under stock
macOS /bin/bash 3.2 those legs fail naming the pattern and
the other legs still run. Local tool versions are the
installed ones, unpinned; CI pins actionlint 1.7.12 and
typos 1.53.0, so a local pass with other versions is not
the CI verdict.

Options mirror the lint action inputs; each also reads the
environment variable in brackets, and a flag wins over it:
  --checks LIST            [INPUT_CHECKS]
      actionlint,typos,narration,dependency-review (default)
  --shellcheck-globs GLOBS [INPUT_SHELLCHECK_GLOBS]
      default "scripts/*.sh .github/workflows/*.sh"; empty
      skips the shellcheck step of the actionlint check
  --typos-files FILES      [INPUT_TYPOS_FILES]
      files or patterns for typos; empty checks the tree,
      blank fails
  --typos-config FILE      [INPUT_TYPOS_CONFIG]
      empty auto-discovers typos.toml
  --typos-isolated BOOL    [INPUT_TYPOS_ISOLATED]  default false
  --narration-base REF     [INPUT_NARRATION_BASE]
      empty derives the base in the checkout
  --narration-scan MODE    [INPUT_NARRATION_SCAN]
      diff, all, or both (default)
  --narration-paths PATHS  [INPUT_NARRATION_PATHS]
      newline-separated paths in scope
  --narration-allowlist-file FILE
                           [INPUT_NARRATION_ALLOWLIST_FILE]
  --narration-comment-length BOOL
                           [INPUT_NARRATION_COMMENT_LENGTH]
      also flag oversized Rust comment blocks; default false
  --narration-comment-max-width N
                           [INPUT_NARRATION_COMMENT_MAX_WIDTH]
      comment line width cap; default 100
  --narration-comment-max-lines N
                           [INPUT_NARRATION_COMMENT_MAX_LINES]
      comment block line cap; default 40
  --narration-comment-max-words N
                           [INPUT_NARRATION_COMMENT_MAX_WORDS]
      comment block word cap; default 300
  --narration-comment-width-exempt-paths PATHS
                           [INPUT_NARRATION_COMMENT_WIDTH_EXEMPT_PATHS]
      newline-separated exact paths whose doc comments skip
      the width cap only; default src/cli.rs, empty names none
  --dependency-review-fail-on-severity LEVEL
                           [INPUT_DEPENDENCY_REVIEW_FAIL_ON_SEVERITY]
  --dependency-review-comment-summary-in-pr MODE
                           [INPUT_DEPENDENCY_REVIEW_COMMENT_SUMMARY_IN_PR]
  --dependency-review-allow-licenses LIST
                           [INPUT_DEPENDENCY_REVIEW_ALLOW_LICENSES]
  --dependency-review-allow-dependencies-licenses LIST
      [INPUT_DEPENDENCY_REVIEW_ALLOW_DEPENDENCIES_LICENSES]
  --dependency-review-config-file FILE
                           [INPUT_DEPENDENCY_REVIEW_CONFIG_FILE]
  --working-directory DIR  [INPUT_WORKING_DIRECTORY]
      default .; empty fails
  -h, --help               this text

Example, from a consumer checkout root, with the inputs its
lint workflow passes:
  bash ../shared-ci-actions/lint/local-lint.sh \
    --shellcheck-globs 'scripts/*.sh .github/workflows/*.sh' \
    --narration-allowlist-file .narration-allowlist \
    --dependency-review-fail-on-severity high
EOF
}

checks=${INPUT_CHECKS-actionlint,typos,narration,dependency-review}
shellcheck_globs=${INPUT_SHELLCHECK_GLOBS-'scripts/*.sh .github/workflows/*.sh'}
typos_files=${INPUT_TYPOS_FILES-}
typos_config=${INPUT_TYPOS_CONFIG-}
typos_isolated=${INPUT_TYPOS_ISOLATED-false}
narration_base=${INPUT_NARRATION_BASE-}
narration_scan=${INPUT_NARRATION_SCAN-both}
narration_paths=${INPUT_NARRATION_PATHS-}
narration_allowlist_file=${INPUT_NARRATION_ALLOWLIST_FILE-}
narration_comment_length=${INPUT_NARRATION_COMMENT_LENGTH-false}
narration_comment_max_width=${INPUT_NARRATION_COMMENT_MAX_WIDTH-100}
narration_comment_max_lines=${INPUT_NARRATION_COMMENT_MAX_LINES-40}
narration_comment_max_words=${INPUT_NARRATION_COMMENT_MAX_WORDS-300}
narration_comment_width_exempt_paths=${INPUT_NARRATION_COMMENT_WIDTH_EXEMPT_PATHS-src/cli.rs}
dependency_review_fail_on_severity=${INPUT_DEPENDENCY_REVIEW_FAIL_ON_SEVERITY-}
dependency_review_comment_summary_in_pr=${INPUT_DEPENDENCY_REVIEW_COMMENT_SUMMARY_IN_PR-}
dependency_review_allow_licenses=${INPUT_DEPENDENCY_REVIEW_ALLOW_LICENSES-}
dependency_review_allow_dependencies_licenses=${INPUT_DEPENDENCY_REVIEW_ALLOW_DEPENDENCIES_LICENSES-}
dependency_review_config_file=${INPUT_DEPENDENCY_REVIEW_CONFIG_FILE-}
working_directory=${INPUT_WORKING_DIRECTORY-.}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --checks|--shellcheck-globs|--typos-files|--typos-config|\
    --typos-isolated|--narration-base|--narration-scan|\
    --narration-paths|--narration-allowlist-file|\
    --narration-comment-length|--narration-comment-max-width|\
    --narration-comment-max-lines|--narration-comment-max-words|\
    --narration-comment-width-exempt-paths|\
    --dependency-review-fail-on-severity|\
    --dependency-review-comment-summary-in-pr|\
    --dependency-review-allow-licenses|\
    --dependency-review-allow-dependencies-licenses|\
    --dependency-review-config-file|--working-directory)
      if [ "$#" -lt 2 ]; then
        echo "local-lint: $1 needs a value" >&2
        exit 2
      fi
      flag=$1
      value=$2
      shift 2
      ;;
    --checks=*|--shellcheck-globs=*|--typos-files=*|\
    --typos-config=*|--typos-isolated=*|--narration-base=*|\
    --narration-scan=*|--narration-paths=*|\
    --narration-allowlist-file=*|\
    --narration-comment-length=*|\
    --narration-comment-max-width=*|\
    --narration-comment-max-lines=*|\
    --narration-comment-max-words=*|\
    --narration-comment-width-exempt-paths=*|\
    --dependency-review-fail-on-severity=*|\
    --dependency-review-comment-summary-in-pr=*|\
    --dependency-review-allow-licenses=*|\
    --dependency-review-allow-dependencies-licenses=*|\
    --dependency-review-config-file=*|--working-directory=*)
      flag=${1%%=*}
      value=${1#*=}
      shift
      ;;
    *)
      echo "local-lint: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  case "$flag" in
    --checks) checks=$value ;;
    --shellcheck-globs) shellcheck_globs=$value ;;
    --typos-files) typos_files=$value ;;
    --typos-config) typos_config=$value ;;
    --typos-isolated) typos_isolated=$value ;;
    --narration-base) narration_base=$value ;;
    --narration-scan) narration_scan=$value ;;
    --narration-paths) narration_paths=$value ;;
    --narration-allowlist-file) narration_allowlist_file=$value ;;
    --narration-comment-length) narration_comment_length=$value ;;
    --narration-comment-max-width) narration_comment_max_width=$value ;;
    --narration-comment-max-lines) narration_comment_max_lines=$value ;;
    --narration-comment-max-words) narration_comment_max_words=$value ;;
    --narration-comment-width-exempt-paths)
      narration_comment_width_exempt_paths=$value ;;
    --dependency-review-fail-on-severity)
      dependency_review_fail_on_severity=$value ;;
    --dependency-review-comment-summary-in-pr)
      dependency_review_comment_summary_in_pr=$value ;;
    --dependency-review-allow-licenses)
      dependency_review_allow_licenses=$value ;;
    --dependency-review-allow-dependencies-licenses)
      dependency_review_allow_dependencies_licenses=$value ;;
    --dependency-review-config-file)
      dependency_review_config_file=$value ;;
    --working-directory) working_directory=$value ;;
  esac
done

script_dir=$(cd "$(dirname "$0")" && pwd) || {
  echo "local-lint: cannot enter script directory: $(dirname "$0")" >&2
  exit 2
}
for sibling in validate.sh result.sh; do
  if [ ! -f "$script_dir/$sibling" ]; then
    echo "local-lint: sibling script not found: lint/$sibling" >&2
    exit 2
  fi
done

if [ -z "$working_directory" ]; then
  echo "local-lint: working directory is empty" >&2
  exit 2
fi
case "$working_directory" in
  /*) work_dir=$working_directory ;;
  *) work_dir=$PWD/$working_directory ;;
esac
if [ ! -d "$work_dir" ]; then
  if [ -e "$work_dir" ] || [ -L "$work_dir" ]; then
    echo "local-lint: working directory is not a directory: $working_directory" >&2
    exit 2
  fi
  # A path under a directory without execute permission stats
  # as missing; name the entry failure instead when the first
  # existing ancestor cannot be entered.
  probe=$work_dir
  while [ ! -d "$probe" ]; do
    parent=$(dirname "$probe")
    if [ "$parent" = "$probe" ]; then
      break
    fi
    probe=$parent
  done
  if [ "$probe" != "$work_dir" ] && [ ! -x "$probe" ]; then
    echo "local-lint: cannot enter working directory: $working_directory" >&2
  else
    echo "local-lint: working directory does not exist: $working_directory" >&2
  fi
  exit 2
fi
work_dir=$(cd "$work_dir" && pwd -P) || {
  echo "local-lint: cannot enter working directory: $working_directory" >&2
  exit 2
}

# The action validator owns the check list grammar; its outputs
# select the legs, so the local and CI selections cannot drift.
tmp=$(mktemp -d) || {
  echo "local-lint: cannot create a temporary directory" >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT
if ! INPUT_CHECKS=$checks GITHUB_OUTPUT="$tmp/outputs" \
    bash "$script_dir/validate.sh"; then
  exit 2
fi
want_actionlint=0
want_typos=0
want_narration=0
want_dependency_review=0
while IFS='=' read -r name value; do
  case "$name=$value" in
    actionlint=true) want_actionlint=1 ;;
    typos=true) want_typos=1 ;;
    narration=true) want_narration=1 ;;
    dependency-review=true) want_dependency_review=1 ;;
  esac
done < "$tmp/outputs"

# The checkout root is where typos and the validators resolve
# config paths: the git top level of the working directory.
# Outside a git checkout the working directory is the root.
# Without git the top level is unknowable, so a selected leg
# that resolves paths at the root names the remedy instead of
# silently resolving them in a subdirectory; the narration
# leg requires git and fails on it below.
checkout_root=$work_dir
if [ "$want_typos" -eq 0 ] \
    && [ "$want_dependency_review" -eq 0 ]; then
  : # No selected leg resolves paths at the checkout root.
elif command -v git > /dev/null 2>&1; then
  if git_root=$(git -C "$work_dir" rev-parse --show-toplevel \
      2> "$tmp/git-root.err") && [ -n "$git_root" ]; then
    checkout_root=$git_root
  else
    # A failed lookup (outside a checkout, or git refusing the
    # repository) falls back to the working directory as root;
    # preserve the diagnostic and name the fallback, so where
    # the validators and typos resolve config is never silent.
    cat "$tmp/git-root.err" >&2
    echo "local-lint: git checkout lookup failed in $work_dir; treating the working directory as the checkout root" >&2
  fi
elif [ "$want_typos" -eq 1 ] \
    || [ "$want_dependency_review" -eq 1 ]; then
  echo "local-lint: git is not installed; install it (brew install git); treating the working directory as the checkout root" >&2
fi

outcomes="validate=success"
record() {
  # record <leg> <status>: append the outcome result.sh reads.
  if [ "$2" -eq 0 ]; then
    outcomes="$outcomes $1=success"
  else
    outcomes="$outcomes $1=failure"
  fi
}
skip() {
  outcomes="$outcomes $1=skipped"
}
require_tool() {
  if ! command -v "$1" > /dev/null 2>&1; then
    echo "local-lint: $1 is not installed; install it: $2" >&2
    return 2
  fi
}
require_sibling() {
  if [ ! -f "$script_dir/../$1" ]; then
    echo "local-lint: sibling script not found: $1" >&2
    return 2
  fi
}

# Validators run at the checkout root and only for a selected
# check, and a validator failure does not stop the checks.
if [ "$want_typos" -eq 1 ]; then
  echo "== lint: validate-typos"
  status=0
  require_sibling typos/validate.sh || status=2
  if [ "$status" -eq 0 ]; then
    (cd "$checkout_root" && INPUT_ISOLATED=$typos_isolated \
      INPUT_CONFIG=$typos_config \
      bash "$script_dir/../typos/validate.sh") || status=$?
  fi
  record validate-typos "$status"
else
  skip validate-typos
fi
if [ "$want_dependency_review" -eq 1 ]; then
  echo "== lint: validate-dependency-review"
  status=0
  require_sibling dependency-review/validate.sh || status=2
  # The validator runs its license grammar in python3; a
  # missing python3 fails this leg naming the remedy, not a
  # bare command-not-found from inside the validator.
  require_tool python3 "install Python 3 (brew install python)" \
    || status=2
  if [ "$status" -eq 0 ]; then
    (cd "$checkout_root" \
      && INPUT_FAIL_ON_SEVERITY=$dependency_review_fail_on_severity \
      INPUT_COMMENT_SUMMARY_IN_PR=$dependency_review_comment_summary_in_pr \
      INPUT_CONFIG_FILE=$dependency_review_config_file \
      INPUT_ALLOW_LICENSES=$dependency_review_allow_licenses \
      INPUT_ALLOW_DEPENDENCIES_LICENSES=$dependency_review_allow_dependencies_licenses \
      bash "$script_dir/../dependency-review/validate.sh") || status=$?
  fi
  record validate-dependency-review "$status"
else
  skip validate-dependency-review
fi
# No installer leg runs locally: a missing tool fails the leg
# that needs it, naming the tool.
skip install

if [ "$want_actionlint" -eq 1 ]; then
  echo "== lint: actionlint"
  status=0
  have_actionlint=1
  have_shellcheck=1
  require_tool actionlint \
    "brew install actionlint, or a release from rhysd/actionlint" \
    || { have_actionlint=0; status=2; }
  # actionlint reads run scripts through shellcheck whether or
  # not the shellcheck step is selected by globs, and drops the
  # rule when shellcheck is missing, so presence is asserted
  # either way, as in the action.
  require_tool shellcheck "brew install shellcheck" \
    || { have_shellcheck=0; status=2; }
  if [ "$have_shellcheck" -eq 1 ]; then
    shellcheck --version > /dev/null || status=$?
  fi
  if [ "$have_actionlint" -eq 1 ]; then
    # The ignores name the exact diagnostics the pinned
    # actionlint schema raises for the concurrency queue key
    # and the reusable-workflow job properties GitHub accepts;
    # every other diagnostic fails, as in the action.
    (cd "$work_dir" && actionlint -pyflakes= \
      -ignore 'unexpected key "queue" for "concurrency" section\. expected one of "cancel-in-progress", "group"' \
      -ignore 'property "(workflow_repository|workflow_sha)" is not defined in object type \{check_run_id: number; container:') \
      || status=$?
  fi
  if [ -z "$shellcheck_globs" ]; then
    echo "shellcheck-globs is empty; shellcheck step skipped"
  elif [ "$have_shellcheck" -eq 1 ]; then
    if require_sibling actionlint/shellcheck.sh; then
      (cd "$work_dir" && INPUT_SHELLCHECK_GLOBS=$shellcheck_globs \
        bash "$script_dir/../actionlint/shellcheck.sh") || status=$?
    else
      status=2
    fi
  fi
  record actionlint "$status"
else
  skip actionlint
fi

if [ "$want_typos" -eq 1 ]; then
  echo "== lint: typos"
  status=0
  typos_args=()
  # The sibling validator owns rejecting an invalid isolated
  # value; the typos action adds --isolated only for true and
  # otherwise still runs, so mirror that flag handling here
  # instead of failing the leg a second time and suppressing
  # the tool diagnostics.
  if [ "$typos_isolated" = true ]; then
    typos_args+=(--isolated)
  fi
  if [ -n "$typos_config" ]; then
    typos_args+=(--config "$typos_config")
  fi
  # Files split on blanks and newlines, then expand as globs at
  # the checkout root. A pattern matching no file reaches typos
  # as a literal path and fails there, naming the path.
  typos_paths=()
  if [ -n "$typos_files" ]; then
    if ! normalized=$(printf '%s' "$typos_files" \
        | tr '\r\n\t' '   '); then
      echo "local-lint: cannot normalize typos-files" >&2
      status=2
      normalized=
    fi
    read -r -a patterns <<< "$normalized"
    if [ "$status" -eq 0 ] && [ "${#patterns[@]}" -eq 0 ]; then
      echo "local-lint: typos-files is blank; empty checks the tree" >&2
      status=2
    fi
    globstar=0
    if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
      globstar=1
    fi
    for pattern in ${patterns[@]+"${patterns[@]}"}; do
      if [ "$globstar" -eq 0 ] \
          && [[ "$pattern" =~ (^|/)\*\*+(/|$) ]]; then
        echo "local-lint: typos-files recursive glob needs bash 4 globstar: $pattern" >&2
        status=2
        continue
      fi
      saved_ifs=$IFS
      IFS=$'\n'
      shopt -s nullglob
      if [ "$globstar" -eq 1 ]; then
        shopt -s globstar
      fi
      # The unquoted expansion is the glob itself, in the
      # checkout root the subshell enters.
      matches=$(
        cd "$checkout_root" || exit 2
        # shellcheck disable=SC2206
        expanded=($pattern)
        if [ "${#expanded[@]}" -gt 0 ]; then
          printf '%s\n' "${expanded[@]}"
        fi
      )
      matches_status=$?
      shopt -u nullglob
      if [ "$globstar" -eq 1 ]; then
        shopt -u globstar
      fi
      IFS=$saved_ifs
      if [ "$matches_status" -ne 0 ]; then
        echo "local-lint: cannot enter checkout root: $checkout_root" >&2
        status=2
        continue
      fi
      if [ -z "$matches" ]; then
        typos_paths+=("$pattern")
      else
        while IFS= read -r match; do
          typos_paths+=("$match")
        done <<< "$matches"
      fi
    done
  fi
  if require_tool typos \
      "brew install typos-cli, or cargo install typos-cli"; then
    if [ "$status" -eq 0 ]; then
      # -- keeps a leading-dash path (a root -notes.rs matched
      # by *.rs) a path, never a typos option.
      if [ "${#typos_paths[@]}" -gt 0 ]; then
        (cd "$checkout_root" && typos \
          ${typos_args[@]+"${typos_args[@]}"} -- \
          "${typos_paths[@]}") || status=$?
      else
        (cd "$checkout_root" && typos \
          ${typos_args[@]+"${typos_args[@]}"}) || status=$?
      fi
    fi
  else
    status=2
  fi
  record typos "$status"
else
  skip typos
fi

if [ "$want_narration" -eq 1 ]; then
  echo "== lint: narration"
  status=0
  require_tool python3 "install Python 3 (brew install python)" \
    || status=2
  require_tool git "install git (brew install git)" || status=2
  require_sibling narration-check/narration.sh || status=2
  if [ "$status" -eq 0 ]; then
    # EVENT_BASE_SHA is the action's event value; locally it
    # is empty, never the caller's environment, so an empty
    # narration-base derives the base in the checkout.
    (cd "$work_dir" && INPUT_BASE=$narration_base \
      INPUT_SCAN=$narration_scan INPUT_PATHS=$narration_paths \
      INPUT_ALLOWLIST_FILE=$narration_allowlist_file \
      INPUT_COMMENT_LENGTH=$narration_comment_length \
      INPUT_COMMENT_MAX_WIDTH=$narration_comment_max_width \
      INPUT_COMMENT_MAX_LINES=$narration_comment_max_lines \
      INPUT_COMMENT_MAX_WORDS=$narration_comment_max_words \
      INPUT_COMMENT_WIDTH_EXEMPT_PATHS=$narration_comment_width_exempt_paths \
      INPUT_SELF_TEST=true EVENT_BASE_SHA='' \
      bash "$script_dir/../narration-check/narration.sh") \
      || status=$?
  fi
  record narration "$status"
else
  skip narration
fi

if [ "$want_dependency_review" -eq 1 ]; then
  echo "dependency-review: not run locally; it reads the GitHub pull-request dependency graph, so CI runs it on pull requests"
  skip dependency-review
  outcomes="$outcomes dependency-review-skip=success"
else
  skip dependency-review
  skip dependency-review-skip
fi

echo "== lint: result"
OUTCOMES=$outcomes bash "$script_dir/result.sh"
