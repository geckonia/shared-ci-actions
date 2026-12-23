#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
# Simulated cache reports never append to the runner
# summary this suite runs under: clear it for the whole
# suite (the dedicated summary assertion sets its own
# file) and pin the ambient file size across the report
# invocations below.
ambient_summary=${GITHUB_STEP_SUMMARY:-}
ambient_size=0
if [ -n "$ambient_summary" ] && [ -f "$ambient_summary" ]; then
  ambient_size=$(wc -c < "$ambient_summary")
fi
unset GITHUB_STEP_SUMMARY
mkdir -p "$tmp/context"
printf 'FROM scratch\n' > "$tmp/context/Dockerfile"

INPUT_CONTEXT="$tmp/context" bash "$here/validate.sh" > /dev/null \
  || fail "valid inputs"
INPUT_CONTEXT="$tmp/context" INPUT_PUSH=true INPUT_TAGS='example/tool:latest' \
  bash "$here/validate.sh" > /dev/null || fail "push with tags"
# Load is the smoke shape: one platform, tagged, no push.
# Cache mode and write take their documented values.
INPUT_CONTEXT="$tmp/context" INPUT_LOAD=true \
  INPUT_TAGS='example/tool:smoke' INPUT_PLATFORMS='linux/amd64' \
  bash "$here/validate.sh" > /dev/null || fail "load with tags"
INPUT_CONTEXT="$tmp/context" INPUT_CACHE_MODE=min \
  INPUT_CACHE_WRITE=false \
  bash "$here/validate.sh" > /dev/null || fail "cache min, no write"
# Restore off is the tag shape: build off restored state.
INPUT_CONTEXT="$tmp/context" INPUT_CACHE_RESTORE=false \
  bash "$here/validate.sh" > /dev/null || fail "cache no restore"
for bad in \
  "INPUT_CONTEXT=$tmp/context INPUT_PUSH=yes" \
  "INPUT_CONTEXT=$tmp/context INPUT_PUSH=true" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_SCOPE=bad/scope" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_SAVE_IF_MAIN=yes" \
  "INPUT_CONTEXT=$tmp/missing" \
  "INPUT_CONTEXT=$tmp/context INPUT_PLATFORMS=linux/amd64;rm" \
  "INPUT_CONTEXT=$tmp/context INPUT_LOAD=yes INPUT_TAGS=example/tool:smoke" \
  "INPUT_CONTEXT=$tmp/context INPUT_LOAD=true" \
  "INPUT_CONTEXT=$tmp/context INPUT_LOAD=true INPUT_PUSH=true INPUT_TAGS=example/tool:smoke" \
  "INPUT_CONTEXT=$tmp/context INPUT_LOAD=true INPUT_TAGS=example/tool:smoke INPUT_PLATFORMS=linux/amd64,linux/arm64" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_MODE=full" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_WRITE=yes" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_RESTORE=yes"; do
  # shellcheck disable=SC2086
  if env $bad bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done

# An explicitly empty input is a caller typo, not the default:
# the action forwards the raw value to build-push-action.
for bad in \
  "INPUT_CONTEXT=$tmp/context INPUT_PUSH=" \
  "INPUT_CONTEXT=$tmp/context INPUT_LOAD=" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_MODE=" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_WRITE=" \
  "INPUT_CONTEXT=$tmp/context INPUT_PROVENANCE=" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_SCOPE=" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_RESTORE=" \
  "INPUT_CONTEXT=$tmp/context INPUT_CACHE_SAVE_IF_MAIN=" \
  "INPUT_CONTEXT= INPUT_FILE=$tmp/context/Dockerfile" \
  "INPUT_CONTEXT=$tmp/context/Dockerfile INPUT_FILE=$tmp/context/Dockerfile"; do
  # shellcheck disable=SC2086
  if env $bad bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done

# A Dockerfile override names the file to build: the context
# needs no Dockerfile of its own, a missing or directory
# override fails even when the context has one, and an empty
# override takes the context default.
mkdir -p "$tmp/bare" "$tmp/elsewhere"
printf 'FROM scratch\n' > "$tmp/elsewhere/Dockerfile.custom"
INPUT_CONTEXT="$tmp/bare" INPUT_FILE="$tmp/elsewhere/Dockerfile.custom" \
  bash "$here/validate.sh" > /dev/null || fail "Dockerfile override"
INPUT_CONTEXT="$tmp/context" INPUT_FILE='' \
  bash "$here/validate.sh" > /dev/null || fail "empty override default"
for bad in \
  "INPUT_CONTEXT=$tmp/context INPUT_FILE=$tmp/elsewhere/missing" \
  "INPUT_CONTEXT=$tmp/context INPUT_FILE=$tmp/elsewhere" \
  "INPUT_CONTEXT=$tmp/bare"; do
  # shellcheck disable=SC2086
  if env $bad bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted: $bad"
  fi
done

# Valid platform lists build every named platform; an empty
# entry or a separator that is not a comma fails.
for platforms in 'linux/amd64' 'linux/amd64,linux/arm64' \
    'linux/amd64, linux/arm64' 'linux/arm/v7' \
    'linux/amd64,linux/arm64,linux/arm/v7'; do
  INPUT_CONTEXT="$tmp/context" INPUT_PLATFORMS="$platforms" \
    bash "$here/validate.sh" > /dev/null \
    || fail "valid platforms: $platforms"
done
for platforms in 'linux/amd64,' ',linux/amd64' \
    'linux/amd64,,linux/arm64' 'linux/amd64 linux/arm64' \
    'linux/amd64;linux/arm64' '/amd64' 'linux/'; do
  if INPUT_CONTEXT="$tmp/context" INPUT_PLATFORMS="$platforms" \
      bash "$here/validate.sh" > /dev/null 2>&1; then
    fail "accepted platforms: $platforms"
  fi
done

# Input defaults and step env wiring are asserted where they
# sit: a deleted env line or a flipped default changes what a
# caller who sets nothing gets, and the CI fixtures pass
# explicit values, so they do not see it.
action="$here/action.yml"
input_default() {
  awk -v input="  $1:" '
    $0 == input { in_input = 1; next }
    in_input && /^  [a-z]/ { exit }
    in_input && /^    default:/ {
      sub(/^    default: ?/, ""); print; exit
    }
  ' "$action"
}
assert_default() {
  local got
  got=$(input_default "$1")
  test "$got" = "$2" || fail "$1 default is '$got', want '$2'"
}
assert_default context .
assert_default file '""'
assert_default tags '""'
assert_default platforms '""'
assert_default push '"false"'
assert_default load '"false"'
assert_default build-args '""'
assert_default target '""'
assert_default cache-scope docker
assert_default cache-mode max
assert_default cache-write '"true"'
assert_default cache-restore '"true"'
assert_default cache-save-if-main '"true"'
assert_default provenance '"false"'

step_lines() {
  # The block starts at the step name line, so a condition or
  # env entry anywhere in the step is that step's own.
  awk -v marker="$1" '
    /^    - name:/ {
      if (found) { printf "%s", block; exit }
      block = ""; found = 0
    }
    { block = block $0 "\n"; if ($0 == marker) found = 1 }
    END { if (found) printf "%s", block }
  ' "$action"
}

# The validate step receives every input validate.sh reads
# through the environment.
validate_block=$(step_lines '    - name: Validate docker-build inputs')
[ -n "$validate_block" ] || fail "missing Validate step"
# shellcheck disable=SC2016
for line in \
    '        INPUT_PUSH: ${{ inputs.push }}' \
    '        INPUT_LOAD: ${{ inputs.load }}' \
    '        INPUT_CACHE_MODE: ${{ inputs.cache-mode }}' \
    '        INPUT_CACHE_WRITE: ${{ inputs.cache-write }}' \
    '        INPUT_CACHE_RESTORE: ${{ inputs.cache-restore }}' \
    '        INPUT_TAGS: ${{ inputs.tags }}' \
    '        INPUT_CACHE_SCOPE: ${{ inputs.cache-scope }}' \
    '        INPUT_CACHE_SAVE_IF_MAIN: ${{ inputs.cache-save-if-main }}' \
    '        INPUT_PLATFORMS: ${{ inputs.platforms }}' \
    '        INPUT_CONTEXT: ${{ inputs.context }}' \
    '        INPUT_FILE: ${{ inputs.file }}' \
    '        INPUT_PROVENANCE: ${{ inputs.provenance }}' \
    '        ACTION_PATH: ${{ github.action_path }}' \
    '        bash "$action_path/validate.sh"'; do
  grep -qxF "$line" <<< "$validate_block" \
    || fail "Validate step does not wire: $line"
done

# The Build step forwards every build input and the layer
# cache; a line on another step does not build the image.
build_block=$(step_lines '      id: build')
[ -n "$build_block" ] || fail "missing Build step"
# shellcheck disable=SC2016
for line in \
    '        context: ${{ inputs.context }}' \
    '        file: ${{ inputs.file }}' \
    '        tags: ${{ inputs.tags }}' \
    '        platforms: ${{ inputs.platforms }}' \
    '        push: ${{ inputs.push }}' \
    '        load: ${{ inputs.load }}' \
    '        build-args: ${{ inputs.build-args }}' \
    '        target: ${{ inputs.target }}' \
    '        provenance: ${{ inputs.provenance }}' \
    '        sbom: "false"' \
    "        cache-from: \${{ inputs.cache-restore == 'true' && format('type=gha,scope={0}', inputs.cache-scope) || '' }}" \
    "        cache-to: \${{ inputs.cache-write == 'true' && (inputs.cache-save-if-main != 'true' || github.ref == 'refs/heads/main') && format('type=gha,mode={0},scope={1},ignore-error=true', inputs.cache-mode, inputs.cache-scope) || '' }}"; do
  grep -qxF "$line" <<< "$build_block" \
    || fail "Build step does not forward: $line"
done

# The report step runs always() and receives every cache
# input cache-report.sh reads, so its line labels the build
# that ran, cold tag builds included.
report_block=$(step_lines '    - name: Cache result')
[ -n "$report_block" ] || fail "missing Cache result step"
# shellcheck disable=SC2016
for line in \
    '      if: ${{ always() }}' \
    '        CACHE_SCOPE: ${{ inputs.cache-scope }}' \
    '        CACHE_MODE: ${{ inputs.cache-mode }}' \
    '        CACHE_WRITE: ${{ inputs.cache-write }}' \
    '        CACHE_RESTORE: ${{ inputs.cache-restore }}' \
    '        CACHE_SAVE_IF_MAIN: ${{ inputs.cache-save-if-main }}' \
    '        BUILD_OUTCOME: ${{ steps.build.outcome }}' \
    '        REF: ${{ github.ref }}' \
    '        ACTION_PATH: ${{ github.action_path }}' \
    '        bash "$action_path/cache-report.sh"'; do
  grep -qxF "$line" <<< "$report_block" \
    || fail "Cache result step does not wire: $line"
done

# The cache report names scope, restore, and export policy
# per ref in the log and the step summary.
CACHE_SCOPE=tool BUILD_OUTCOME=success REF=refs/heads/main \
  GITHUB_STEP_SUMMARY="$tmp/summary.md" \
  bash "$here/cache-report.sh" >"$tmp/log" 2>&1 || fail "report main"
grep -qx 'cache docker scope=tool mode=max restore=cache-from save=export-main outcome=success ref=refs/heads/main' \
  "$tmp/log" || fail "report main line"
grep -qx -- '- cache docker scope=tool mode=max restore=cache-from save=export-main outcome=success ref=refs/heads/main' \
  "$tmp/summary.md" || fail "report main summary"
CACHE_SCOPE=tool BUILD_OUTCOME=success REF=refs/pull/7/merge \
  bash "$here/cache-report.sh" >"$tmp/log" 2>&1 || fail "report pull"
grep -q 'save=restore-only outcome=success ref=refs/pull/7/merge' \
  "$tmp/log" || fail "report pull line"
CACHE_SCOPE=tool CACHE_SAVE_IF_MAIN=false BUILD_OUTCOME=failure \
  REF=refs/pull/7/merge bash "$here/cache-report.sh" >"$tmp/log" 2>&1 \
  || fail "report export-always"
grep -q 'save=export-always outcome=failure' "$tmp/log" \
  || fail "report export-always line"
# Restore off on a tag ref neither reads nor exports: the
# report names both, never restore-only for a cold build.
CACHE_SCOPE=tool CACHE_RESTORE=false BUILD_OUTCOME=success \
  REF=refs/tags/v1.0.0 bash "$here/cache-report.sh" >"$tmp/log" 2>&1 \
  || fail "report tag cold"
grep -qx 'cache docker scope=tool mode=max restore=none save=none outcome=success ref=refs/tags/v1.0.0' \
  "$tmp/log" || fail "report tag cold line"
# Restore off on main still exports the cold build.
CACHE_SCOPE=tool CACHE_RESTORE=false BUILD_OUTCOME=success \
  REF=refs/heads/main bash "$here/cache-report.sh" >"$tmp/log" 2>&1 \
  || fail "report main cold"
grep -q 'restore=none save=export-main outcome=success' \
  "$tmp/log" || fail "report main cold line"
# Write off with restore off is no cache traffic at all.
CACHE_SCOPE=tool CACHE_RESTORE=false CACHE_WRITE=false \
  BUILD_OUTCOME=success REF=refs/heads/main \
  bash "$here/cache-report.sh" >"$tmp/log" 2>&1 \
  || fail "report no cache"
grep -q 'restore=none save=none outcome=success' \
  "$tmp/log" || fail "report no cache line"
for bad in 'CACHE_RESTORE=yes' 'CACHE_WRITE=yes' \
    'CACHE_MODE=full' 'CACHE_SCOPE=bad/scope' \
    'CACHE_SAVE_IF_MAIN=yes'; do
  if env "$bad" bash "$here/cache-report.sh" >/dev/null 2>&1; then
    fail "report accepted: $bad"
  fi
done
# An explicitly empty report input fails like an invalid one:
# the report step runs always(), so masking empty as the
# default labels a failed validation as a restore.
for var in CACHE_SCOPE CACHE_MODE CACHE_WRITE CACHE_RESTORE \
    CACHE_SAVE_IF_MAIN; do
  if env "$var=" bash "$here/cache-report.sh" >/dev/null 2>&1; then
    fail "report accepted an empty $var"
  fi
done
if [ -n "$ambient_summary" ] && [ -f "$ambient_summary" ]; then
  test "$(wc -c < "$ambient_summary")" = "$ambient_size" \
    || fail "simulated cache report wrote to the ambient summary"
fi

# The outputs name the build step values, and the buildx
# setup step is present with a complete pin: without it the
# build can pass on the runner buildx while the layer cache
# silently does not restore or export.
# shellcheck disable=SC2016
for line in \
    '    value: ${{ steps.build.outputs.digest }}' \
    '    value: ${{ steps.build.outputs.imageid }}'; do
  grep -qxF "$line" "$action" || fail "action does not wire: $line"
done
buildx_block=$(step_lines '    - name: Set up buildx')
[ -n "$buildx_block" ] || fail "missing Set up buildx step"
grep -qE '^      uses: docker/setup-buildx-action@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' \
  <<< "$buildx_block" || fail "setup-buildx pin is not complete"
grep -qE '^      uses: docker/build-push-action@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' \
  <<< "$build_block" || fail "build-push pin is not complete"

echo "docker-build tests passed"
