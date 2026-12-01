#!/usr/bin/env bash
# Install one pinned pinact release on a Linux GitHub Actions runner, verifying
# the archive against the checksum recorded here, and put it on PATH.
#
# The version and both checksums come from the upstream release's
# pinact_<version>_checksums.txt; bump all three together. The version matches
# the pinact linter's pin in plugin.yaml, so CI runs the release consumers run.
#
# Usage: install-pinact.sh [<install-dir>]   (default: $RUNNER_TEMP/pinact or a temp dir)

set -euo pipefail

version=4.0.0
declare -A checksums=(
  [amd64]=cc220902615325b10bd3bc52ed3de27488f79adaec52adcd12bd2194c2d2c592
  [arm64]=c5d8ef4b253a749b754ad04f484d93c78fade5470bb549d58df6a8aeca9b18bf
)

case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *)
    echo "install-pinact: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac
[[ "$(uname -s)" == Linux ]] || {
  echo "install-pinact: this installer covers Linux runners only" >&2
  exit 1
}

dir=${1:-${RUNNER_TEMP:-$(mktemp -d)}/pinact}
mkdir -p "$dir"
archive="pinact_linux_${arch}.tar.gz"

curl --fail --silent --show-error --location \
  --output "$dir/$archive" \
  "https://github.com/suzuki-shunsuke/pinact/releases/download/v${version}/${archive}"
printf '%s  %s\n' "${checksums[$arch]}" "$dir/$archive" | sha256sum --check --quiet
tar -xzf "$dir/$archive" -C "$dir" pinact
rm -f "$dir/$archive"

"$dir/pinact" version >/dev/null
if [[ -n "${GITHUB_PATH:-}" ]]; then
  echo "$dir" >>"$GITHUB_PATH"
fi
echo "$dir/pinact"
