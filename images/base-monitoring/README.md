# base-monitoring

Base image for the Conduktor Console **monitoring** service: Conduktor's
Prometheus and Cortex builds plus a `supervisord` patched to tolerate
arbitrary UIDs. No JVM — monitoring is not a Java service.

- **Image:** `ghcr.io/conduktor/base-monitoring`
- **Source:** [`apko.yaml`](apko.yaml) + the three
  [`melange-*.yaml`](melange-prometheus.yaml) recipes next to it
- **Architectures:** `linux/amd64`, `linux/arm64` (single OCI index per tag)
- **Default user:** `root` (the downstream build needs chown/chmod on
  `/var/conduktor`; it switches to `USER 10001` in its final layer)
- **Size:** ~220 MB uncompressed, most of it the Prometheus web assets and
  the two Go binaries

If you need Java, use [`base-jre-25`](../base-jre-25/) instead.

## What's in it, and where

| Path | Package | Contents |
|------|---------|----------|
| `/opt/monitoring/prometheus/` | `prometheus-cdk` | `prometheus`, `promtool`, console templates and web assets |
| `/opt/monitoring/cortex/` | `cortex-cdk` | `cortex` plus `migrations/` (also exported as `MIGRATIONS_DIR`) |
| `/usr/bin/supervisord`, `/usr/bin/supervisorctl` | `supervisor-cdk` | supervisor, pre-patched (see below) |

Both `/opt/monitoring/prometheus` and `/opt/monitoring/cortex` are on `PATH`,
so the supervisor `conf.d` programs can invoke `prometheus` / `cortex` bare.

Alongside those: `bash` + the GNU userland, `curl`, `openssl`.
The full list, with a `# why` per line, is in [`apko.yaml`](apko.yaml).

## Why three melange packages instead of Wolfi packages

- **`prometheus-cdk` / `cortex-cdk`** — Console runs Conduktor forks
  ([conduktor/prometheus](https://github.com/conduktor/prometheus),
  [conduktor/cortex](https://github.com/conduktor/cortex)) whose changes are not
  upstream, and Cortex is not in Wolfi at all. Each recipe pins a fork tag *and*
  its `expected-commit`, so a moved tag fails the build instead of silently
  changing what ships.
- **`supervisor-cdk`** — supervisord calls `pwd.getpwuid(uid)` on the UID it is
  told to run as, which raises `KeyError` under OpenShift's arbitrary UIDs. The
  Ubuntu base `sed`'d the installed `site-packages` at image build time; apko has
  no `RUN` phase, so the same substitution is applied at *package* build time and
  the shipped `options.py` / `datatypes.py` are already patched. A build-time
  guardrail fails the package if the patch stops applying.

```sh
# the patch, from outside the container:
docker run --rm ghcr.io/conduktor/base-monitoring:latest bash -c \
  'grep -c "None, None, uid, 0" /usr/lib/python3*/site-packages/supervisor/options.py'
# and the behaviour it buys — a UID with no /etc/passwd entry:
docker run --rm --user 31337:31337 ghcr.io/conduktor/base-monitoring:latest \
  supervisord --version
```

## Pull

```sh
docker pull ghcr.io/conduktor/base-monitoring:latest
# or pin to an immutable tag in production:
docker pull ghcr.io/conduktor/base-monitoring:2026.08.05
docker pull ghcr.io/conduktor/base-monitoring:git-<short-sha>
```

Available tags: `latest`, `nightly` (both move), `YYYY.MM.DD`, `git-<sha>`
(both immutable). Full tagging model is in the [repo
README](../../README.md#pull).

## Verify signature + SBOM + provenance

Same recipe as every image in this repo — see
[Verify signature + SBOM + provenance](../../README.md#verify-signature--sbom--provenance)
in the top-level README. TL;DR:

```sh
IMAGE=ghcr.io/conduktor/base-monitoring:latest
cosign verify \
  --certificate-identity-regexp='^https://github\.com/conduktor/container-images/\.github/workflows/nightly\.yml@refs/heads/.+$' \
  --certificate-oidc-issuer='https://token.actions.githubusercontent.com' \
  "${IMAGE}"
```

## Use as a FROM base

```dockerfile
FROM ghcr.io/conduktor/base-monitoring:latest
COPY fs/03-monitoring /
COPY --chown=0:0 --chmod=0755 ./monitoring-helper /opt/conduktor/bin/
USER 10001
CMD ["/opt/conduktor/scripts/run.sh"]
```

The account is `conduktor` at **UID/GID 10001** — the repo-wide convention
([AGENTS.md](../../AGENTS.md#downstream-contracts)). The Ubuntu
monitoring base called it `conduktor-platform`; only the numeric IDs are
load-bearing (`USER 10001`, supervisord's `user=%(ENV_CDK_USER_UID)s`), so a
consumer that never resolves the account by name needs no change.

## Building it locally

```sh
make build IMAGE=base-monitoring   # host arch only
make scan  IMAGE=base-monitoring
```

That runs the three melange recipes first (from-source Go + npm builds, so
budget ~10 minutes cold, and expect the Prometheus source download to
dominate a cold cache), then apko. Building the foreign arch locally runs
those compiles under qemu — don't; the nightly builds each arch on a native
runner instead ([AGENTS.md](../../AGENTS.md#ci-shape)).

## Updating the Prometheus & Cortex forks

Mostly to bump Go and dependencies when fixing CVEs. The melange recipes are
the source of truth for which fork repo, branch and tag are in use: the branch
is the pinned tag minus its `-YYYY.MM.DD-<short-sha>` suffix.

### Automated

[`update-forks-go.sh`](update-forks-go.sh) bumps Go (and optionally Go
dependencies) on both forks, tags the new commits and opens (or updates) a PR
here pinning those tags in the recipes. That PR's CI builds the image and posts
the Trivy/Grype CVE report. It is idempotent, so safe to replay after a failed
step, and supports `--dry-run`; its header lists every option.

Run it from the
[`update-monitoring-forks-go`](../../.github/workflows/update-monitoring-forks-go.yml)
workflow (same inputs, conduktor-bot identity, signed commits and tags), or
locally with `git` able to push to the forks and to this repo, and `gh`
authenticated:

```sh
# clones the repos into /tmp/monitoring-forks-update-go-<version> by default
images/base-monitoring/update-forks-go.sh 1.26.4

# also bump Go dependencies to fix CVEs (pin exact versions; applied via `go get`)
GO_DEPS="golang.org/x/net@v0.40.0" images/base-monitoring/update-forks-go.sh 1.26.4

# push and tag the forks, but only pin them in this checkout's recipes, left
# uncommitted, instead of opening the PR (e.g. for an agent to commit and push)
images/base-monitoring/update-forks-go.sh 1.26.4 --no-pr
```

Use `GO_DEPS` for both forks, or `PROMETHEUS_GO_DEPS` / `CORTEX_GO_DEPS` to
target one. A module is only bumped in a fork that already depends on it, so a
generic list (e.g. `golang.org/x/crypto@v0.52.0`) is safe to pass to both.

### Manually

1. Prometheus fork
   - Clone [conduktor/prometheus](https://github.com/conduktor/prometheus) on the branch pinned by `melange-prometheus.yaml` (e.g. `cdk-3.8`).
   - Update `go.mod` for the Go version or dependencies, run `go mod tidy`, check it builds with `make build tarball`.
   - Commit and push on the same branch, then tag the new commit and push the tag:
     `git tag -a "cdk-3.8-$(git show -s --format=%cd --date=format:%Y.%m.%d)-$(git rev-parse --short=10 HEAD)" -m "monitoring base image release" && git push origin --tags`
2. Cortex fork
   - Clone [conduktor/cortex](https://github.com/conduktor/cortex) on the branch pinned by `melange-cortex.yaml` (e.g. `cdk-cortex-1.21-prom-3.8`).
   - Point the Prometheus dependency at the new fork commit: `go list -m -f '{{.Version}}' github.com/conduktor/prometheus@<sha>` gives the pseudo-version for the `replace github.com/prometheus/prometheus => github.com/conduktor/prometheus <version>` directive of `go.mod`.
   - Update the Go version in `go.mod` and `build-image/Dockerfile`, run `go mod tidy` and `go mod vendor`.
   - Commit, push and tag as for Prometheus (e.g. `cdk-cortex-1.21-prom-3.8-<date>-<short-sha>`).
3. Pin the new tags here
   - In `melange-prometheus.yaml` and `melange-cortex.yaml`, set the `git-checkout` `tag` / `expected-commit` to the new tags, and the `go-X.Y` build package to the new Go minor. The recipes build with `GOTOOLCHAIN=local`, so Wolfi's `go-X.Y` must be at least the Go version in the forks' `go.mod`.
   - Open a PR and check its CVE report; if CVEs remain, go back to step 1.

### Cortex build-image

The Cortex fork's own `make` builds inside a build-image
(`build-image/Dockerfile`). No image build uses it any more (melange builds
Cortex with Wolfi's Go), so it is no longer published automatically. To publish
one to Harbor if ever needed, from the Cortex fork checkout:

1. Create `Makefile.local` if it doesn't exist:
   ```makefile
   BUILD_IMAGE ?= harbor.cdkt.dev/conduktor/cortex/build-image
   IMAGE_PREFIX ?= harbor.cdkt.dev/conduktor/cortex/
   ```
2. `docker login harbor.cdkt.dev`, make sure a buildx `docker-container`
   builder and QEMU/binfmt for the foreign arch are available, then
   `make save-multiarch-build-image load-multiarch-build-image push-multiarch-build-image`.
   The image is tagged `latest` and `<branch>-<short-sha>` (from `./tools/image-tag`).

## Contributing

Package additions go in [`apko.yaml`](apko.yaml) with a trailing `# why`
comment. Verify the Wolfi package name first (see the [agent
guide](../../AGENTS.md#verify-dont-assume)).
Bumping a fork or supervisor version is documented in the header of each
`melange-*.yaml`. Then `make build IMAGE=base-monitoring && make scan
IMAGE=base-monitoring` before opening a PR.
