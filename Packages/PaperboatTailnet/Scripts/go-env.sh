# Sourced, not run: the Go that builds libtailscale (build-frameworks.sh) and
# the test servers (Tests/servers/tailnet/run.sh).
#
# libtailscale asks for a newer Go than a Mac usually has. The Go already on
# this Mac is only the launcher: GOTOOLCHAIN=auto makes it fetch the version
# the go.mod names and run that. The toolchain, the modules and the build
# cache all stay under build/go of this package (PAPERBOAT_TAILNET_GO moves
# them), so the Mac's own Go, its module cache and its settings are untouched.
#
# Sets GO to the launcher. Needs Go 1.21 or newer, the first that can fetch a
# toolchain.

# Where this file is, in bash and in zsh; never a guess from the current folder.
_tailnet_self=""
if [ -n "${BASH_SOURCE:-}" ]; then
    _tailnet_self="${BASH_SOURCE[0]}"
elif [ -n "${ZSH_VERSION:-}" ]; then
    eval '_tailnet_self="${(%):-%x}"'
fi
_tailnet_package="$(cd "$(dirname "$_tailnet_self")/.." 2>/dev/null && pwd)"
if [ -z "$_tailnet_self" ] || [ ! -f "$_tailnet_package/Scripts/go-env.sh" ]; then
    echo "error: go-env.sh cannot tell where it is; source it from bash or zsh" >&2
    return 1 2>/dev/null || exit 1
fi
export PAPERBOAT_TAILNET_GO="${PAPERBOAT_TAILNET_GO:-$_tailnet_package/build/go}"
unset _tailnet_package _tailnet_self

GO="$(command -v go || true)"
if [ -z "$GO" ] && [ -x /usr/local/go/bin/go ]; then GO=/usr/local/go/bin/go; fi
if [ -z "$GO" ]; then
    echo "error: no Go found. Install Go 1.21 or newer (https://go.dev/dl); it fetches the version libtailscale needs by itself." >&2
    return 1 2>/dev/null || exit 1
fi

mkdir -p "$PAPERBOAT_TAILNET_GO"
export GOPATH="$PAPERBOAT_TAILNET_GO"
export GOMODCACHE="$PAPERBOAT_TAILNET_GO/pkg/mod"
export GOCACHE="$PAPERBOAT_TAILNET_GO/cache"
export GOTOOLCHAIN=auto
# Module files stay writable, so the folder can be moved to the Trash like any other.
export GOFLAGS=-modcacherw
# Nothing of the caller's cross-compiling setup leaks in.
unset GOOS GOARCH GOBIN CC CXX CGO_ENABLED CGO_CFLAGS CGO_LDFLAGS GOWORK
