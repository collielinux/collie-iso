#!/bin/bash
#
# The build container installs its own tools (archiso, base-devel, ...) with
# pacman before it builds anything. Those must come from the mirror the
# ISO's packages use, not from whatever mirror the container image came with.

# shellcheck disable=SC2034 # online_pacman_conf is read by the builder lines run through eval

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
builder="$ROOT/builder/build-iso.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

eval "$(sed -n '/^channel_core_server() {$/,/^}$/p' "$builder")"
declare -F channel_core_server >/dev/null || fail "the builder has no channel_core_server"

# Every channel's online configuration names a mirror for [core] that the build
# container is given: Arch's own on x86_64, never Omarchy's.
for conf in "$ROOT"/configs/pacman-online-*.conf; do
  server=$(channel_core_server "$conf") || fail "${conf##*/}: no known mirror for [core]"
  if [[ $conf == *aarch64* ]]; then
    [[ $server == "Server = https://arm-"*"mirror.omarchy.org/"* ]] || fail "${conf##*/}: [core] is $server"
  else
    [[ $server == "Server = https://geo.mirror.pkgbuild.com/"* ]] || fail "${conf##*/}: [core] is $server"
  fi
done
echo "ok - every channel's [core] is a known mirror"

# A configuration whose [core] is somebody else's mirror is refused.
printf '[core]\nServer = https://mirror.example.org/$repo/os/$arch\n' >"$work/foreign.conf"
if channel_core_server "$work/foreign.conf" >/dev/null 2>&1; then fail "a foreign [core] mirror is accepted"; fi
echo "ok - an unknown [core] mirror stops the build"

# On x86_64 that mirror goes first in the container's mirrorlist and
# the image's own mirrors stay after it, the fallback the online configuration
# reaches through its Include. It happens before the first pacman call.
x86=$(sed -n '/^else$/,/^fi$/p' "$builder" | sed -n '1,/pacman --noconfirm -Sy archlinux-keyring/p')
grep -q 'channel_core_server "\$online_pacman_conf"' <<<"$x86" \
  || fail "the x86_64 build container installs its tools from the mirror its image came with"
mirrorlist="$work/mirrorlist"
printf 'Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch\n' >"$mirrorlist"
step=$(sed -n '/channel_core_server "\$online_pacman_conf"/,/\/etc\/pacman.d\/mirrorlist$/p' <<<"$x86" | sed "s|/etc/pacman.d/mirrorlist|$mirrorlist|")
online_pacman_conf="$ROOT/configs/pacman-online-rc.conf"
eval "$step"
servers=$(grep '^Server' "$mirrorlist")
[[ $(head -n1 <<<"$servers") == 'Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch' ]] \
  || fail "Arch's mirror is not first: $servers"
grep -qF 'fastly.mirror.pkgbuild.com' <<<"$servers" || fail "the image's own mirrors are gone: $servers"
# And a foreign [core] stops it before pacman runs, not with an empty line.
online_pacman_conf="$work/foreign.conf"
if (eval "$step") 2>/dev/null; then fail "the x86_64 step carries on with a foreign [core] mirror"; fi
echo "ok - the x86_64 build container prefers Arch's nearest mirror and keeps the rest as fallback"
