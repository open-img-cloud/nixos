#!/usr/bin/env bash
# Prints the NixOS build to publish on stdout, e.g. "26.11.3810.c0e0185d28c3".
#
# The version is the name of a build of the stable channel: release (YY.MM),
# commit count, short nixpkgs revision. channels.nixos.org/nixos-YY.MM
# redirects to it, and only moves once Hydra has built and tested the
# revision. The channel moves several times a week, so:
#   - a new release (e.g. 26.11 -> 27.05) is reported at once;
#   - within a release, a newer build is reported once it is at least
#     MIN_AGE_DAYS newer than the pinned one. Until then the pinned version
#     is printed again (nothing to bump).
#
# A channel already exists during beta, under another name
# (nixos-27.05beta392.<rev>), which the pattern below rejects.
#
# Runs in the upstream-watch reusable workflow (no KVM needed): keep
# it portable bash + curl + GNU date only.

set -euo pipefail

MIN_AGE_DAYS=${MIN_AGE_DAYS:-14}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
current=$(tr -d '[:space:]' < "${VERSION_FILE:-$script_dir/../VERSION}")

if [[ ! "$current" =~ ^([0-9]{2})\.(05|11)(\.[0-9]+\.[0-9a-f]{12})?$ ]]; then
  echo "::error::unexpected VERSION '$current'" >&2
  exit 1
fi
yy=$((10#${BASH_REMATCH[1]})); mm=${BASH_REMATCH[2]}; pinned_build=${BASH_REMATCH[3]:-}

# Build the channel of release $1 points to; empty when there is none (404,
# beta). A network or server error stops the script: it must not be read as
# "no such release".
channel_build() {
  local out code location
  out=$(curl -sS --retry 3 -o /dev/null -w '%{http_code} %{redirect_url}' \
    -I "https://channels.nixos.org/nixos-$1") || return 1
  code=${out%% *}; location=${out#* }
  if [[ $code != 30[1278] && $code != 40[34] ]]; then
    echo "::error::channels.nixos.org/nixos-$1 answered HTTP $code" >&2
    return 1
  fi
  if [[ $location =~ /nixos-($1\.[0-9]+\.[0-9a-f]{12})$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

# Publication time of a build, in epoch seconds.
build_time() {
  local modified
  modified=$(curl -fsS --retry 3 -I \
    "https://releases.nixos.org/nixos/${1:0:5}/nixos-$1/git-revision" \
    | tr -d '\r' | sed -n 's/^[Ll]ast-[Mm]odified: //p' | tail -n1)
  if [[ -z "$modified" ]]; then
    echo "::error::no publication date for nixos-$1" >&2
    return 1
  fi
  date -u -d "$modified" +%s
}

latest=$(channel_build "$(printf '%02d.%s' "$yy" "$mm")")
if [[ -z "$latest" ]]; then
  echo "::error::the channel of the pinned release ('$current') points to no build" >&2
  exit 1
fi

# Walk forward release by release until a channel has no released build.
while :; do
  if [[ $mm == 05 ]]; then mm=11; else mm=05; yy=$((yy + 1)); fi
  next=$(channel_build "$(printf '%02d.%s' "$yy" "$mm")")
  [[ -n "$next" ]] || break
  latest=$next
done

if [[ -n "$pinned_build" && "${latest:0:5}" == "${current:0:5}" && "$latest" != "$current" ]]; then
  latest_time=$(build_time "$latest")
  current_time=$(build_time "$current")
  age=$(( (latest_time - current_time) / 86400 ))
  if (( age < MIN_AGE_DAYS )); then
    echo "$latest is only $age days newer than $current (minimum $MIN_AGE_DAYS)" >&2
    latest=$current
  fi
fi

printf '%s\n' "$latest"
