#!/usr/bin/env bash
# This repository's own workflows carry no false condition,
# and continue-on-error only where enumerated: the
# macos-tests job, the designed-failure fixture steps, the
# gate infra-leg checks steps, and the verdict steps whose
# outcomes the verdict assertion reads. Every other workflow
# carries none. Run from two jobs (test and
# gate-infra-verdict) so a false condition disabling either
# job is caught by the other.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here"
python3 yaml-guards/check.py no-false-if \
  '.github/workflows/*.yml' '.github/workflows/*.yaml'
# The ci workflow runs on every pull request and main push:
# a paths filter or an added trigger disables or reroutes
# the guard jobs themselves.
test "$(python3 yaml-guards/check.py trigger-config \
  .github/workflows/ci.yml)" \
  = "pull_request=;push={branches=[main]}"
test "$(python3 yaml-guards/check.py trigger-config \
  .github/workflows/cache-audit.yml)" \
  = "schedule=[{cron=17 4 * * 3}];workflow_dispatch="
python3 yaml-guards/check.py no-trigger-paths \
  '.github/workflows/*.yml' '.github/workflows/*.yaml'
python3 yaml-guards/check.py coe .github/workflows/ci.yml \
  --allow-job macos-tests \
    --allow-step fixtures:flagged \
    --allow-step fixtures:comment-length-flagged \
    --allow-step fixtures:typos-isolated \
    --allow-step fixtures:lockfile-base \
    --allow-step fixtures:read-rust-version-invalid \
    --allow-step fixtures:freshness-check \
    --allow-step fixtures:freshness-deny-args \
    --allow-step fixtures:codeql-combo \
    --allow-step fixtures:codeql-manual \
    --allow-step fixtures:dependency-review-severity \
    --allow-step fixtures:assets-drift-mode \
    --allow-step fixtures:assets-drift-overlap \
    --allow-step fixtures:debug-rerun-repository \
    --allow-step fixtures:toolchain-pin-ref \
    --allow-step fixtures:toolchain-pin-flow \
    --allow-step fixtures:codeql-whitespace \
    --allow-step fixtures:codeql-noop \
    --allow-step fixtures:rust-deny-manifest \
    --allow-step fixtures:rust-checks-toolchain \
    --allow-step fixtures:rust-checks-cache \
    --allow-step fixtures:setup-rust-linker \
    --allow-step fixtures:setup-rust-cache \
    --allow-step fixtures:rust-checks-runner \
    --allow-step fixtures:setup-rust-sccache-stack \
    --allow-step fixtures:cache-audit-budget \
    --allow-step fixtures:lint-checks \
    --allow-step fixtures:gate-failure \
    --allow-step fixtures:docker-push-tags \
    --allow-step fixtures:paths-filter-base \
    --allow-step fixtures:paths-filter-option-base \
    --allow-step fixtures:docker-empty-push \
    --allow-step fixtures:docker-load-push \
    --allow-step fixtures:docker-empty-cache-restore \
    --allow-step fixtures:mutants-shard-cap \
    --allow-step gate-infra-failure-leg:fixture-failure-checks \
    --allow-step gate-infra-timeout-leg:fixture-timeout-checks \
    --allow-step gate-infra-verdict:failure-verdict \
    --allow-step gate-infra-verdict:timeout-verdict \
    --allow-step gate-infra-verdict:macos-verdict
# Conditions and dependencies are enumerated too: a guard
# job conditional on the event, or needing the
# continue-on-error leg, skips exactly where it is needed.
python3 yaml-guards/check.py if-exact .github/workflows/ci.yml \
  'job:gate-infra-verdict=always()' \
  'step:macos-tests:outcome=always()' \
  'step:gate-infra-failure-leg:outcome=always()' \
  'step:gate-infra-timeout-leg:outcome=always()'
python3 yaml-guards/check.py needs-exact .github/workflows/ci.yml \
  'gate-infra-verdict=gate-infra-failure-leg,gate-infra-timeout-leg,macos-tests'
# The image-refresh reusable workflow builds and publishes
# only on a rebuild verdict from its check job.
python3 yaml-guards/check.py if-exact \
  .github/workflows/image-refresh.yml \
  "job:build=needs.check.outputs.rebuild == 'true'" \
  "job:manifest=needs.check.outputs.rebuild == 'true'"
python3 yaml-guards/check.py needs-exact \
  .github/workflows/image-refresh.yml \
  'build=check' 'manifest=build,check'
python3 yaml-guards/check.py coe .github/workflows/image-refresh.yml
# The maintenance reusable workflow jobs are independent:
# no needs between them, and the only conditions are the
# enable inputs and the optional-input step gates.
python3 yaml-guards/check.py if-exact \
  .github/workflows/maintenance.yml \
  'job:freshness=inputs.enable-freshness' \
  "step:freshness:toolchain=inputs.rust-version-manifest != ''" \
  "step:freshness:extra=inputs.freshness-extra-command != ''" \
  'job:lockfile-refresh=inputs.enable-lockfile-refresh' \
  "step:lockfile-refresh:toolchain=inputs.rust-version-manifest != '' && inputs.lockfile-rust-toolchain == ''" \
  'job:toolchain-pin=inputs.enable-toolchain-pin' \
  "job:pin-bump=inputs.enable-pin-bump && toJSON(fromJSON(inputs.pins)) != '[]'" \
  "job:command-bump=inputs.enable-command-bump && inputs.bump-command != ''"
python3 yaml-guards/check.py needs-exact \
  .github/workflows/maintenance.yml
# The empty pins guard compares the normalized JSON value,
# so the '[ ]' spelling skips the pin-bump job like '[]'
# does. The ci maintenance-empty-pins job enables pin-bump
# with that spelling, so an exact-string compare reaches
# empty matrix expansion and fails the run; the exact
# condition above pins the normalized form here.
python3 yaml-guards/check.py coe .github/workflows/maintenance.yml
# The enable inputs default true and the automation token
# secret is required: the ci maintenance job sets
# enable-toolchain-pin true explicitly and disables the
# other jobs, so a flipped default vacates that self-test
# to all-skipped green or drops the token requirement the
# template documents.
for input in enable-freshness enable-lockfile-refresh \
    enable-toolchain-pin enable-pin-bump enable-command-bump; do
  python3 yaml-guards/check.py input \
    .github/workflows/maintenance.yml "$input" \
    required=false default=true
done
python3 yaml-guards/check.py secret \
  .github/workflows/maintenance.yml automation-token \
  required=true
# Write-job concurrency groups key by automation branch,
# command-bump by caller workflow, each queueing behind a
# pending run instead of replacing it; this repository's
# pin-bump job and cache-audit workflow queue the same way.
# The shared checkout exclude is anchored at the calling
# checkout root in every job: an unanchored pattern hides a
# nested .shared-ci-actions directory from the dirty guards.
# shellcheck disable=SC2016
python3 yaml-guards/check.py concurrency \
  .github/workflows/maintenance.yml lockfile-refresh \
  'maintenance-branch-lockfile-refresh'
# shellcheck disable=SC2016
python3 yaml-guards/check.py concurrency \
  .github/workflows/maintenance.yml pin-bump \
  'maintenance-branch-${{ matrix.branch }}'
# shellcheck disable=SC2016
python3 yaml-guards/check.py concurrency \
  .github/workflows/maintenance.yml command-bump \
  '${{ github.workflow }}-command-bump'
# shellcheck disable=SC2016
python3 yaml-guards/check.py concurrency \
  .github/workflows/pin-bump.yml bump \
  'maintenance-branch-${{ matrix.branch }}'
# shellcheck disable=SC2016
python3 yaml-guards/check.py concurrency \
  .github/workflows/cache-audit.yml \
  '${{ github.workflow }}-${{ github.ref }}'
test "$(grep -cF "printf '%s\\n' '/.shared-ci-actions/'" \
  .github/workflows/maintenance.yml)" = 5
for workflow in .github/workflows/*.yml .github/workflows/*.yaml; do
  [ -e "$workflow" ] || continue
  [ "$workflow" = .github/workflows/ci.yml ] && continue
  [ "$workflow" = .github/workflows/image-refresh.yml ] && continue
  [ "$workflow" = .github/workflows/maintenance.yml ] && continue
  python3 yaml-guards/check.py coe "$workflow"
  python3 yaml-guards/check.py if-exact "$workflow"
  python3 yaml-guards/check.py needs-exact "$workflow"
done
