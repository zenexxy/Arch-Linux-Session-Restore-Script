#!/usr/bin/env bash
# session.sh: save and restore your open apps on X11, including which monitor
# and which workspace each window is on and where it sits on that monitor.
#
# Install what it needs:
#   sudo pacman -S wmctrl xorg-xprop xorg-xwininfo xorg-xrandr jq
#
# Usage:
#   session.sh save       record the layout, then close Chrome cleanly (run before shutting down)
#   session.sh snapshot   record the layout and leave everything open
#   session.sh restore    reopen everything and put each window back (run after logging in)
#   session.sh show       list what was recorded
#
# Shut down in one step:
#   alias bye='~/bin/session.sh save && systemctl poweroff'
#
# Works with workspaces that span both monitors (XFCE, KDE, GNOME, Openbox,
# Cinnamon...) and with i3, where each monitor has its own workspaces.

set -uo pipefail

STATE="${XDG_STATE_HOME:-$HOME/.local/state}/session-restore"
LAYOUT="$STATE/layout.tsv"
mkdir -p "$STATE"

# Most seconds restore keeps waiting for an app that hasn't opened its
# windows. Everything that does open gets placed right away regardless.
WAIT=20

# How long an app with several windows (Chrome) may take for its window
# titles to settle before its windows are placed anyway (milliseconds)
TITLE_WAIT_MS=4000

# If an app doesn't come back by re-running its own command line, set the
# command to start it here, keyed by its window class. To find a window's
# class, run `xprop WM_CLASS` and click the window: use the second name.
declare -A LAUNCH=(
  # [Spotify]="spotify"
  # [discord]="discord"
)

die() { echo "$*" >&2; exit 1; }

need() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null || die "Missing '$c'. Install: sudo pacman -S wmctrl xorg-xprop xorg-xwininfo xorg-xrandr jq"
  done
}

is_i3() { command -v i3-msg >/dev/null && i3-msg -t get_version >/dev/null 2>&1; }

# ---------------------------------------------------------------- monitors --

MON_NAME=(); MON_X=(); MON_Y=(); MON_W=(); MON_H=(); PRIMARY=0

read_monitors() {
  MON_NAME=(); MON_X=(); MON_Y=(); MON_W=(); MON_H=(); PRIMARY=0
  # e.g. " 1: +HDMI-1 2560/597x1440/336+1920+0  HDMI-1"
  local re='^ *[0-9]+: \+(\*?)([^ ]+) ([0-9]+)/[0-9]+x([0-9]+)/[0-9]+\+(-?[0-9]+)\+(-?[0-9]+)'
  local line n=0
  while IFS= read -r line; do
    [[ $line =~ $re ]] || continue
    MON_NAME+=("${BASH_REMATCH[2]}")
    MON_W+=("${BASH_REMATCH[3]}"); MON_H+=("${BASH_REMATCH[4]}")
    MON_X+=("${BASH_REMATCH[5]}"); MON_Y+=("${BASH_REMATCH[6]}")
    [[ -n ${BASH_REMATCH[1]} ]] && PRIMARY=$n
    n=$((n + 1))
  done < <(xrandr --listactivemonitors)
  (( n > 0 )) || die "xrandr didn't report any monitors"
}

# Index of the monitor containing point (x, y); the primary one if none does
monitor_at() {
  local i
  for i in "${!MON_NAME[@]}"; do
    if (( $1 >= MON_X[i] && $1 < MON_X[i] + MON_W[i] && $2 >= MON_Y[i] && $2 < MON_Y[i] + MON_H[i] )); then
      echo "$i"; return
    fi
  done
  echo "$PRIMARY"
}

# Index of the monitor with this name; the primary one if it's not plugged in
monitor_named() {
  local i
  for i in "${!MON_NAME[@]}"; do
    [[ ${MON_NAME[i]} == "$1" ]] && { echo "$i"; return; }
  done
  echo "$PRIMARY"
}

# ----------------------------------------------------------------- windows --

# Sets P_PID P_CLS P_TYPE P_TITLE P_MAX for one X window
win_props() {
  local out line re_cls='^WM_CLASS = "(.*)", "(.*)"$' re_str='^[_A-Z]+ = "(.*)"$'
  P_PID=""; P_CLS=""; P_TYPE=""; P_TITLE=""; P_MAX=0
  out=$(xprop -id "$1" -notype _NET_WM_PID WM_CLASS _NET_WM_WINDOW_TYPE _NET_WM_STATE _NET_WM_NAME WM_NAME 2>/dev/null) || return 1
  while IFS= read -r line; do
    case $line in
      "_NET_WM_PID = "*)         P_PID=${line#*= } ;;
      "WM_CLASS = "*)            [[ $line =~ $re_cls ]] && P_CLS="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}" ;;
      "_NET_WM_WINDOW_TYPE = "*) P_TYPE=${line#*= } ;;
      "_NET_WM_STATE = "*)       [[ $line == *MAXIMIZED_VERT* && $line == *MAXIMIZED_HORZ* ]] && P_MAX=1 ;;
      "_NET_WM_NAME = "*)        [[ $line =~ $re_str ]] && P_TITLE=${BASH_REMATCH[1]} ;;
      "WM_NAME = "*)             [[ -z $P_TITLE && $line =~ $re_str ]] && P_TITLE=${BASH_REMATCH[1]} ;;
    esac
  done <<< "$out"
  P_TITLE=${P_TITLE//$'\t'/ }
  [[ -n $P_CLS ]]
}

# Panels, docks, the desktop itself, popups: not things to restore
is_skippable_type() {
  [[ $P_TYPE =~ DOCK|DESKTOP|SPLASH|NOTIFICATION|TOOLBAR|MENU|TOOLTIP ]]
}

# Sets G_X G_Y G_W G_H: the window's content area in screen coordinates
win_geom() {
  local out
  out=$(xwininfo -id "$1" 2>/dev/null) || return 1
  read -r G_X G_Y G_W G_H < <(awk '
    /Absolute upper-left X:/ {x=$4} /Absolute upper-left Y:/ {y=$4}
    /^ *Width:/ {w=$2} /^ *Height:/ {h=$2}
    END {print x, y, w, h}' <<< "$out")
  [[ -n $G_X ]]
}

APP_DIRS=(
  "${XDG_DATA_HOME:-$HOME/.local/share}/applications"
  "$HOME/.local/share/flatpak/exports/share/applications"
  /var/lib/flatpak/exports/share/applications
  /usr/local/share/applications
  /usr/share/applications
)

# The Exec= line of a .desktop file, minus the %U-style placeholders
desktop_exec() {
  awk '/^\[/ {s = ($0 == "[Desktop Entry]")}
       s && /^Exec=/ {sub(/^Exec=/, ""); gsub(/ *%[fFuUdDnNickvm]/, ""); print; exit}' "$1"
}

# How the app menu starts this app: find its .desktop file by window class
desktop_cmd() { # instance/Class
  local inst=${1%%/*} cls=${1#*/} f name d
  f=$(grep -rilxF --include='*.desktop' -e "StartupWMClass=$cls" -e "StartupWMClass=$inst" \
        "${APP_DIRS[@]}" 2>/dev/null | head -n1)
  if [[ -z $f ]]; then
    for d in "${APP_DIRS[@]}"; do
      for name in "$inst" "$cls" "${inst,,}" "${cls,,}"; do
        [[ -r $d/$name.desktop ]] && { f=$d/$name.desktop; break 2; }
      done
    done
  fi
  [[ -n $f ]] && desktop_exec "$f"
}

# The command that starts the app owning this window. In order: your LAUNCH
# list, the app's menu entry, then the exact command line it is running with.
cmd_for() {
  local pid=$1 key=${2#*/} raw app dcmd
  if [[ -n ${LAUNCH[$key]:-} ]]; then echo "${LAUNCH[$key]}"; return; fi
  dcmd=$(desktop_cmd "$2")
  [[ -n $dcmd ]] && { echo "$dcmd"; return; }
  [[ -n $pid && -r /proc/$pid/cmdline ]] || return
  raw=$(tr '\0' '\n' < "/proc/$pid/cmdline")
  [[ -n $raw ]] || return
  if [[ -r /proc/$pid/root/.flatpak-info ]]; then
    app=$(awk -F= '/^name=/ {print $2; exit}' "/proc/$pid/root/.flatpak-info")
    [[ -n $app ]] && { echo "flatpak run $app"; return; }
  fi
  xargs -0 printf '%q ' < "/proc/$pid/cmdline"
}

# Every top-level app window in i3: id, output, workspace, floating, x, y, w, h
I3_WINDOWS='
  .nodes[] | select(.name != "__i3") | .name as $out
  | .. | objects | select(.type? == "workspace") | .name as $ws
  | ( (.nodes[]?          | .. | objects | select(.window? != null) | {f: 0, c: .}),
      (.floating_nodes[]? | .. | objects | select(.window? != null) | {f: 1, c: .}) )
  | [.c.window, $out, $ws, .f, .c.rect.x, .c.rect.y, .c.rect.width, .c.rect.height] | @tsv'

# Fills C_ID C_CLS C_TITLE with the windows open right now
list_windows() {
  local ids id
  C_ID=(); C_CLS=(); C_TITLE=()
  if [[ $MODE == i3 ]]; then
    ids=$(i3-msg -t get_tree | jq -r '.. | objects | select(.window? != null) | .window')
  else
    ids=$(wmctrl -l | awk '{print $1}')
  fi
  for id in $ids; do
    win_props "$id" || continue
    is_skippable_type && continue
    C_ID+=("$id"); C_CLS+=("$P_CLS"); C_TITLE+=("$P_TITLE")
  done
}

# -------------------------------------------------------------------- save --

# Writes one line: pid workspace monitor relx rely w h max/floating class title cmd
record() { # workspace x y w h max  [monitor name, for i3]
  local ws=$1 x=$2 y=$3 w=$4 h=$5 max=$6 mon_name=${7:-} m cmd
  if [[ -n $mon_name ]]; then
    m=$(monitor_named "$mon_name")
  else
    m=$(monitor_at $((x + w / 2)) $((y + h / 2)))
  fi
  cmd=$(cmd_for "$P_PID" "$P_CLS")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "${P_PID:--}" "$ws" "${MON_NAME[m]}" $((x - MON_X[m])) $((y - MON_Y[m])) "$w" "$h" "$max" \
    "$P_CLS" "${P_TITLE:--}" "${cmd:--}" >> "$LAYOUT.tmp"
}

save() {
  read_monitors
  : > "$LAYOUT.tmp"
  if is_i3; then
    printf '#mode\ti3\n' >> "$LAYOUT.tmp"
    local id out ws fl x y w h
    while IFS=$'\t' read -r id out ws fl x y w h; do
      win_props "$id" || continue
      is_skippable_type && continue
      record "$ws" "$x" "$y" "$w" "$h" "$fl" "$out"
    done < <(i3-msg -t get_tree | jq -r "$I3_WINDOWS")
  else
    printf '#mode\tewmh\n' >> "$LAYOUT.tmp"
    local id desk _
    while read -r id desk _; do
      win_props "$id" || continue
      is_skippable_type && continue
      win_geom "$id" || continue
      record "$desk" "$G_X" "$G_Y" "$G_W" "$G_H" "$P_MAX"
    done < <(wmctrl -l)
  fi
  mv "$LAYOUT.tmp" "$LAYOUT"
  show
}

# Ask Chrome/Chromium to quit the way it does at logout, so every window and
# tab is written to its session. (Closing windows one by one would make it
# remember only the last window.)
close_browsers() {
  local p pids=()
  for p in $(pgrep -x 'chrome|chromium'); do
    grep -qa -- '--type=' "/proc/$p/cmdline" 2>/dev/null || pids+=("$p")
  done
  (( ${#pids[@]} )) || return 0
  echo "Closing Chrome so it saves your tabs..."
  kill -TERM "${pids[@]}" 2>/dev/null
  for _ in {1..30}; do
    kill -0 "${pids[@]}" 2>/dev/null || return 0
    sleep 0.5
  done
  echo "Chrome is taking a while to close; its tabs may not all be saved." >&2
}

show() {
  [[ -s $LAYOUT ]] || die "Nothing saved yet ($LAYOUT)"
  echo "Saved layout ($LAYOUT):"
  read_desk_names
  local IFS=$'\x1f'
  awk -F'\t' -v names="${DESK_NAMES[*]}" '
    BEGIN { nn = split(names, nm, "\x1f") }
    NR == 1 { mode = $2; next }
    {
      ws = ($2 == "-1") ? "all" : (mode == "i3" ? $2 : (($2 + 1 <= nn) ? nm[$2 + 1] : $2 + 1))
      app = $9; sub(/^.*\//, "", app)
      t = $10; if (length(t) > 50) t = substr(t, 1, 47) "..."
      printf "  %-16s %-10s workspace %-4s %s\n", app, $3, ws, t
    }' "$LAYOUT"
}

# ----------------------------------------------------------------- restore --

# Fills DESK_NAMES with the workspace names (falls back to numbers)
read_desk_names() {
  DESK_NAMES=()
  local line
  while IFS= read -r line; do DESK_NAMES+=("$line"); done < <(
    xprop -root -notype _NET_DESKTOP_NAMES 2>/dev/null | grep -o '"[^"]*"' | tr -d '"')
}
desk_label() { # index
  (( $1 < 0 )) && { echo "all"; return; }
  echo "${DESK_NAMES[$1]:-$(( $1 + 1 ))}"
}

win_desktop() { xprop -id "$1" -notype _NET_WM_DESKTOP 2>/dev/null | awk '{print $3}'; }

place_ewmh() { # window-id record-index
  local wid=$1 i=$2 m mx my mw mh x y w h desk
  m=$(monitor_named "${R_MON[i]}")
  mx=${MON_X[m]}; my=${MON_Y[m]}; mw=${MON_W[m]}; mh=${MON_H[m]}
  w=${R_W[i]}; h=${R_H[i]}
  (( w > mw )) && w=$mw
  (( h > mh )) && h=$mh
  x=$((mx + R_RX[i])); y=$((my + R_RY[i]))
  (( x + w > mx + mw )) && x=$((mx + mw - w))
  (( y + h > my + mh )) && y=$((my + mh - h))
  (( x < mx )) && x=$mx
  (( y < my )) && y=$my

  desk=${R_WS[i]}
  (( desk >= NDESK )) && desk=$((NDESK - 1))

  # Position first, workspace last. Where each monitor has its own workspaces,
  # moving a window onto a monitor drops it on whichever workspace that
  # monitor is showing, so sending it to its workspace has to come after.
  wmctrl -i -r "$wid" -b remove,maximized_vert,maximized_horz
  wmctrl -i -r "$wid" -e "0,$x,$y,$w,$h"

  # Window managers disagree on whether that position includes the title bar,
  # so check where the window actually landed and nudge it by the difference.
  sleep 0.1
  if win_geom "$wid" && (( G_X != x || G_Y != y )); then
    wmctrl -i -r "$wid" -e "0,$((2 * x - G_X)),$((2 * y - G_Y)),$w,$h"
  fi
  (( R_MAX[i] )) && wmctrl -i -r "$wid" -b add,maximized_vert,maximized_horz

  wmctrl -i -r "$wid" -t "$desk"
  echo "  ${R_CLS[i]#*/} -> ${MON_NAME[m]}, workspace $(desk_label "$desk")"
  (( desk < 0 )) && return
  local try
  for try in 1 2 3 4 5; do
    [[ $(win_desktop "$wid") == "$desk" ]] && return
    sleep 0.1
    if command -v bspc >/dev/null && (( try > 2 )); then
      bspc node "$wid" -d "^$((desk + 1))"
    else
      wmctrl -i -r "$wid" -t "$desk"
    fi
  done
  echo "  ...but it ended up on workspace $(desk_label "$(win_desktop "$wid")") instead" >&2
}

place_i3() { # window-id record-index
  local wid=$1 i=$2 m ws=${R_WS[i]//\"/\\\"}
  i3-msg -q "[id=$wid] move container to workspace \"$ws\""
  if (( R_MAX[i] )); then
    m=$(monitor_named "${R_MON[i]}")
    i3-msg -q "[id=$wid] floating enable; [id=$wid] resize set ${R_W[i]} px ${R_H[i]} px; [id=$wid] move position $((MON_X[m] + R_RX[i])) px $((MON_Y[m] + R_RY[i])) px"
  fi
  I3_WS_OUT[$ws]=${R_MON[i]}
  echo "  ${R_CLS[i]#*/} -> ${R_MON[i]}, workspace ${R_WS[i]}"
}

# Pair one app's saved windows with its open windows and move them into
# place. Same title first (a Chrome window's title is the tab that was
# showing), then any leftover window of that app. With strict=1, an app with
# several windows waits (returns 1) until every title has found its match.
place_class() { # class strict
  local c=$1 strict=$2 i j
  local -a recs=() wins=()
  declare -A used=() pick=()
  for ((i = 0; i < n; i++)); do [[ ${R_CLS[i]} == "$c" ]] && recs+=("$i"); done
  for j in "${!C_ID[@]}"; do [[ ${C_CLS[j]} == "$c" ]] && wins+=("$j"); done
  for i in "${recs[@]}"; do
    for j in "${wins[@]}"; do
      if [[ -z ${used[$j]:-} && ${C_TITLE[j]} == "${R_TITLE[i]}" ]]; then
        pick[$i]=$j; used[$j]=1; break
      fi
    done
  done
  (( strict && ${#recs[@]} > 1 && ${#pick[@]} < ${#recs[@]} )) && return 1
  for i in "${recs[@]}"; do
    [[ -n ${pick[$i]:-} ]] && continue
    for j in "${wins[@]}"; do
      [[ -z ${used[$j]:-} ]] && { pick[$i]=$j; used[$j]=1; break; }
    done
  done
  for i in "${recs[@]}"; do
    [[ -n ${pick[$i]:-} ]] || continue
    if [[ $MODE == i3 ]]; then place_i3 "${C_ID[pick[$i]]}" "$i"
    else place_ewmh "${C_ID[pick[$i]]}" "$i"; fi
  done
  return 0
}

restore() {
  [[ -s $LAYOUT ]] || die "Nothing saved yet ($LAYOUT)"
  read_monitors

  # Load the saved records
  R_PID=(); R_WS=(); R_MON=(); R_RX=(); R_RY=(); R_W=(); R_H=(); R_MAX=(); R_CLS=(); R_TITLE=(); R_CMD=()
  local pid ws mon rx ry w h max cls title cmd
  { IFS=$'\t' read -r _ MODE
    while IFS=$'\t' read -r pid ws mon rx ry w h max cls title cmd; do
      R_PID+=("$pid"); R_WS+=("$ws"); R_MON+=("$mon"); R_RX+=("$rx"); R_RY+=("$ry")
      R_W+=("$w"); R_H+=("$h"); R_MAX+=("$max"); R_CLS+=("$cls"); R_TITLE+=("$title"); R_CMD+=("$cmd")
    done; } < "$LAYOUT"

  if [[ $MODE == i3 ]] && ! is_i3; then die "This layout was saved under i3, but i3 isn't running."; fi

  local n=${#R_CLS[@]} i j c

  # 1. Start whatever is missing. Windows that shared one process before (all
  #    of Chrome's windows do) come back from a single launch; apps that run
  #    one process per window (like Alacritty) get launched once per window.
  declare -A want=() have=() group=() pending=() launched=()
  local key
  for ((i = 0; i < n; i++)); do
    c=${R_CLS[i]}; key="${R_PID[i]}|${R_CMD[i]}"
    want[$c]=$(( ${want[$c]:-0} + 1 ))
    group[$key]=$(( ${group[$key]:-0} + 1 ))
  done
  list_windows
  for c in "${C_CLS[@]}"; do have[$c]=$(( ${have[$c]:-0} + 1 )); done

  local LOG="$STATE/launch.log"
  : > "$LOG"
  for ((i = 0; i < n; i++)); do
    c=${R_CLS[i]}; cmd=${R_CMD[i]}; key="${R_PID[i]}|$cmd"
    [[ $cmd == - || -n ${launched[$key]:-} ]] && continue
    (( ${have[$c]:-0} + ${pending[$c]:-0} < want[$c] )) || continue
    launched[$key]=1
    if [[ ${c,,} == *chrom* ]]; then
      if (( ${have[$c]:-0} > 0 )); then
        echo "Chrome is already running, so windows closed since the save can't come back."
        continue
      fi
      [[ $cmd != *--restore-last-session* ]] && cmd+=" --restore-last-session"
    fi
    echo "Starting ${c#*/}: $cmd"
    echo "=== ${c#*/}: $cmd" >> "$LOG"
    setsid -f bash -c "$cmd" </dev/null >>"$LOG" 2>&1
    pending[$c]=$(( ${pending[$c]:-0} + group[$key] ))
  done

  # 2. Put each app's windows in place as soon as they're all open, instead
  #    of waiting for every app. An app with several windows (Chrome) gets up
  #    to TITLE_WAIT_MS for its titles to settle, since titles are how each
  #    window finds its own spot.
  NDESK=$(wmctrl -d 2>/dev/null | wc -l); (( NDESK > 0 )) || NDESK=1
  read_desk_names
  declare -gA I3_WS_OUT=()
  local focused=""
  [[ $MODE == i3 ]] && focused=$(i3-msg -t get_workspaces | jq -r '.[] | select(.focused) | .name')

  declare -A done_cls=() first_seen=()
  local deadline=$((SECONDS + WAIT)) left now strict
  while :; do
    list_windows
    have=()
    for c in "${C_CLS[@]}"; do have[$c]=$(( ${have[$c]:-0} + 1 )); done
    now=${EPOCHREALTIME/./}; now=$((10#$now / 1000))
    left=0
    for c in "${!want[@]}"; do
      [[ -n ${done_cls[$c]:-} ]] && continue
      if (( ${have[$c]:-0} < want[$c] && SECONDS < deadline )); then left=1; continue; fi
      : "${first_seen[$c]:=$now}"
      strict=$(( now - first_seen[$c] < TITLE_WAIT_MS && SECONDS < deadline ))
      if place_class "$c" "$strict"; then done_cls[$c]=1; else left=1; fi
    done
    (( left )) || break
    sleep 0.2
  done

  for c in "${!want[@]}"; do
    if (( ${have[$c]:-0} < want[$c] )); then
      echo "  ${c#*/}: ${have[$c]:-0} of ${want[$c]} windows came back (see $LOG)" >&2
    fi
  done

  # i3: each workspace back on the monitor it was on
  if [[ $MODE == i3 ]]; then
    for ws in "${!I3_WS_OUT[@]}"; do
      mon=${I3_WS_OUT[$ws]}
      [[ ${MON_NAME[$(monitor_named "$mon")]} == "$mon" ]] || continue
      i3-msg -q "workspace \"$ws\"; move workspace to output \"$mon\""
    done
    [[ -n $focused ]] && i3-msg -q "workspace \"${focused//\"/\\\"}\""
  fi

  echo "Restore done in ${SECONDS}s."
}

# -------------------------------------------------------------------- main --

need wmctrl xprop xwininfo xrandr
is_i3 && need jq

case "${1:-}" in
  save)     save; close_browsers ;;
  snapshot) save ;;
  restore)  restore ;;
  show)     show ;;
  *)        echo "Usage: $0 save|snapshot|restore|show"; exit 1 ;;
esac
