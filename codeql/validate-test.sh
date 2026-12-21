#!/usr/bin/env bash
# Tests for validate.sh.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)

valid() {
  INPUT_LANGUAGE="$1" INPUT_BUILD_MODE="$2" INPUT_QUERIES="$3" \
    INPUT_UPLOAD="$4" INPUT_BUILD_COMMAND="${5:-}" \
    INPUT_CATEGORY="${6:-}" bash "$script_dir/validate.sh"
}
invalid() {
  if valid "$@" 2> /dev/null; then
    echo "FAIL: accepted language=$1 build-mode=$2 queries=$3 upload=$4 build-command=${5:-} category=${6:-}" >&2
    exit 1
  fi
}

valid rust none security-and-quality true
valid actions none "" false
valid actions none "" failure-only
valid c-cpp autobuild security-extended true
valid c-cpp manual security-extended true "make -j4"
valid go autobuild "" true
valid swift manual "" true "xcodebuild build"
valid java-kotlin none "" true
valid rust none "codeql/rust-queries:codeql-suites/rust-security-and-quality.qls" true
valid rust none "+security-and-quality" true
valid rust none "security-extended, security-and-quality" true
valid rust none "" true "" "/language:rust"
# Legacy default categories from a pre-shared workflow stay
# passable, so adoption can keep the existing configuration.
valid rust none "" true "" ".github/workflows/codeql.yml:analyze/language:rust"
valid actions none "" true "" ".github/workflows/codeql.yml:analyze/build-mode:none/language:actions"
valid rust none "" true "" ".github/workflows/codeql.yaml:analyze"
# A dot-stem filename segment is only degenerate as the legacy
# workflow filename; a custom category keeps it.
valid rust none "" true "" "/custom/..yml"
valid rust none "" true "" "/custom/..yaml"
invalid rust none "" true "" ".github/workflows/..yml:analyze"
invalid rust none "" true "" ".github/workflows/...yml:analyze"
invalid rust none "" true "" ".github/workflows/...yaml:analyze"
# Only the filename's one extension strips: a stem ending in
# the other extension is not a dot stem.
valid rust none "" true "" ".github/workflows/..yaml.yml:analyze"
valid rust none "" true "" ".github/workflows/..yml.yaml:analyze"
invalid "" none security-and-quality true
invalid cobol none security-and-quality true
invalid rust sometimes security-and-quality true
invalid rust none "security and quality" true
invalid rust none security-and-quality yes
# Unsupported language/build-mode pairs.
invalid swift none "" true
invalid go none "" true
invalid rust autobuild "" true
invalid rust manual "" true "cargo build"
invalid python autobuild "" true
invalid actions manual "" true "make"
# Manual mode without its build command, and a build command
# outside manual mode.
invalid c-cpp manual "" true
invalid c-cpp manual "" true ""
invalid c-cpp manual "" true "   "
invalid c-cpp manual "" true " 	 "
invalid c-cpp autobuild "" true "   "
valid c-cpp manual "" true " make -j4 "
# A comment-only or no-op-only command builds nothing.
invalid c-cpp manual "" true "# make"
invalid c-cpp manual "" true ":"
invalid c-cpp manual "" true "true"
invalid c-cpp manual "" true "true # build"
invalid c-cpp manual "" true ":; true"
invalid c-cpp manual "" true "(true)"
invalid c-cpp manual "" true "exit 0"
invalid c-cpp manual "" true "echo building"
valid c-cpp manual "" true "true && make -j4"
valid c-cpp manual "" true "# build
make -j4"
# No-op segments with arguments, assignments, wrappers, and
# print commands build nothing in the common spellings the
# bounded heuristic lists; a separator inside quotes or a
# comment is not a segment, and a build segment that cannot run
# is not a build.
# The single-quoted command substitutions in the lists are the
# commands under test, not expansions in this script.
# shellcheck disable=SC2016
for command in \
  "true foo" ": foo" "false foo" "pwd -L" "export" "umask" \
  "umask 022" "FOO=bar true" "x=1 y=2" "readonly x=1" \
  "declare x=1" "alias x=true" "/bin/true" "env true" \
  "env FOO=bar" "bash -c true" "sh -ec 'echo hi'" "eval true" \
  'echo "a;make"' "printf x | cat" "command true" \
  "builtin true" "builtin make" "exec true" "timeout 5 true" \
  "nice -n 5 true" "xargs true" "xargs" "sleep 1" "cat file" \
  "ls -la" "test -f x" "[ -f x ]" "[[ -f x ]]" "cd /tmp && pwd" \
  "command -v make" "type make" 'echo $(true)' \
  "false && make" "true || make" "exit 0; make" \
  "if false; then make; fi" "while false; do make; done" \
  "for i in; do make; done" "f() { make; }" \
  "f() { true; }; f" "make() { true; }; make" \
  "alias m=make; m" "make --version" "make -n" \
  "python3 -c pass" "find . -name x" "grep -r foo ." \
  "trap - EXIT" "true > /dev/null" "> file" \
  "bash -euo pipefail -c true" "git status" "jq . file" \
  "docker run --rm alpine true" "uv run true" \
  "xvfb-run true" "python3 -c 'print(1)'"; do
  invalid c-cpp manual "" true "$command"
done
invalid c-cpp manual "" true "cat <<EOF
make
EOF"
# shellcheck disable=SC2016
for command in \
  "make -j4" "env FOO=bar make" "FOO=bar make" "bash -c make" \
  "eval make" "timeout 5 make" "xargs make" "command make" \
  "exec make" "sudo make" "cat file | make" \
  'echo "a;make"; make' 'echo $(make)' \
  "if [ -f Makefile ]; then make; fi" \
  "for d in a b; do make -C \$d; done" \
  "case \$OS in Linux) make;; *) true;; esac" \
  "f() { make; }; f" "trap 'make' EXIT" "./build.sh" \
  "cargo build" "cmake --build build" "false || make" \
  "bash -euo pipefail -c make" "docker run --rm alpine make" \
  "uv run pytest"; do
  valid c-cpp manual "" true "$command"
done
valid c-cpp manual "" true "bash <<EOF
make
EOF"

# Arithmetic conditions and headers evaluate like other
# conditions: a print-only body under one builds nothing, and a
# body a known condition cannot reach is not a build.
# shellcheck disable=SC2016
for command in \
  "for ((i=0;i<3;i++)); do echo \$i; done" \
  "while ((x<3)); do echo; ((x++)); done" \
  "until ((x>3)); do echo; break; done" \
  "if ((1)); then echo; fi" \
  "if ((0)); then make; fi" \
  "if ((2)); then echo; else make; fi" \
  "if ((0)); then echo; elif ((1)); then echo; else make; fi" \
  "while ((0)); do make; done" \
  "until ((1)); do make; done" \
  "for ((i=0;i<0;i++)); do make; done" \
  "((0)) && make" "((1)) || make" "! ((1)) && make" \
  "x=0; if ((x)); then make; fi" \
  "x=1; if ((x)); then echo; else make; fi" \
  "case x in x) ((1));; esac" \
  "time -p ((1)); echo" \
  "[[ 1 == 2 ]] && make" "[[ 1 == 1 ]] || make" \
  "[ 1 = 2 ] && make" "test 1 = 2 && make" \
  "let x=0 && make" "let x=1 || make"; do
  invalid c-cpp manual "" true "$command"
done
# A command name spelled through a substitution, a parameter
# default, or a variable assigned in the command resolves to
# the command it names.
# shellcheck disable=SC2016
for command in \
  '$(echo true)' '$(printf true)' '`echo true`' \
  '${x:-true}' "x=true; \$x" "x=echo; \$x hi" \
  'echo\ hi' "'echo hi'" '"$(echo true)"' \
  '$(echo -n true)' "$(printf '%s' true)" \
  '$(echo t)rue' 't$(echo rue)' '${x:-t}rue' \
  "x=t; \${x}rue" "x=true; \"\$x\"" "x=; \${x:-true}" \
  "unset x; \${x:-true}" "export x=true; \$x" \
  "declare x=true; \$x" "x=\$(echo true); \$x" \
  "y=true; x=\$y; \$x" "for x in true; do \$x; done" \
  "for x in echo; do \$x hi; done" '$(echo echo hi)' \
  "x=env; \$x true" "x=bash; \$x -c true" \
  "env \$(echo true)" "eval \${x:-true}" \
  "bash -c \${x:-true}" "x=true; eval \"\$x\"" \
  "read x <<< true; \$x" "printf -v x true; \$x" \
  "set -- true; \$1" "{true,make}" "''" \
  "x=; \"\$x\"" '$(true)' '$(echo /bin/true)' \
  "mapfile -t a <<< true; \${a[0]}" \
  "while read -r x; do \$x; done <<< true" \
  "for ((i=0;i<3;i++)); do x=true; done; \$x" \
  '$(case a in a) echo true;; *) echo make;; esac)' \
  "a=(echo hi); \"\${a[@]}\""; do
  invalid c-cpp manual "" true "$command"
done

# The same shapes with a real build, or a name that cannot
# resolve inside the command, still pass.
# shellcheck disable=SC2016
for command in \
  "for ((i=0;i<3;i++)); do make; done" \
  "while ((x<3)); do make; ((x++)); done" \
  "until ((x>3)); do make; break; done" \
  "if ((1)); then make; fi" \
  "if ((0)); then echo; else make; fi" \
  "x=make; \$x" '$(echo make)' '${x:-make}' \
  "x=echo; \$x hi; make" "for x in make; do \$x; done" \
  '$BUILD_CMD' "x=\$BUILD_CMD; \$x" \
  "if [[ -n \$DEBUG ]]; then make; fi" \
  "case \$OS in Linux) make;; *) true;; esac"; do
  valid c-cpp manual "" true "$command"
done
# A shell fed a literal no-op, an array element assigned a
# no-op, a build after a known failure under errexit, and a
# special parameter as the command name build nothing.
# shellcheck disable=SC2016
for command in \
  "bash <<< true" "bash -s <<< true" \
  "source /dev/stdin <<< true" ". /dev/stdin <<< true" \
  "echo true | bash" "printf %s true | sh" \
  "cat <<< true | bash" "bash < <(echo true)" \
  'a[0]=true; ${a[0]}' 'a+=(true); ${a[0]}' \
  "set -e; false; make" "set -e; test -f /nonexistent; make" \
  "set -e; grep -q x /dev/null; make" "set -e; ((0)); make" \
  "set -e; let 0; make" '$0' '$$' '$!' '$RANDOM' '$LINENO' \
  '$SECONDS' '$PPID' '$UID' '$BASH_VERSION' '${#x}' \
  '$((1+1))' '$?'; do
  invalid c-cpp manual "" true "$command"
done
# Top-level return, break, and continue error and run the next
# command, and a namespace wrapper's optional-argument option
# does not consume the command after it.
for command in \
  "return; make" "break; make" "continue; make" \
  "return 0; make" "break 2; make" "continue 2; make" \
  "nsenter -t 1 -m make" "nsenter --target 1 --mount make" \
  "nsenter -u make" "nsenter -i make" "nsenter -n make" \
  "nsenter -U make" "nsenter -p make" \
  "unshare --mount-proc make" "echo make | bash" \
  "bash <<< make" "set -e; true; make" \
  "set -e; false && true; make"; do
  valid c-cpp manual "" true "$command"
done
# Malformed input fails closed instead of counting as a build:
# a trailing redirection, an unterminated quote, substitution,
# heredoc, or compound, and a doubled separator.
# shellcheck disable=SC2016
for command in \
  "true >" "true >>" "true <" "true 2>" "true >&" "true <&" \
  "true >|" "true <<" "true <<<" "make > /dev/null 2>" \
  "echo hi >" "'unterminated" '"unterminated' "make (" \
  "case x in" "f() {" 'echo ${x' "select x in; do" \
  "true & & make"; do
  invalid c-cpp manual "" true "$command"
done
invalid c-cpp manual "" true "bash <<EOF
true"
# Deep nesting and repeated brace expansion fail closed with a
# named error instead of running until the job timeout.
deep=$(printf '(%.0s' $(seq 1 200))
invalid c-cpp manual "" true "${deep}true"
braces=$(printf '{a,b}%.0s' $(seq 1 30))
invalid c-cpp manual "" true "$braces"
# A subshell at list position and a standalone process
# substitution run their command, in the common spellings.
# shellcheck disable=SC2016
for command in \
  "(make)" "(cd sub && make)" "make; (true)" "{ (make); }" \
  "if (make); then true; fi" "while (make); do true; done" \
  "bash <(curl -s https://example.invalid)" \
  "source <(direnv export bash); make" \
  "while read -r f; do cc -c \$f; done < <(find . -name '*.c')" \
  "mapfile -t a < <(ls); make" "make > >(tee log)" \
  "exec > >(tee log); make" "diff <(make -n) expected; make"; do
  valid c-cpp manual "" true "$command"
done
# shellcheck disable=SC2016
for command in \
  "(true)" "bash <(echo true)" "source <(echo true)" \
  "bash < <(echo true)" \
  'mapfile -t a < <(echo true); ${a[0]}' "true > >(cat)"; do
  invalid c-cpp manual "" true "$command"
done
# An unknown substitution or positional value makes a branch
# possible, not impossible, and an unknown script counts as
# building.
# shellcheck disable=SC2016
for command in \
  'case "$(uname -s)" in Darwin) make;; Linux) make;; esac' \
  'case $(uname -s) in Darwin) make;; esac' \
  'if [ "$(uname)" = Linux ]; then make; fi' \
  '[ "$(uname)" = Linux ] && make' \
  'case "$1" in build) make;; esac' \
  'bash -c "$1"' 'sh -c "$@"' 'eval "$@"' \
  'case x in $PAT) make;; esac' \
  '[[ $(uname) == Linux ]] && make' \
  'x=true; [[ $x == true ]] && make' \
  "bash -c '\$1' name make"; do
  valid c-cpp manual "" true "$command"
done
# shellcheck disable=SC2016
for command in \
  'case x in y) make;; esac' '[ x = y ] && make' \
  'x=; [[ -n $x ]] && make' \
  "bash -c '\$1' name true" 'set -- true; $1'; do
  invalid c-cpp manual "" true "$command"
done
# env -S splits its value into env arguments wherever it
# follows the other env options, and a find action
# that runs a command or deletes is not a read-only inspection.
# shellcheck disable=SC2016
for command in \
  "env -S 'make -j4'" "env -S make" "env --split-string=make" \
  "env --split-string 'make -j4'" "env -S 'FOO=bar make'" \
  "env -S '-i make'" "env -i -S 'make -j4'" \
  "env -u FOO -S 'make -j4'" "env -C /tmp -S 'make -j4'" \
  "env --ignore-environment -S 'make -j4'" \
  "env -0 -S 'make -j4'" "env -i --split-string='make -j4'" \
  "env -i -Smake" "env -u FOO -S 'FOO=bar make'" \
  "env -v -S 'make -j4'" "env --block-signal -S 'make -j4'" \
  "env --unset FOO -S 'make -j4'" "env -iu FOO -S 'make -j4'" \
  "env -i -S '-u FOO make'" "timeout 5 env -i -S 'make -j4'" \
  'find . -exec make \;' \
  'find . -exec make {} +' 'find . -execdir make \;' \
  'find . -ok make \;' 'find . -okdir make \;' \
  "find . -delete"; do
  valid c-cpp manual "" true "$command"
done
for command in \
  "env -S true" "env -S 'true -x'" "env -i -S true" \
  "env -u FOO -S true" "env -i --split-string=true" \
  "env -i -Strue" "env - true" 'find . -exec true \;' \
  "find . -name x"; do
  invalid c-cpp manual "" true "$command"
done
# A reserved word in command position is malformed, and two
# commands with no separator between them are malformed.
for command in \
  "done" "fi" "esac" "then" "else" "do" "}" "elif" \
  "make; done" "true (make)"; do
  invalid c-cpp manual "" true "$command"
done
# The bound: an unrecognized command and an unlisted tool
# subcommand count as building. Review owns those shapes.
for command in \
  "./true" "frobnicate" "cargo tree" "go list" "docker ps"; do
  valid c-cpp manual "" true "$command"
done
invalid c-cpp autobuild "" true "make"
invalid c-cpp none "" true "make"
# Malformed queries and category.
invalid rust none "security-extended," true
invalid rust none ",security-extended" true
invalid rust none "security-extended,,security-and-quality" true
invalid rust none "" true "" "language:rust"
invalid rust none "" true "" "/language: rust"
invalid rust none "" true "" "github/workflows/codeql.yml:analyze/language:rust"
invalid rust none "" true "" ".github/workflows/codeql.yml analyze"
invalid rust none "" true "" "../codeql.yml:analyze/language:rust"
invalid rust none "" true "" "//"
invalid rust none "" true "" "/language:"
invalid rust none "" true "" ".github/workflows/codeql.yml:analyze//language:rust"
invalid rust none "" true "" ".github/workflows/codeql.yml:analyze/../language:rust"
invalid rust none "" true "" ".github/workflows/..yml:analyze"
invalid rust none "" true "" ".github/workflows/codeql.yml:analyze/./language:rust"
invalid rust none "" true "" ".github/workflows/codeql.yml:analyze::rust"
invalid rust none "" true "" "/language::rust"

echo "codeql validate tests passed"
