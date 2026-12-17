#!/usr/bin/env bash
#
# Tests for images/base-monitoring/update-forks-go.sh. Fully offline: only the
# melange-recipe editing is exercised, against copies of the real
# base-monitoring recipes, so a recipe format change the script would no longer
# pin fails here instead of mid-run after the forks were already pushed.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# shellcheck source=images/base-monitoring/update-forks-go.sh
source "${REPO_ROOT}/images/base-monitoring/update-forks-go.sh"

checks=0
fails=0
assert_eq() {
  checks=$((checks + 1))
  if [ "$2" != "$3" ]; then
    echo "  FAIL $1: want '$2', got '$3'" >&2
    fails=$((fails + 1))
  fi
}
fail() { checks=$((checks + 1)); fails=$((fails + 1)); echo "  FAIL $1" >&2; }

CI_DIR="${TMP}"
mkdir -p "${TMP}/${BASE_MONITORING_DIR}"
cp "${REPO_ROOT}/${PROMETHEUS_MELANGE}" "${REPO_ROOT}/${CORTEX_MELANGE}" "${TMP}/${BASE_MONITORING_DIR}/"

# --- the pinned tags follow the scheme the fork branch is derived from ---
for recipe in "${PROMETHEUS_MELANGE}" "${CORTEX_MELANGE}"; do
  tag="$(read_melange "${recipe}" tag)"
  ( branch_of_tag "${tag}" >/dev/null 2>&1 ) || fail "${recipe}: pinned tag '${tag}' is not <branch>-YYYY.MM.DD-<sha>"
done
assert_eq "branch_of_tag" "cdk-3.8" "$(branch_of_tag cdk-3.8-2026.12.16-0123456789)"
( branch_of_tag cdk-3.8 >/dev/null 2>&1 ) && fail "branch_of_tag must reject a tag without date/sha suffix"

# --- pin_melange rewrites tag, expected-commit and the Go build package ---
GO_MINOR="9.99"
new_sha="0123456789abcdef0123456789abcdef01234567"
for recipe in "${PROMETHEUS_MELANGE}" "${CORTEX_MELANGE}"; do
  new_tag="cdk-test-2099.01.01-0123456789"
  ( pin_melange "${recipe}" "${new_tag}" "${new_sha}" 2>/dev/null ) || { fail "pin_melange ${recipe}"; continue; }
  assert_eq "${recipe} tag" "${new_tag}" "$(read_melange "${recipe}" tag)"
  assert_eq "${recipe} expected-commit" "${new_sha}" "$(read_melange "${recipe}" expected-commit)"
  grep -Eq '^[[:space:]]+- go-9\.99$' "${TMP}/${recipe}" || fail "${recipe}: Go build package not bumped to go-9.99"
done

# --- a recipe it can no longer pin fails loudly ---
sed -i -E '/^[[:space:]]+- go-[0-9]+\.[0-9]+$/d' "${TMP}/${CORTEX_MELANGE}"
( pin_melange "${CORTEX_MELANGE}" "cdk-test-2099.01.02-0123456789" "${new_sha}" >/dev/null 2>&1 ) \
  && fail "pin_melange must fail when the recipe has no go-X.Y package"

# --- --no-pr edits the script's own checkout, the PR mode a fresh clone ---
assert_eq "--no-pr CI_DIR" "${REPO_ROOT}" "$(unset CONTAINER_IMAGES_DIR; parse_args 1.2.3 --no-pr; echo "${CI_DIR}")"
assert_eq "PR mode CI_DIR" "/w/container-images" "$(unset CONTAINER_IMAGES_DIR; WORK_DIR=/w parse_args 1.2.3; echo "${CI_DIR}")"

# --- --no-pr leaves only the recipe edits, uncommitted and unstaged ---
CI_DIR="${TMP}/checkout"
mkdir -p "${CI_DIR}/${BASE_MONITORING_DIR}"
cp "${REPO_ROOT}/${PROMETHEUS_MELANGE}" "${REPO_ROOT}/${CORTEX_MELANGE}" "${CI_DIR}/${BASE_MONITORING_DIR}/"
git -C "${CI_DIR}" init --quiet
git -C "${CI_DIR}" add .
git -C "${CI_DIR}" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false commit --quiet -m init
touch "${CI_DIR}/unrelated"
head_before="$(git -C "${CI_DIR}" rev-parse HEAD)"
(
  OPEN_PR=false DRY_RUN=false GO_VERSION=9.99.0 GO_MINOR=9.99
  PROM_TAG="cdk-p-2099.01.01-0123456789" PROM_SHA="${new_sha}"
  CORTEX_TAG="cdk-c-2099.01.01-0123456789" CORTEX_SHA="${new_sha}"
  step_base_monitoring >/dev/null 2>&1
) || fail "step_base_monitoring --no-pr"
assert_eq "--no-pr HEAD" "${head_before}" "$(git -C "${CI_DIR}" rev-parse HEAD)"
assert_eq "--no-pr index" "" "$(git -C "${CI_DIR}" diff --cached --name-only)"
assert_eq "--no-pr changes" "${CORTEX_MELANGE} ${PROMETHEUS_MELANGE}" "$(git -C "${CI_DIR}" diff --name-only | sort | xargs)"
assert_eq "--no-pr prometheus tag" "cdk-p-2099.01.01-0123456789" "$(read_melange "${PROMETHEUS_MELANGE}" tag)"

if [ "${fails}" -gt 0 ]; then
  echo "update-forks-go: ${fails}/${checks} failed" >&2
  exit 1
fi
echo "update-forks-go: ${checks} checks passed"
