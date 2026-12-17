#!/usr/bin/env bash
#
# update-forks-go.sh
#
# Automate the "Updating the Prometheus & Cortex forks" procedure documented in
# images/base-monitoring/README.md for the Conduktor forks shipped in the
# base-monitoring image. Also run by the update-monitoring-forks-go workflow.
#
# What it DOES:
#   - commit & push the Go bump (and optional dependency bumps) to the
#     Prometheus/Cortex fork branches
#   - create & push an immutable CalVer tag (<branch>-YYYY.MM.DD-<sha>) on each
#     fork commit so base-monitoring pins a reproducible ref (not a moving
#     branch tip)
#   - open (or update) a PR on conduktor/container-images bumping the
#     git-checkout `tag` / `expected-commit` (and the Wolfi `go-X.Y` build
#     package) in images/base-monitoring/melange-{prometheus,cortex}.yaml.
#     That PR's CI builds the image and posts the Trivy/Grype CVE report.
#     With --no-pr, those recipe edits are instead left uncommitted in the
#     checkout this script runs from, for the caller to commit and push.
#
# The fork repos and branches are read from the melange recipes on
# container-images `main`: the branch is the pinned tag minus its
# -YYYY.MM.DD-<sha> suffix. To move a fork to a new branch, override
# PROMETHEUS_BRANCH / CORTEX_BRANCH.
#
# Requirements / assumptions:
#   - git is ALREADY configured with push access to conduktor/prometheus,
#     conduktor/cortex and conduktor/container-images (credential helper / SSH /
#     token) and a commit identity (user.name / user.email). The script only
#     runs plain git against `origin`; it never manages credentials. Set
#     SIGN_COMMIT=true to GPG-sign commits AND tags (a signing key must be
#     configured).
#   - gh is authenticated (GH_TOKEN) with pull-request access to
#     conduktor/container-images.
#   - go, git, gh, sed, perl available on PATH
#
# The script is idempotent and self-detecting: it always starts each repo from
# the remote branch state, re-applies the deterministic edits and only
# commits/pushes when there is an actual diff. An existing container-images PR
# for the same Go version is updated rather than duplicated. Re-running after a
# failed step is safe; no need to tell it which step to resume.
#
# Usage:
#   images/base-monitoring/update-forks-go.sh <go_version>
#   images/base-monitoring/update-forks-go.sh <go_version> --dry-run
#   images/base-monitoring/update-forks-go.sh <go_version> --no-pr
#   GO_VERSION=1.26.4 images/base-monitoring/update-forks-go.sh
#
# Common env overrides:
#   DRY_RUN=true                         preview only: apply edits + show diffs,
#                                        never commit/push/open a PR
#   OPEN_PR=false                        same as --no-pr: still push and tag the forks, but
#                                        only edit the recipes of this checkout (no commit/PR)
#   WORK_DIR=/path                       where repos are cloned (default /tmp/monitoring-forks-update-go-<version>)
#   PROMETHEUS_DIR / CORTEX_DIR / CONTAINER_IMAGES_DIR
#                                        reuse an existing local checkout instead of cloning
#                                        (CONTAINER_IMAGES_DIR is reset to origin/main unless --no-pr)
#   PROMETHEUS_BRANCH / CORTEX_BRANCH    fork branch to work on (default: derived from the pinned tag)
#   CHECK_GO_VERSION=true|false          verify the Go version exists on go.dev/dl first (default true)
#   SIGN_COMMIT=true|false               GPG-sign the commits and tags (default false)
#   GO_DEPS="mod@ver mod@ver"            extra Go dependency bumps (CVE fixes) for BOTH forks;
#                                        a module is bumped only if the fork already depends on it
#   PROMETHEUS_GO_DEPS / CORTEX_GO_DEPS  per-fork dependency bumps (merged with GO_DEPS)
#
set -euo pipefail

###############################################################################
# Logging helpers
###############################################################################
log()  { printf '\033[1;34m[update-forks]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[update-forks][WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[update-forks][ERROR]\033[0m %s\n' "$*" >&2; exit 1; }
group(){ printf '\n\033[1;36m=== %s ===\033[0m\n' "$*" >&2; }

# Portable in-place sed: BSD sed (macOS) requires an explicit empty backup
# suffix argument to -i; GNU sed (Linux/CI) accepts it but also works without.
# Usage: sed_i <expression> <file>
sed_i() { sed -i '' -E "$1" "$2" 2>/dev/null || sed -i -E "$1" "$2"; }

# Collapsible log section: GitHub Actions ::group::/::endgroup:: when running in
# CI, otherwise a plain heading. Wrap verbose command output (builds, go mod).
gh_group_begin() {
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then printf '::group::%s\n' "$*"; else group "$*"; fi
}
gh_group_end() {
  [ "${GITHUB_ACTIONS:-}" = "true" ] && printf '::endgroup::\n' || true
}

CONTAINER_IMAGES_REPO="https://github.com/conduktor/container-images"
CONTAINER_IMAGES_BRANCH="main"
BASE_MONITORING_DIR="images/base-monitoring"
PROMETHEUS_MELANGE="${BASE_MONITORING_DIR}/melange-prometheus.yaml"
CORTEX_MELANGE="${BASE_MONITORING_DIR}/melange-cortex.yaml"

CHECK_GO_VERSION="${CHECK_GO_VERSION:-true}"
SIGN_COMMIT="${SIGN_COMMIT:-false}"
DRY_RUN="${DRY_RUN:-false}"
OPEN_PR="${OPEN_PR:-true}"
SCRIPT_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

###############################################################################
# Argument parsing
###############################################################################
# A function rather than top-level code so the tests can source this script.
parse_args() {
  local positional=() arg
  for arg in "$@"; do
    case "$arg" in
      --dry-run) DRY_RUN=true ;;
      --no-pr)   OPEN_PR=false ;;
      -h|--help) awk 'NR>1 { if (/^#/) print; else exit }' "$0"; exit 0 ;;
      --*)       die "Unknown flag: $arg" ;;
      *)         positional+=("$arg") ;;
    esac
  done

  GO_VERSION="${positional[0]:-${GO_VERSION:-}}"
  [ -n "$GO_VERSION" ] || die "Go version is required (pass as first arg or GO_VERSION env)"
  # Require a full X.Y.Z release: it is written verbatim into go.mod and the cortex
  # build-image FROM golang:<version>, which both expect a complete patch version.
  [[ "$GO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid Go version '$GO_VERSION' (expected a full X.Y.Z release, e.g. 1.26.4)"
  GO_MINOR="${GO_VERSION%.*}"
  PR_BRANCH="chore/base-monitoring-forks-go-${GO_VERSION}"

  WORK_DIR="${WORK_DIR:-/tmp/monitoring-forks-update-go-${GO_VERSION}}"
  PROM_DIR="${PROMETHEUS_DIR:-${WORK_DIR}/prometheus}"
  CORTEX_DIR="${CORTEX_DIR:-${WORK_DIR}/cortex}"
  if [ "$OPEN_PR" = true ]; then
    CI_DIR="${CONTAINER_IMAGES_DIR:-${WORK_DIR}/container-images}"
  else
    CI_DIR="${CONTAINER_IMAGES_DIR:-${SCRIPT_REPO_ROOT}}"
  fi
}

# Optional Go dependency bumps (e.g. to fix CVEs), applied via `go get` before
# `go mod tidy`. Space/comma separated list of <module>@<version>. Pin exact
# versions (not @latest) to keep the run idempotent. A module is only bumped in
# a fork that already depends on it, so a generic list can be passed to both.
#   GO_DEPS            : applied to BOTH forks
#   PROMETHEUS_GO_DEPS : applied to the prometheus fork only
#   CORTEX_GO_DEPS     : applied to the cortex fork only
GO_DEPS="${GO_DEPS:-}"
PROMETHEUS_GO_DEPS="${PROMETHEUS_GO_DEPS:-}"
CORTEX_GO_DEPS="${CORTEX_GO_DEPS:-}"

# Read from the melange recipes by read_pins (repo + currently pinned tag/commit).
PROMETHEUS_REPO=""
CORTEX_REPO=""
OLD_PROM_TAG=""
OLD_CORTEX_TAG=""

# Values computed during the run, surfaced in the summary / GITHUB_OUTPUT.
PROM_SHA=""
CORTEX_SHA=""
PROM_TAG=""          # immutable CalVer tag created on the prometheus fork commit
CORTEX_TAG=""        # immutable CalVer tag created on the cortex fork commit
PR_URL=""

###############################################################################
# Prerequisites & git auth (token injected per-command, never stored)
###############################################################################
require_tools() {
  local missing=() t
  for t in git go gh sed perl; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  [ ${#missing[@]} -eq 0 ] || die "Missing required tools: ${missing[*]}"
}

# Fail fast on a mistyped Go version: confirm the release exists on go.dev/dl
# (the source tarball is published for every real release) before touching any
# fork. A network problem only warns; a genuine 404 aborts the whole run.
validate_go_version() {
  [ "$CHECK_GO_VERSION" = true ] || { log "CHECK_GO_VERSION=false — skipping Go version existence check"; return 0; }
  local v="$1" url="https://go.dev/dl/go${1}.src.tar.gz" code=""
  group "Validating Go ${v} exists"
  if command -v curl >/dev/null 2>&1; then
    code="$(curl -sSL --max-time 20 -o /dev/null -w '%{http_code}' --head "$url" 2>/dev/null || echo 000)"
  elif command -v wget >/dev/null 2>&1; then
    code="$(wget -S --spider --timeout=20 "$url" 2>&1 | sed -n -E 's#^[[:space:]]*HTTP/[0-9.]+ ([0-9]{3}).*#\1#p' | sed -n '$p')"
    [ -n "$code" ] || code=000
  else
    warn "Neither curl nor wget available — skipping Go version existence check"
    return 0
  fi
  case "$code" in
    200)     log "Go ${v} found on go.dev/dl" ;;
    404)     die "Go version '${v}' does not exist on go.dev/dl (typo?). See https://go.dev/dl/ for available releases." ;;
    000|"")  warn "Could not reach go.dev to validate Go ${v} (network?) — continuing" ;;
    *)       warn "Unexpected HTTP ${code} while validating Go ${v} — continuing" ;;
  esac
}

# Bring a fork checkout to a clean copy of origin/<ref> (clone if needed). This
# is what makes the script idempotent: edits are always reapplied from the
# pristine remote state. Git access (credentials) is assumed to be configured by
# the environment — the script only uses the plain remote URL / `origin`.
prepare_repo() {
  local dir="$1" repo="$2" ref="$3"
  if [ ! -d "$dir/.git" ]; then
    log "Cloning $repo ($ref) into $dir"
    mkdir -p "$(dirname "$dir")"
    git clone --quiet --branch "$ref" "$repo" "$dir"
  else
    log "Refreshing existing checkout $dir (origin/$ref)"
  fi
  git -C "$dir" fetch --quiet origin "$ref"
  git -C "$dir" checkout --quiet -B "$ref" FETCH_HEAD
  git -C "$dir" reset --hard --quiet FETCH_HEAD
}

# Stage the working tree of <dir>, print the diff and — when there is an actual
# change versus origin/<ref> — commit & push it (unless DRY_RUN). Because <dir>
# is always reset to origin/<ref> beforehand, "no diff" reliably means the change
# is already present on the remote (idempotent replay).
sync_branch() {
  local dir="$1" ref="$2" msg="$3"
  git -C "$dir" add -A
  if git -C "$dir" diff --cached --quiet; then
    log "No changes in $dir — branch $ref already up to date"
    return 0
  fi

  group "Pending changes for $dir ($ref)"
  git -C "$dir" --no-pager diff --cached --stat >&2
  git -C "$dir" --no-pager diff --cached >&2

  if [ "$DRY_RUN" = true ]; then
    warn "DRY_RUN — not committing or pushing to ${ref}"
    return 0
  fi

  if [ "$SIGN_COMMIT" = true ]; then
    log "Committing (signed) & pushing changes to ${ref}"
    git -C "$dir" commit -S --quiet -m "$msg"
  else
    log "Committing & pushing changes to ${ref}"
    git -C "$dir" commit --quiet -m "$msg"
  fi
  git -C "$dir" push origin "HEAD:refs/heads/${ref}"
}

# Create (and push) an immutable CalVer tag on the current HEAD of <dir> and
# report it via the named output variable (5th arg). The tag name is
#   <branch>-<YYYY.MM.DD>-<short-sha>
# derived from the HEAD commit's own committer date and 10-char short sha. Both
# inputs are properties of the commit, so the same commit ALWAYS maps to the
# same tag — re-running on another day does not mint a new tag, and an unchanged
# fork resolves to its existing tag (idempotent replay). The short-sha suffix
# matches the cortex build-image tag convention and avoids collisions for two
# commits on the same day. Annotated, GPG-signed when SIGN_COMMIT=true (the CI
# bot has tag signing enabled). Existing remote tags are reused, not recreated.
tag_release() {
  local dir="$1" repo="$2" branch="$3" __tag_var="$4"
  local sha short date tag
  sha="$(git -C "$dir" rev-parse HEAD)"
  short="$(git -C "$dir" rev-parse --short=10 HEAD)"
  date="$(git -C "$dir" show -s --format=%cd --date=format:'%Y.%m.%d' "$sha")"
  tag="${branch}-${date}-${short}"
  printf -v "$__tag_var" '%s' "$tag"

  # Already on the remote (pushed by a previous run): reuse — keeps replays
  # immutable and avoids re-signing/re-pushing.
  if [ -n "$(git -C "$dir" ls-remote --tags origin "refs/tags/${tag}")" ]; then
    log "Tag ${tag} already present on ${repo} — reusing"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    warn "DRY_RUN — would create & push tag ${tag} on ${sha:0:10}"
    return 0
  fi

  log "Creating & pushing tag ${tag} on ${sha:0:10}"
  # -f only affects the LOCAL tag (e.g. a leftover from a previous run whose push
  # failed); the tag name is commit-derived so a same-name local tag is the same
  # commit. Pushing never overwrites a differing remote tag (no --force on push).
  if [ "$SIGN_COMMIT" = true ]; then
    git -C "$dir" tag -s -f -m "monitoring base image ${tag}" "$tag" "$sha"
  else
    git -C "$dir" tag -a -f -m "monitoring base image ${tag}" "$tag" "$sha"
  fi
  git -C "$dir" push origin "refs/tags/${tag}"
}

# Normalise a space/comma separated dependency list into a clean, de-duplicated
# space-separated string.
normalize_deps() {
  local out=() d
  for d in $(printf '%s' "${1:-}" | tr ',' ' '); do [ -n "$d" ] && out+=("$d"); done
  echo "${out[*]:-}"
}

# From <deps>, keep only modules already in <dir>'s build list (direct or
# indirect), so a generic list can be passed to both forks and a module a fork
# doesn't use is skipped rather than newly introduced.
# IMPORTANT: run this on a PRISTINE checkout, before go.mod is edited. After the
# prometheus `replace` directive is rewritten the vendor/ tree is momentarily
# inconsistent and `go list -m` fails for every module (reporting them all as
# absent). Returns the filtered, space-separated list on stdout.
filter_present_deps() {
  local dir="$1" deps="$2" out=() d mod
  for d in $deps; do
    mod="${d%@*}"   # module path without the @version suffix
    if ( cd "$dir" && GOTOOLCHAIN=auto GOPRIVATE='github.com/conduktor/*' go list -m "$mod" >/dev/null 2>&1 ); then
      out+=("$d")
    else
      log "skip ${d} — ${mod} is not a dependency of $(basename "$dir")"
    fi
  done
  echo "${out[*]:-}"
}

# Apply `go get <module>@<version>` for each (already-present) dependency in
# <dir>. go mod tidy/vendor afterwards is the caller's responsibility.
# No GOPRIVATE here: with it set, `go get` of a nested module (e.g.
# go.opentelemetry.io/otel/sdk right after go.opentelemetry.io/otel) never
# queries the proxy and fails with "module ... found, but does not contain
# package". The deps are public third-party modules anyway.
apply_go_deps() {
  local dir="$1" deps="$2" d
  [ -n "$deps" ] || return 0
  group "Applying Go dependency updates in $dir"
  for d in $deps; do
    log "go get ${d}"
    ( cd "$dir" && GOTOOLCHAIN=auto GOFLAGS=-mod=mod go get "$d" )
  done
}

###############################################################################
# base-monitoring melange recipes (container-images)
###############################################################################
# Value of the first `<key>: <value>` line of a melange recipe (the git-checkout
# step is the only one carrying repository / tag / expected-commit).
read_melange() { sed -n -E "s/^[[:space:]]+$2:[[:space:]]+([^[:space:]]+).*/\1/p" "$CI_DIR/$1" | sed -n '1p'; }

# The fork branch a CalVer tag was cut from (see tag_release).
branch_of_tag() {
  local branch; branch="$(sed -E 's/-[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{10}$//' <<< "$1")"
  [ "$branch" != "$1" ] || die "Pinned tag '$1' does not follow <branch>-YYYY.MM.DD-<sha>; set PROMETHEUS_BRANCH / CORTEX_BRANCH explicitly"
  echo "$branch"
}

read_pins() {
  if [ "$OPEN_PR" = true ]; then
    group "Reading fork pins from ${CONTAINER_IMAGES_REPO} (${CONTAINER_IMAGES_BRANCH})"
    prepare_repo "$CI_DIR" "$CONTAINER_IMAGES_REPO" "$CONTAINER_IMAGES_BRANCH"
  else
    group "Reading fork pins from ${CI_DIR}"
  fi
  PROMETHEUS_REPO="$(read_melange "$PROMETHEUS_MELANGE" repository)"
  CORTEX_REPO="$(read_melange "$CORTEX_MELANGE" repository)"
  OLD_PROM_TAG="$(read_melange "$PROMETHEUS_MELANGE" tag)"
  OLD_CORTEX_TAG="$(read_melange "$CORTEX_MELANGE" tag)"
  PROMETHEUS_BRANCH="${PROMETHEUS_BRANCH:-$(branch_of_tag "$OLD_PROM_TAG")}"
  CORTEX_BRANCH="${CORTEX_BRANCH:-$(branch_of_tag "$OLD_CORTEX_TAG")}"
  log "Prometheus: ${PROMETHEUS_REPO} branch ${PROMETHEUS_BRANCH} (pinned ${OLD_PROM_TAG})"
  log "Cortex:     ${CORTEX_REPO} branch ${CORTEX_BRANCH} (pinned ${OLD_CORTEX_TAG})"
}

# Pin <tag>/<sha> in a melange recipe's git-checkout step and its Wolfi Go build
# package to the target minor (the recipes build with GOTOOLCHAIN=local), then
# check every substitution landed: a format change must fail, not silently no-op.
pin_melange() {
  local file="$CI_DIR/$1" tag="$2" sha="$3"
  sed_i "s#^([[:space:]]+tag:[[:space:]]+).*#\1${tag}#" "$file"
  sed_i "s#^([[:space:]]+expected-commit:[[:space:]]+).*#\1${sha}#" "$file"
  sed_i "s#^([[:space:]]+- go-)[0-9]+\.[0-9]+\$#\1${GO_MINOR}#" "$file"
  if [ "$(read_melange "$1" tag)" != "$tag" ] || [ "$(read_melange "$1" expected-commit)" != "$sha" ] \
    || ! grep -Eq "^[[:space:]]+- go-${GO_MINOR}\$" "$file"; then
    die "Failed to pin ${1} to ${tag} / ${sha} / go-${GO_MINOR}: the recipe format may have changed, update pin_melange"
  fi
}

###############################################################################
# STEP 1 — Prometheus fork
###############################################################################
step_prometheus() {
  group "STEP 1/3 — Update Prometheus fork ($PROMETHEUS_BRANCH) to Go ${GO_VERSION}"
  prepare_repo "$PROM_DIR" "$PROMETHEUS_REPO" "$PROMETHEUS_BRANCH"

  # Resolve which requested deps this fork actually has BEFORE editing go.mod.
  local deps; deps="$(filter_present_deps "$PROM_DIR" "$(normalize_deps "${GO_DEPS} ${PROMETHEUS_GO_DEPS}")")"

  log "Setting Go version in go.mod"
  sed_i "s#^go [0-9.]+.*#go ${GO_VERSION}#" "$PROM_DIR/go.mod"

  apply_go_deps "$PROM_DIR" "$deps"

  gh_group_begin "go mod tidy (prometheus)"
  ( cd "$PROM_DIR" && GOTOOLCHAIN=auto go mod tidy )
  gh_group_end

  local msg="build: update Go to ${GO_VERSION}"
  [ -n "$deps" ] && msg="${msg} and dependencies (${deps})"
  sync_branch "$PROM_DIR" "$PROMETHEUS_BRANCH" "$msg"
  PROM_SHA="$(git -C "$PROM_DIR" rev-parse HEAD)"

  tag_release "$PROM_DIR" "$PROMETHEUS_REPO" "$PROMETHEUS_BRANCH" PROM_TAG
  log "Prometheus fork is at ${PROM_SHA} (tag: ${PROM_TAG})"
}

###############################################################################
# STEP 2 — Cortex fork
###############################################################################
step_cortex() {
  group "STEP 2/3 — Update Cortex fork ($CORTEX_BRANCH) to Go ${GO_VERSION}"

  # 1. Checkout a pristine copy of the branch.
  prepare_repo "$CORTEX_DIR" "$CORTEX_REPO" "$CORTEX_BRANCH"

  # 2. List which requested CVE deps this fork actually has. This (and the
  #    prometheus pseudo-version lookup below) needs a clean, consistent module
  #    graph, so it must happen before any go.mod edit.
  local deps; deps="$(filter_present_deps "$CORTEX_DIR" "$(normalize_deps "${GO_DEPS} ${CORTEX_GO_DEPS}")")"

  # Resolve the prometheus fork commit and its go.mod pseudo-version up front,
  # while the module graph is still consistent. GOPROXY=direct avoids public-proxy
  # lag for the just-pushed commit; the conduktor forks are public (no token).
  local prom_pseudo
  prom_pseudo="$( cd "$CORTEX_DIR" && \
    GOTOOLCHAIN=auto GOFLAGS=-mod=mod GOPROXY=direct GONOSUMDB='github.com/conduktor/*' GOPRIVATE='github.com/conduktor/*' \
    go list -m -f '{{.Version}}' "github.com/conduktor/prometheus@${PROM_SHA}" )"
  [ -n "$prom_pseudo" ] || die "Failed to resolve prometheus pseudo-version"
  log "Cortex -> Go ${GO_VERSION}, prometheus ${PROM_SHA:0:10} (${prom_pseudo})"

  # 3. Bump the Go version in go.mod.
  sed_i "s#^go [0-9.]+.*#go ${GO_VERSION}#" "$CORTEX_DIR/go.mod"

  # 4. Bump the requested CVE dependencies (only the present ones from step 2).
  apply_go_deps "$CORTEX_DIR" "$deps"

  # 5. Point the prometheus dependency at the updated fork commit, then verify
  #    the substitution landed. The sed assumes the single-line
  #    `replace <orig> => github.com/conduktor/prometheus <version>` form; a
  #    future `replace ( ... )` block or spacing change would silently no-op.
  perl -i -pe "s#(replace\s+github\.com/prometheus/prometheus\s+=>\s+github\.com/conduktor/prometheus\s+)\S+#\${1}${prom_pseudo}#" "$CORTEX_DIR/go.mod"
  local current_replace
  current_replace="$(sed -n -E 's#^replace[[:space:]]+github.com/prometheus/prometheus[[:space:]]+=>[[:space:]]+github.com/conduktor/prometheus[[:space:]]+([^[:space:]]+).*#\1#p' "$CORTEX_DIR/go.mod" | sed -n '1p')"
  [ "$current_replace" = "$prom_pseudo" ] || die "Prometheus replace directive in cortex go.mod was not updated to ${prom_pseudo} (found '${current_replace:-none}'). The go.mod replace format may have changed — update the sed in step_cortex. See ${CORTEX_DIR}/go.mod"

  # 6. Reconcile the module graph and refresh the vendor tree.
  gh_group_begin "go mod tidy && go mod vendor (cortex)"
  ( cd "$CORTEX_DIR" && GOTOOLCHAIN=auto GOFLAGS=-mod=mod GOPRIVATE='github.com/conduktor/*' go mod tidy )
  ( cd "$CORTEX_DIR" && GOTOOLCHAIN=auto go mod vendor )
  gh_group_end

  # 7. Keep the fork's own build-image on the same Go version (see README to
  #    publish it).
  sed_i "s#^FROM golang:[0-9.]+-#FROM golang:${GO_VERSION}-#" "$CORTEX_DIR/build-image/Dockerfile"

  # 8. Commit & push the fork branch (only when something actually changed).
  local msg="build: update Go to ${GO_VERSION}, prometheus@${PROM_SHA:0:10}"
  [ -n "$deps" ] && msg="${msg} and dependencies (${deps})"
  sync_branch "$CORTEX_DIR" "$CORTEX_BRANCH" "$msg"
  CORTEX_SHA="$(git -C "$CORTEX_DIR" rev-parse HEAD)"

  tag_release "$CORTEX_DIR" "$CORTEX_REPO" "$CORTEX_BRANCH" CORTEX_TAG
  log "Cortex fork is at ${CORTEX_SHA} (tag: ${CORTEX_TAG})"
}

###############################################################################
# STEP 3 — container-images base-monitoring PR
###############################################################################
pr_body() {
  cat <<EOF
Bump the Conduktor Prometheus & Cortex forks shipped in \`base-monitoring\`.

- **Go version**: \`${GO_VERSION}\` (Wolfi build package \`go-${GO_MINOR}\`)
- **Dependency bumps (both)**: \`${GO_DEPS:-none}\`
- **Dependency bumps (prometheus)**: \`${PROMETHEUS_GO_DEPS:-none}\`
- **Dependency bumps (cortex)**: \`${CORTEX_GO_DEPS:-none}\`
- **Prometheus**: \`${OLD_PROM_TAG}\` -> \`${PROM_TAG}\` (${PROMETHEUS_REPO}/commit/${PROM_SHA})
- **Cortex**: \`${OLD_CORTEX_TAG}\` -> \`${CORTEX_TAG}\` (${CORTEX_REPO}/commit/${CORTEX_SHA})

Generated by [\`images/base-monitoring/update-forks-go.sh\`](${CONTAINER_IMAGES_REPO}/blob/main/images/base-monitoring/update-forks-go.sh).
EOF
}

step_base_monitoring() {
  group "STEP 3/3 — Pin forks in ${CI_DIR}/${BASE_MONITORING_DIR}"
  pin_melange "$PROMETHEUS_MELANGE" "$PROM_TAG" "$PROM_SHA"
  pin_melange "$CORTEX_MELANGE" "$CORTEX_TAG" "$CORTEX_SHA"

  # Only the recipes: with --no-pr, CI_DIR is the caller's own checkout.
  local recipes=("$PROMETHEUS_MELANGE" "$CORTEX_MELANGE")
  if git -C "$CI_DIR" diff --quiet -- "${recipes[@]}"; then
    log "base-monitoring already pins ${PROM_TAG} and ${CORTEX_TAG} — no PR needed"
    return 0
  fi
  group "Pending changes for container-images"
  git -C "$CI_DIR" --no-pager diff -- "${recipes[@]}" >&2

  if [ "$DRY_RUN" = true ]; then
    warn "DRY_RUN — not committing, pushing ${PR_BRANCH} or opening a PR"
    return 0
  fi
  if [ "$OPEN_PR" = false ]; then
    log "--no-pr — recipe changes left uncommitted in ${CI_DIR}"
    return 0
  fi

  local title="fix(base-monitoring): bump Prometheus & Cortex forks to Go ${GO_VERSION}"
  git -C "$CI_DIR" checkout --quiet -B "$PR_BRANCH"
  git -C "$CI_DIR" add -- "${recipes[@]}"
  if [ "$SIGN_COMMIT" = true ]; then
    git -C "$CI_DIR" commit -S --quiet -m "$title"
  else
    git -C "$CI_DIR" commit --quiet -m "$title"
  fi
  # The branch only ever holds this script's commit on top of main, so a replay
  # (e.g. with different GO_DEPS) safely replaces it and updates the open PR.
  git -C "$CI_DIR" push --force origin "HEAD:refs/heads/${PR_BRANCH}"

  PR_URL="$(cd "$CI_DIR" && gh pr list --head "$PR_BRANCH" --state open --json url --jq '.[0].url // empty')"
  if [ -n "$PR_URL" ]; then
    log "Updating existing PR ${PR_URL}"
    ( cd "$CI_DIR" && gh pr edit "$PR_URL" --title "$title" --body "$(pr_body)" >/dev/null )
  else
    PR_URL="$(cd "$CI_DIR" && gh pr create --base "$CONTAINER_IMAGES_BRANCH" --head "$PR_BRANCH" --title "$title" --body "$(pr_body)")"
    log "Opened PR ${PR_URL}"
  fi
}

###############################################################################
# Summary / outputs
###############################################################################
emit_outputs() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
      echo "go_version=${GO_VERSION}"
      echo "prometheus_sha=${PROM_SHA}"
      echo "cortex_sha=${CORTEX_SHA}"
      echo "prometheus_tag=${PROM_TAG}"
      echo "cortex_tag=${CORTEX_TAG}"
      echo "pr_url=${PR_URL}"
    } >> "$GITHUB_OUTPUT"
  fi
}

print_summary() {
  group "Summary$([ "$DRY_RUN" = true ] && echo ' (DRY RUN)')"
  cat >&2 <<EOF
  Dry run             : ${DRY_RUN}
  Go version          : ${GO_VERSION}
  Prometheus (${PROMETHEUS_BRANCH}) : ${OLD_PROM_TAG} -> ${PROM_TAG}
  Cortex (${CORTEX_BRANCH})         : ${OLD_CORTEX_TAG} -> ${CORTEX_TAG}
  container-images PR : ${PR_URL:-<none>}
EOF
}

###############################################################################
# Main
###############################################################################
main() {
  parse_args "$@"
  require_tools
  validate_go_version "$GO_VERSION"
  read_pins

  [ "$DRY_RUN" = true ] && log "[DRY RUN]"
  # Steps run in order and are individually self-detecting: each one skips its
  # push / tag / PR work when it is already done, so a replay is safe.
  step_prometheus
  step_cortex
  step_base_monitoring

  emit_outputs
  print_summary
  log "Done."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
