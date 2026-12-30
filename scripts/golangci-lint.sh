#!/bin/sh
# Wrapper around golangci-lint that pins the fleet-wide version from
# .golangci-version, installing it on demand — the same on-demand-bootstrap
# shape as the Makefile's install-go-test-coverage target. Used by
# `make lint`, `make git-check`, and the golangci-lint* pre-commit hooks so
# all three invoke byte-identical tooling.
set -e

REPO_ROOT=$(git rev-parse --show-toplevel)

if [ -n "$GOLANGCI_LINT_VERSION" ]; then
  VERSION="$GOLANGCI_LINT_VERSION"
elif [ -f "$REPO_ROOT/.golangci-version" ]; then
  VERSION=$(cat "$REPO_ROOT/.golangci-version")
else
  echo "error: golangci-lint version not set. Set \$GOLANGCI_LINT_VERSION or add $REPO_ROOT/.golangci-version" >&2
  exit 1
fi

# Normalize: strip a leading 'v' if present, then re-add it consistently.
VERSION=${VERSION#v}
VERSION=$(printf '%s' "$VERSION" | tr -d '[:space:]')

GOBIN=$(go env GOPATH)/bin

# The toolchain this repo resolves to. A linter built with an older Go refuses
# to analyse code that targets a newer one.
REPO_GO=$(cd "$REPO_ROOT" && go env GOVERSION | sed -n 's/^go\([0-9][0-9.]*\).*/\1/p')

# older_than A B: succeeds when dotted version A is lower than B.
older_than() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) {
      if (x[i] + 0 < y[i] + 0) exit 0
      if (x[i] + 0 > y[i] + 0) exit 1
    }
    exit 1
  }'
}

need_install=1
if [ -x "$GOBIN/golangci-lint" ]; then
  installed_version=$("$GOBIN/golangci-lint" --version 2>/dev/null | grep -o "version v\{0,1\}[0-9][0-9.]*" | grep -o "[0-9][0-9.]*" | head -n1)
  # Empty when the build version is unreadable, which forces a rebuild.
  built_go=$(go version "$GOBIN/golangci-lint" 2>/dev/null | sed -n 's/^.*: go\([0-9][0-9.]*\).*/\1/p')
  if [ "$installed_version" = "$VERSION" ] && [ -n "$built_go" ] && ! older_than "$built_go" "$REPO_GO"; then
    need_install=0
  fi
fi

if [ "$need_install" = "1" ]; then
  echo "Installing golangci-lint v$VERSION..."
  # Only a full x.y.z release names a toolchain: a pre-release is truncated to
  # x.y above, and "gox.y+auto" is invalid.
  toolchain=auto
  case "$REPO_GO" in
    *.*.*) toolchain="go$REPO_GO+auto" ;;
  esac
  GOTOOLCHAIN="$toolchain" go install "github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v$VERSION"
fi

exec "$GOBIN/golangci-lint" "$@"
