#!/usr/bin/env bash
# Report every pinned GitHub Action in a repository that has a newer release,
# without touching the repository.
#
# The repository's `.github/` tree, root `action.yml`/`action.yaml`, and any
# `.pinact.yaml` are copied to a temporary directory; `pinact run --update`
# rewrites the copy to the latest releases; the copy is compared with the
# original line by line. One line per `uses:` value that moved to another
# release:
#
#   <path>:<line>: <old uses value> -> <new uses value>
#
# Nothing is printed when every pin is current. A `.pinact.yaml` in the
# repository is honoured, so a deliberately floating reference that the
# repository excludes there is not reported.
#
# Usage: pinact-outdated.sh [<repo-root>]      (default: the current directory)
# Exit:  0 when every line was resolved, with or without findings; 3 when
#        pinact reported an error on some line (a floating branch ref such as
#        `@stable` that it cannot pin, or a lookup that failed) — the lines it
#        did resolve are still printed and its errors go to stderr, so a
#        partial scan never reads as "all current"; 4 when pinact is not
#        available at all. Any other nonzero exit is a scan that failed
#        before pinact ran (`set -e`), for example a copy that hit a dangling
#        symlink.
#
# pinact needs a GitHub token to resolve the latest releases: it reads
# GITHUB_TOKEN or PINACT_GITHUB_TOKEN, and falls back to `gh auth token`.

set -euo pipefail

root=$(cd "${1:-.}" && pwd -P)

pinact_bin=$(command -v pinact 2>/dev/null || true)
if [[ -z "$pinact_bin" ]]; then
  # Trunk keeps the tool it downloaded for the pinact linter under its cache;
  # the newest version there serves when no pinact is on PATH.
  cache="${TRUNK_CACHE:-$HOME/.cache/trunk}/tools/pinact"
  pinact_bin=$(find "$cache" -mindepth 2 -maxdepth 2 -type f -name pinact 2>/dev/null | sort -V | tail -n 1 || true)
fi
if [[ -z "$pinact_bin" || ! -x "$pinact_bin" ]]; then
  echo "pinact-outdated: pinact not found on PATH or in the trunk tool cache" >&2
  exit 4
fi

# Without a token pinact shares the anonymous 60-requests-per-hour budget of
# the machine's address and fails on the first busy hour, so the local gh
# login stands in when nothing is exported (the same fallback trunk's own
# pinact wrapper makes). CI exports GITHUB_TOKEN explicitly.
if [[ -z "${GITHUB_TOKEN:-}" && -z "${PINACT_GITHUB_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
  if token=$(gh auth token 2>/dev/null) && [[ -n "$token" ]]; then
    export GITHUB_TOKEN="$token"
  fi
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/pinact-outdated.XXXXXX")
trap 'rm -rf "$work"' EXIT
orig="$work/orig"
copy="$work/copy"
mkdir -p "$orig" "$copy"

# Only the files pinact reads are copied, so a large repository costs nothing
# beyond its workflow and action files: the .github tree, its configuration,
# and every action.yml or action.yaml anywhere in the tree (a composite action
# can live in any directory, and pinact finds it there), at the same relative
# path so the diff reports the real location.
# Every copy dereferences symlinks (-L): a symlinked workflow copied as a link
# would still point into the real repository, and pinact writing through it
# would edit the original. The copy holds regular files only.
copy_tree() {
  local dest=$1
  [[ -d "$root/.github" ]] && cp -RL "$root/.github" "$dest/.github"
  local f
  for f in .pinact.yml .pinact.yaml; do
    [[ -f "$root/$f" ]] && cp -L "$root/$f" "$dest/$f"
  done
  local rel
  while IFS= read -r rel; do
    rel=${rel#./}
    mkdir -p "$dest/$(dirname "$rel")"
    cp -L "$root/$rel" "$dest/$rel"
  done < <(cd "$root" && find . -path ./.git -prune -o -path ./.github -prune -o \( -name action.yml -o -name action.yaml \) \( -type f -o -type l \) -print)
  return 0
}
copy_tree "$orig"
copy_tree "$copy"

# pinact keeps going after a line it cannot handle and exits nonzero at the
# end, so the copy already holds every update it could resolve; the diff is
# taken either way and the exit code says whether it is complete.
pinact_status=0
(cd "$copy" && "$pinact_bin" run --update >"$work/pinact.log" 2>&1) || pinact_status=$?

# Each copied file is compared with its original by path, line by line:
# pinact rewrites a `uses:` value in place and never adds or removes a line, so
# line N of the copy is line N of the original. A diff would align lines by
# content instead, and a rewritten line that became identical to its neighbor
# then shifted into the wrong hunk.
#
# A rewrite is reported only when it moves to another release. Pinning the
# release already in use (a tag such as `@v7.0.1` or the floating `@v7` to a
# SHA with `# v7.0.1`, or a bare SHA that only gains its version comment) is
# a pinning finding for the pinact linter, not an outdated pin.
report_file() {
  local rel=$1
  awk -v file="$rel" -v apostrophe="'" '
    function uses_value(line) {
      sub(/^[ \t]*-?[ \t]*uses:[ \t]*/, "", line)
      sub(/[ \t]+$/, "", line)
      return line
    }
    # The ref after "@", without the version comment or the quotes of a quoted
    # value, which pinact keeps when it rewrites one.
    function ref_of(value,   r) {
      r = value
      sub(/^[^@]*@/, "", r)
      sub(/[ \t].*$/, "", r)
      gsub(/"/, "", r)
      gsub(apostrophe, "", r)
      return r
    }
    # A length test, not an interval expression, which some awk builds lack.
    function is_sha(r) {
      return length(r) == 40 && r ~ /^[0-9a-f]+$/
    }
    # The release a value names: its version comment, else a ref that is not
    # a full commit SHA; empty for a bare SHA.
    function release_of(value,   r, hash) {
      hash = index(value, "#")
      if (hash) {
        r = substr(value, hash + 1)
        sub(/^[ \t]+/, "", r)
        sub(/[ \t].*$/, "", r)
        return r
      }
      r = ref_of(value)
      return is_sha(r) ? "" : r
    }
    # Only a floating tag such as `@v7` tracks the newest release in its series;
    # a SHA stays where it was whatever its comment names, so for a SHA only an
    # identical release counts as the same one.
    function same_release(before, a, b) {
      if (a == "" || b == "") return 0
      if (a == b) return 1
      return !is_sha(ref_of(before)) && index(b, a ".") == 1
    }
    NR == FNR { old[FNR] = $0; next }
    $0 != old[FNR] {
      before = uses_value(old[FNR]); after = uses_value($0)
      if (ref_of(before) == ref_of(after)) next
      if (same_release(before, release_of(before), release_of(after))) next
      printf "%s:%d: %s -> %s\n", file, FNR, before, after
    }
  ' "$orig/$rel" "$copy/$rel" || true
}
while IFS= read -r rel; do
  rel=${rel#./}
  [[ -f "$orig/$rel" ]] || continue
  report_file "$rel"
done < <(cd "$copy" && find . -type f | sort)

if ((pinact_status != 0)); then
  echo "pinact-outdated: pinact reported errors in $root (exit $pinact_status); the lines above are the ones it could resolve" >&2
  cat "$work/pinact.log" >&2
  exit 3
fi
