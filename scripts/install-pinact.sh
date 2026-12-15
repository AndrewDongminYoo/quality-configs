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

version=5.0.2
declare -A checksums=(
  [amd64]=7f003d8f51e984c2264d2009d430e3e0e87ae404a0e2dc2a9a277b0f731bf5b7
  [arm64]=326e27f5b3b5fca21e6a169b2785ba2023df3dd9ee82dd0f4e438cb1220b68d7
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
