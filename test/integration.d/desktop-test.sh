#!/bin/bash
#
# Desktop smoke: after a real first-boot provisioning, prove the graphical
# session comes up and Collie's primary keybindings actually drive it --
# launcher surfaces, terminals, tiling, floating, and workspaces -- checked
# through Niri's own IPC (niri msg/jq) rather than screenshots. Ported from
# bin/collie-iso-test's shortcut_smoke_phase into the base-image framework so
# it runs per-PR alongside the install matrix.
#
# Runs on the default variant only: desktop behaviour does not vary by disk
# size, encryption, or bootloader, and the smoke is expensive.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

base_image_ready || { echo "No base image; run this through ./test/integration" >&2; exit 1; }

if [[ ${VARIANT:-default} != default ]]; then
  log "Desktop smoke runs on the default variant only; skipping for ${VARIANT:-default}"
  exit 0
fi

# ------------------------------------------------------ session-scoped helpers

session_started() {
  ssh_guest "ls /run/user/1000/niri.*.sock" 2>/dev/null
}

# Run a command inside the graphical user's session: export the Wayland and
# Niri environment the login session owns, so niri msg talks to
# the running compositor rather than a bare SSH shell.
ssh_session() {
  local command="$1"

  ssh_guest "export XDG_RUNTIME_DIR=/run/user/\$(id -u); \
    export DBUS_SESSION_BUS_ADDRESS=unix:path=\$XDG_RUNTIME_DIR/bus; \
    export LANG=\$(systemctl --user show-environment | sed -n 's/^LANG=//p' | head -1); \
    export LANG=\${LANG:-C.UTF-8}; \
    export NIRI_SOCKET=\$(ls -t \$XDG_RUNTIME_DIR/niri.*.sock | head -1); \
    export WAYLAND_DISPLAY=\$(find \$XDG_RUNTIME_DIR -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -printf '%f\\n' | head -1); \
    export COLLIE_PATH=/usr/share/collie; \
    export PATH=\$COLLIE_PATH/bin:\$PATH; \
    $command" </dev/null
}

# Poll a guest predicate until it holds; records the result as a tap-style
# assertion so it lands in the run tally and in FAILURES (which finish reads).
wait_for_guest_state() {
  local description="$1" timeout="$2"
  shift 2
  local deadline=$((SECONDS + timeout))

  until "$@" >/dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      printf 'not ok - %s\n' "$description"
      ((FAILURES += 1))
      return 1
    fi
    sleep 1
  done

  printf 'ok - %s\n' "$description"
}

# Whether <filter> holds for what the running Niri reports for <request>
# (windows, workspaces, layers).
niri_reports() {
  ssh_session "niri msg --json $1 | jq -e '$2'"
}

# The terminal is Ghostty, Collie's default, or Foot (foot or org.codeberg.dnkl.foot).
terminal_windows() {
  niri_reports windows "[.[] | select(.app_id // \"\" | test(\"(^|[.])(foot|ghostty)\$\"))] | length == $1"
}

focused_terminal() {
  niri_reports windows "any(.[]; .is_focused and (.app_id // \"\" | test(\"(^|[.])(foot|ghostty)\$\")) and ($1))"
}

focused_workspace() {
  niri_reports workspaces "any(.[]; .is_focused and .idx == $1)"
}

# The tiled terminals share the screen: <count> of them, each as wide as the
# output divided by that, less the gaps.
terminals_share_screen() {
  local output_width
  output_width=$(ssh_session "niri msg --json focused-output | jq '.logical.width'") || return 1
  [[ $output_width =~ ^[0-9]+$ ]] || return 1
  niri_reports windows "[.[] | select((.app_id // \"\" | test(\"(^|[.])(foot|ghostty)\$\")) and (.is_floating | not))
    | .layout.tile_size[0] * $1 / $output_width] | length == $1 and all(.[]; . > 0.9 and . <= 1)"
}

guest_layer_present() {
  niri_reports layers "any(.[]; .namespace == \"$1\")"
}

terminal_on_workspace_2() {
  focused_workspace 2 && focused_terminal true
}

guest_layer_absent() {
  ! guest_layer_present "$1"
}

# Close every shortcut surface, so one left open by a failed check cannot hold
# the keyboard for the checks after it. The dock's app picker has no hide
# command; its apps command toggles it.
close_shortcut_surfaces() {
  ssh_session 'for plugin in collie.menu collie.emojis collie.clipboard collie.audio; do
    collie-shell shell hide "$plugin" >/dev/null 2>&1 || true
  done
  if niri msg --json layers | jq -e '\''any(.[]; .namespace == "collie-dock-apps")'\'' >/dev/null; then
    collie-shell collie.dock apps >/dev/null 2>&1 || true
  fi' >/dev/null 2>&1 || true
}

cleanup_shortcut_state() {
  close_shortcut_surfaces
  ssh_session 'while read -r id; do
    niri msg action close-window --id "$id" >/dev/null 2>&1 || true
  done < <(niri msg --json windows | jq -r '\''.[] | select(.app_id // "" | test("(^|[.])(foot|ghostty)$")) | .id'\'')
  niri msg action focus-workspace 1 >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
}

verify_surface_shortcut() {
  local name="$1" chord="$2" namespace="$3"

  press "$chord"
  if ! wait_for_guest_state "$name shortcut opens" 15 guest_layer_present "$namespace"; then
    capture_console "failure-shortcut-$name-open"
    close_shortcut_surfaces
    return 1
  fi
  capture_console "success-shortcut-$name"

  press esc
  if ! wait_for_guest_state "$name shortcut surface closes" 15 guest_layer_absent "$namespace"; then
    capture_console "failure-shortcut-$name-close"
    close_shortcut_surfaces
    return 1
  fi
}

verify_desktop_shortcuts() {
  cleanup_shortcut_state

  press meta_l-ret
  if ! wait_for_guest_state "terminal shortcut opens a window" 30 \
    terminal_windows 1; then
    capture_console "failure-shortcut-terminal-open"
    return 1
  fi
  wait_for_guest_state "a lone window takes the whole screen" 15 terminals_share_screen 1 || capture_console "failure-window-fit-1"

  press meta_l-ret
  if ! wait_for_guest_state "terminal shortcut opens a second window" 30 \
    terminal_windows 2; then
    capture_console "failure-shortcut-terminal-second-window"
    return 1
  fi
  wait_for_guest_state "two windows share the screen" 15 terminals_share_screen 2 || capture_console "failure-window-fit-2"
  capture_console "success-shortcut-desktop-01-two-tiled-terminals"

  press meta_l-t
  if ! wait_for_guest_state "floating shortcut floats the active window" 15 \
    focused_terminal ".is_floating"; then
    capture_console "failure-shortcut-window-float"
    return 1
  fi
  capture_console "success-shortcut-desktop-02-floating-terminal"

  press meta_l-t
  if ! wait_for_guest_state "floating shortcut returns the window to tiling" 15 \
    focused_terminal ".is_floating | not"; then
    capture_console "failure-shortcut-window-retile"
    return 1
  fi

  press meta_l-shift-2
  if ! wait_for_guest_state "move shortcut follows the window to workspace 2" 15 \
    terminal_on_workspace_2; then
    capture_console "failure-shortcut-window-workspace-2"
    return 1
  fi
  capture_console "success-shortcut-desktop-03-terminal-on-workspace-2"

  press meta_l-1
  if ! wait_for_guest_state "workspace shortcut returns to workspace 1" 15 \
    focused_workspace 1; then
    capture_console "failure-shortcut-workspace-1"
    return 1
  fi
  capture_console "success-shortcut-desktop-04-workspace-1"

  press meta_l-w
  if ! wait_for_guest_state "close shortcut closes the workspace 1 terminal" 15 \
    terminal_windows 1; then
    capture_console "failure-shortcut-close-workspace-1"
    return 1
  fi

  # Niri drops the emptied workspace 1 as soon as it is left, so what was
  # workspace 2 is renumbered: look for its terminal, not its number.
  press meta_l-2
  if ! wait_for_guest_state "workspace shortcut visits workspace 2" 15 \
    focused_terminal true; then
    capture_console "failure-shortcut-visit-workspace-2"
    return 1
  fi
  press meta_l-w
  if ! wait_for_guest_state "close shortcut closes the workspace 2 terminal" 15 \
    terminal_windows 0; then
    capture_console "failure-shortcut-close-workspace-2"
    return 1
  fi
}

shortcut_smoke_phase() {
  log "Exercising primary desktop shortcuts through the VM keyboard"

  local name chord namespace
  local shortcuts="menu|meta_l-spc|collie-menu
apps|meta_l-alt-spc|collie-dock-apps
emojis|meta_l-ctrl-e|collie-emojis
clipboard|meta_l-ctrl-v|collie-clipboard
audio-panel|meta_l-ctrl-a|collie-keyboard-panel"

  cleanup_shortcut_state
  while IFS='|' read -r name chord namespace; do
    verify_surface_shortcut "$name" "$chord" "$namespace" || true
  done <<<"$shortcuts"

  verify_desktop_shortcuts || true
  cleanup_shortcut_state
}

# ---------------------------------------------------------- browser launches

# The browser the way the session starts it for a link (xdg-open, a login
# flow, a notification): a transient user unit running uwsm-app with a URL,
# on a profile that has never been used. On real hardware that exact launch
# died once with SIGSEGV 2.2 s in, before any window (first boot of a fresh
# install). 24 such launches in VMs were clean, so this guards
# the path rather than reproduces the crash: a tiled window must appear and
# no core may be recorded, each time on a fresh profile.
browser_launch_phase() {
  local launches=${COLLIE_BROWSER_LAUNCHES:-3} i out failed=0

  for ((i = 1; i <= launches; i++)); do
    out=$(ssh_session "pkill -x chromium 2>/dev/null; sleep 1; rm -rf ~/.config/chromium ~/.cache/chromium; \
      before=\$(coredumpctl list --no-legend 2>/dev/null | grep -c chromium); \
      systemd-run --user --quiet --collect --unit=collie-browser-smoke-$i-\$RANDOM uwsm-app -- /usr/bin/chromium 'https://example.com/?collie-smoke=$i'; \
      sleep 9; \
      after=\$(coredumpctl list --no-legend 2>/dev/null | grep -c chromium); \
      windows=\$(niri msg --json windows | jq '[.[] | select(.app_id // \"\" | test(\"(?i)chrom\")) | select(.is_floating | not)] | length'); \
      echo \"cores \$before->\$after windows \$windows\"" 2>/dev/null)
    echo "    fresh-profile launch $i: ${out:-no answer}"
    [[ $out =~ ^cores\ ([0-9]+)-\>([0-9]+)\ windows\ ([0-9]+)$ ]] &&
      [[ ${BASH_REMATCH[1]} == "${BASH_REMATCH[2]}" && ${BASH_REMATCH[3]} -ge 1 ]] || ((failed += 1))
  done
  check "chromium opens a link in a tiled window on a fresh profile, $launches times, without a core dump (failed: $failed)" test "$failed" -eq 0
  ssh_session "pkill -x chromium" >/dev/null 2>&1 || true
}

# ------------------------------------------------------- reaching the desktop

ssh_ready() { ssh_guest true; }

# The base was provisioned at install time (cidata created the owner), so it
# boots straight to a graphical login -- the owner over a password field
# -- rendered by SDDM's Wayland greeter running as its own user, not the
# first-boot wizard. It can take input once the greeter runs.
login_ready() {
  ssh_guest "pgrep -x 'sddm-greeter.*'" >/dev/null 2>&1
}

# Ground truth for when a wait above times out: what is actually running, who is
# logged in, and where the Wayland/Niri sockets live. Printed, and kept in the artifact.
diagnose_login() {
  {
    echo "### ps (user,comm) ###";       ssh_guest "ps --ppid 2 -p 2 -N -o user:16,comm --no-headers | sort -u"
    echo "### loginctl ###";             ssh_guest "loginctl list-sessions; echo; loginctl list-users"
    echo "### /run/user ###";            ssh_sudo "ls -la /run/user/*/ 2>&1"
    echo "### graphical/greeter units ###"; ssh_guest "systemctl --no-legend --state=running list-units | grep -iE 'greet|display|niri|seatd|ly|sddm|gdm|uwsm|getty'"
    echo "### greeter journal ###";      ssh_sudo "journalctl -b _UID=\$(id -u sddm) --no-pager -o cat | tail -n 60"
    echo "### sddm journal ###";         ssh_sudo "journalctl -b -u sddm --no-pager -o cat | tail -n 40"
  } 2>&1 | tee "$RUN_DIR/login-diagnostics.txt" || true
  log "Captured login diagnostics to $RUN_DIR/login-diagnostics.txt"
}

reach_desktop() {
  log "Booting the installed system and logging the owner in"
  VM_GL=true
  start_vm_from_base

  # Every step is a tap assertion (wait_for_guest_state prints ok/not ok and
  # feeds FAILURES), so a stall here is visible and fails the job instead of
  # being masked by the known-failures filter.
  wait_for_guest_state "the installed system boots and answers SSH" "$BOOT_TIMEOUT" ssh_ready || return 1
  if ! wait_for_guest_state "the graphical login is ready" 300 login_ready; then
    diagnose_login
    return 1
  fi

  sleep 8 # the greeter's process is up before its password field is
  type_text "$GUEST_PASSWORD"
  press ret
  capture_console "success-desktop-00-login"

  if ! wait_for_guest_state "the owner logs in to a Niri session" 90 session_started; then
    diagnose_login
    return 1
  fi
  capture_console "success-desktop-01-session"
}

# ---------------------------------------------------------------------- main

# Niri drops a config it can't parse and still starts, and the session outlives
# a shell that won't load: both leave a blank screen that has logged in.
desktop_loaded_phase() {
  local config_ok=0

  ssh_session "niri validate" || config_ok=1
  check "Niri accepts the installed config" test "$config_ok" -eq 0

  if ! wait_for_guest_state "the bar is on screen" 90 guest_layer_present collie-bar; then
    capture_console "failure-desktop-bar"
    ssh_sudo "journalctl -b -t collie-shell --no-pager -o cat | tail -n 40" || true
  fi
}

if reach_desktop; then
  desktop_loaded_phase
  shortcut_smoke_phase
  browser_launch_phase
fi
finish
