#!/usr/bin/env bash
# Tests for toolchain-pin.sh with a stub curl answering the GitHub
# API from fixed dates. TOOLCHAIN_PIN_NOW_EPOCH fixes "now" at
# 2026-12-18T00:00:00Z.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/workflows"
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
cat >> "$CURL_STDIN_LOG"
url="${!#}"
case "$url" in
  */commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
    printf '{"commit":{"committer":{"date":"2026-12-10T00:00:00Z"}}}\n'
    ;;
  */commits/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)
    printf '{"commit":{"committer":{"date":"2026-01-01T00:00:00Z"}}}\n'
    ;;
  */commits/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee)
    printf '{"commit":{"committer":{"date":"2027-06-01T00:00:00Z"}}}\n'
    ;;
  */commits/stable|*/commits/master|*/commits/feature/x)
    printf '{"sha":"cccccccccccccccccccccccccccccccccccccccc"}\n'
    ;;
  *)
    exit 22
    ;;
esac
STUB
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
export CURL_LOG="$tmp/curl.log"
export CURL_STDIN_LOG="$tmp/curl-stdin.log"
export TOOLCHAIN_PIN_NOW_EPOCH=1797552000

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

pin_file() {
  printf '%s\n' 'jobs:' '  test:' '    steps:' \
    "      - uses: dtolnay/rust-toolchain@$2 # stable" > "$1"
}

cd "$tmp"
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
pin_file workflows/release.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

# One fresh pin across two files passes.
INPUT_FILES="workflows/test.yml workflows/release.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "fresh pin rejected"

# The default glob shape finds the same files.
INPUT_FILES="workflows/*.y*ml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "glob file list rejected"

# A quoted uses value, an uppercase SHA, and a commented-out pin
# beside the real one all parse as the one pin.
printf '%s\n' \
  '# - uses: dtolnay/rust-toolchain@stable' \
  'jobs:' '  test:' '    steps:' \
  '      - uses: "dtolnay/rust-toolchain@AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"' \
  > workflows/test.yml
INPUT_FILES="workflows/test.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "quoted uppercase pin rejected"

# The token reaches curl on stdin, never in argv.
: > "$CURL_LOG"
: > "$CURL_STDIN_LOG"
INPUT_FILES="workflows/test.yml" INPUT_TOKEN=fixture-token \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "token run rejected"
if grep -q "fixture-token" "$CURL_LOG"; then
  fail "token in curl argv"
fi
grep -q "Authorization: Bearer fixture-token" "$CURL_STDIN_LOG" \
  || fail "token not in curl stdin config"

# A case-variant owner still names the pin: a branch ref under it
# fails the one-SHA check.
printf '%s\n' 'jobs:' '  test:' '    steps:' \
  '      - uses: Dtolnay/Rust-Toolchain@stable' > workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "case-variant branch pin accepted"
fi

# A directory and a binary file beside a good pin fail: an
# unreadable workflow file is unchecked, never skipped.
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
mkdir -p workflows/dir.yml
if INPUT_FILES="workflows/test.yml workflows/dir.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "directory accepted as workflow file"
fi
printf '\xff\xfe\x00binary\n' > workflows/binary.yml
if INPUT_FILES="workflows/test.yml workflows/binary.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "binary workflow file accepted"
fi

# A pin dated in the future fails.
pin_file workflows/test.yml eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "future-dated pin accepted"
fi

# An old branch pin fails and names the current branch HEAD.
pin_file workflows/test.yml bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
pin_file workflows/release.yml bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > "$tmp/out" 2>&1; then
  fail "old pin accepted"
fi
grep -q "cccccccccccccccccccccccccccccccccccccccc" "$tmp/out" \
  || fail "re-pin message lacks branch HEAD: $(cat "$tmp/out")"

# A huge or empty max-age-days fails instead of passing the old
# pin; empty branch and upstream inputs fail instead of silently
# taking defaults; a dot-segment upstream fails; a branch with an
# invalid ref component fails before any lookup.
for spec in "INPUT_MAX_AGE_DAYS=99999999999999999999999" \
    "INPUT_MAX_AGE_DAYS=" "INPUT_BRANCH=" \
    "INPUT_BRANCH=x.lock/y" "INPUT_BRANCH=a/.b" \
    "INPUT_BRANCH=a/b.lock" \
    "INPUT_UPSTREAM_REPOSITORY=" "INPUT_UPSTREAM_REPOSITORY=../.." \
    "INPUT_UPSTREAM_REPOSITORY=owner/.."; do
  # The unquoted expansion splits the NAME=value list for env.
  # shellcheck disable=SC2086
  if INPUT_FILES="workflows/test.yml" env $spec \
      bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
    fail "invalid input accepted: $spec"
  fi
done

# A branch name with a slash resolves and names its HEAD.
if INPUT_FILES="workflows/test.yml" INPUT_BRANCH="feature/x" \
    bash "$script_dir/toolchain-pin.sh" > "$tmp/out" 2>&1; then
  fail "old pin accepted for slash branch"
fi
grep -q "feature/x HEAD cccccccccccccccccccccccccccccccccccccccc" \
  "$tmp/out" || fail "slash branch re-pin message: $(cat "$tmp/out")"

# Resolve-only mode accepts the old pin.
INPUT_FILES="workflows/test.yml" INPUT_MAX_AGE_DAYS=0 \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "resolve-only old pin rejected"

# Two different pins fail.
pin_file workflows/release.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if INPUT_FILES="workflows/test.yml workflows/release.yml" \
    INPUT_MAX_AGE_DAYS=0 bash "$script_dir/toolchain-pin.sh" \
    > /dev/null 2>&1; then
  fail "two pins accepted"
fi

# A non-SHA ref, a missing file, no pin, and an unresolvable pin
# all fail.
pin_file workflows/test.yml stable
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "branch ref accepted as pin"
fi
if INPUT_FILES="workflows/missing.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "missing file accepted"
fi
printf 'name: test\n' > workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "file without a pin accepted"
fi
pin_file workflows/test.yml dddddddddddddddddddddddddddddddddddddddd
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "unresolvable pin accepted"
fi

# Every YAML shape of a uses value counts as a pin: flow mapping,
# quoted key, and folded scalar beside a good SHA pin fail.
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '%s\n' \
  '      - {uses: dtolnay/rust-toolchain@stable}' \
  >> workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "flow-mapping branch pin accepted"
fi
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '%s\n' \
  '      - "uses": dtolnay/rust-toolchain@stable' \
  >> workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "quoted-key branch pin accepted"
fi
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '%s\n' \
  '      - uses: >-' \
  '          dtolnay/rust-toolchain@stable' \
  >> workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "folded-scalar branch pin accepted"
fi

# A job-level uses value counts, and a dtolnay uses value with no
# ref counts as an unpinned use.
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '%s\n' \
  '  call:' \
  '    uses: dtolnay/rust-toolchain@stable' \
  >> workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "job-level branch pin accepted"
fi
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '%s\n' \
  '      - uses: dtolnay/rust-toolchain' \
  >> workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "ref-less dtolnay uses accepted"
fi

# A duplicate uses key, a non-string uses value, and invalid YAML
# beside a good pin fail: the file is unchecked, never skipped.
printf '%s\n' \
  'jobs:' '  test:' '    steps:' \
  '      - uses: dtolnay/rust-toolchain@stable' \
  '        uses: dtolnay/rust-toolchain@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
  > workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "duplicate uses key accepted"
fi
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '%s\n' \
  '      - uses: [dtolnay/rust-toolchain@stable]' \
  >> workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "non-string uses value accepted"
fi
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '%s\n' '      - uses: [unclosed' >> workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "invalid YAML accepted"
fi

# A mention in a run script is not a uses value.
printf '%s\n' \
  'jobs:' \
  '  test:' \
  '    steps:' \
  '      - uses: dtolnay/rust-toolchain@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
  '      - run: |' \
  '          echo "- uses: dtolnay/rust-toolchain@stable"' \
  > workflows/test.yml
INPUT_FILES="workflows/test.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "run-script mention counted as a pin"

# The same SHA in upper and lower case is one pin.
printf '%s\n' \
  'jobs:' '  test:' '    steps:' \
  '      - uses: dtolnay/rust-toolchain@AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' \
  '      - uses: dtolnay/rust-toolchain@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
  > workflows/test.yml
INPUT_FILES="workflows/test.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "upper and lower case SHA counted as two pins"

# An anchored step reused by alias is the one pin.
printf '%s\n' \
  'jobs:' \
  '  test:' \
  '    steps:' \
  '      - &pin' \
  '        uses: dtolnay/rust-toolchain@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
  '      - *pin' \
  > workflows/test.yml
INPUT_FILES="workflows/test.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "anchored pin rejected"

# A glob matching no file fails beside a file that matches.
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if INPUT_FILES="workflows/test.yml typo-dir/*.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "glob matching no file accepted"
fi

# A recursive glob needs globstar; bash 3.2 rejects the pattern
# instead of expanding it non-recursively.
mkdir -p rec/nested
pin_file rec/top.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
pin_file rec/nested/deep.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  INPUT_FILES="rec/**/*.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null \
    || fail "recursive glob rejected"
else
  if INPUT_FILES="rec/**/*.yml" \
      bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
    fail "recursive glob accepted without globstar"
  fi
fi
rm -rf rec

# A ** that is not a whole path component expands as * under
# every bash and needs no globstar.
mkdir -p globtest
pin_file globtest/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
INPUT_FILES="globtest/**.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "non-component ** glob rejected"
rm -rf globtest

# A uses key in env or with is an input value, not an action
# reference: beside a good pin it counts for nothing, in string
# and non-string shapes alike.
printf '%s\n' \
  'jobs:' \
  '  test:' \
  '    env:' \
  '      uses: dtolnay/rust-toolchain@stable' \
  '    steps:' \
  '      - uses: dtolnay/rust-toolchain@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
  '        with:' \
  '          uses: 12345' \
  > workflows/test.yml
INPUT_FILES="workflows/test.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "env or with uses counted as a pin"

# A composite action runs steps list holds step uses values.
printf '%s\n' \
  'runs:' \
  '  using: composite' \
  '  steps:' \
  '    - uses: dtolnay/rust-toolchain@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
  '    - uses: dtolnay/rust-toolchain@stable' \
  > workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "composite action branch pin accepted"
fi

# A step merged from an anchored mapping carries its uses value;
# an explicit uses value overriding the merged one is the pin.
printf '%s\n' \
  'x-step: &step' \
  '  uses: dtolnay/rust-toolchain@stable' \
  'jobs:' \
  '  test:' \
  '    steps:' \
  '      - <<: *step' \
  > workflows/test.yml
if INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "merged step branch pin accepted"
fi
printf '%s\n' \
  'x-step: &step' \
  '  uses: dtolnay/rust-toolchain@stable' \
  'jobs:' \
  '  test:' \
  '    steps:' \
  '      - <<: *step' \
  '        uses: dtolnay/rust-toolchain@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
  > workflows/test.yml
INPUT_FILES="workflows/test.yml" \
  bash "$script_dir/toolchain-pin.sh" > /dev/null \
  || fail "explicit uses overriding merged value rejected"

# Deeply nested YAML fails with a named parse error, not a
# traceback.
python3 -c 'print("a: " + "[" * 3000 + "]" * 3000)' \
  > workflows/deep.yml
if INPUT_FILES="workflows/deep.yml" \
    bash "$script_dir/toolchain-pin.sh" > "$tmp/out" 2>&1; then
  fail "deeply nested YAML accepted"
fi
grep -q "cannot parse workflow file" "$tmp/out" \
  || fail "deep YAML error is unnamed: $(cat "$tmp/out")"
if grep -q "Traceback" "$tmp/out"; then
  fail "deep YAML died with a traceback"
fi
rm workflows/deep.yml
pin_file workflows/test.yml aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

# Without PyYAML the pin check fails instead of passing unchecked.
mkdir -p "$tmp/no-yaml"
printf 'raise ImportError("no yaml")\n' > "$tmp/no-yaml/yaml.py"
if PYTHONPATH="$tmp/no-yaml" INPUT_FILES="workflows/test.yml" \
    bash "$script_dir/toolchain-pin.sh" > /dev/null 2>&1; then
  fail "missing PyYAML accepted"
fi

# The action pins the test clock hook empty against an inherited
# job environment moving "now".
grep -qF 'TOOLCHAIN_PIN_NOW_EPOCH: ""' "$script_dir/action.yml" \
  || fail "action does not pin the clock hook against inherited job env"

echo "toolchain-pin tests passed"
