#!/bin/bash
# Plays the README clips (assets/demo/*.webp) on its own, one after the other,
# and records each one to its own file with ~/.local/bin/screencast.fish, in
# the home directory: <date>_<time>_<clip>.mp4. The clips are then converted to
# WebP with ffmpeg (1280×720, 20 fps, quality 75, endless loop).
#
#   scripts/screencast.sh             every clip but 6 (1 2 3 4 5a 5b)
#   scripts/screencast.sh 4 5a        only those, in the order given
#   scripts/screencast.sh 6           the optional clip of the Firefox rules
#   NO_REC=1 scripts/screencast.sh 2  dry run, without recording
#
# It is tied to the author's setup: screencast.fish must be a version without
# dialogs, which starts with the last values used, takes the note for the file
# name from $SCREENCAST_NOTE and, run again, stops and saves; the applications
# of the clips are opened with the Super+F5…F10 keys of the author's Sway
# configuration.
#
# The keys go through ydotool, that is a virtual keyboard and mouse seen by the
# kernel: Sway treats them as real ones and the key overlay shows them. While
# it runs, keep your hands off the mouse and keyboard; Ctrl+C in the terminal
# stops it and puts back what it changed (do not disturb, overlay).
#
# It does not touch the configuration: keys, icons and the Firefox rule must
# already be in place. The messages also go to the journal, because the script
# may be started from Sway without a terminal: journalctl -t screencast.
#
# The windows it opens stay on workspaces 7, 8 and 9 (6 for clip 6), which
# must be empty at the start: they are closed at the end.

set -Eeuo pipefail

BETWEEN=5      # seconds of pause between one clip and the next
STILL=1.5      # seconds standing still at the start and end of each clip, for trimming
OVERLAY_TTL=3  # the overlay keeps a key for 2 s: wait for it to empty

RUNTIME=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
export YDOTOOL_SOCKET=$RUNTIME/.ydotool_socket
SCATTER_JSON=$RUNTIME/swayvane/scatter.json
OVERLAY_SCRIPT=$HOME/.config/sway/scripts/display_keystrokes.sh
SCREENCAST=$HOME/.local/bin/screencast.fish
GSR_RUNDIR=$RUNTIME/screencast   # the state written by screencast.fish

PHOTOCRAFT=ai.storyteller.photocraft
YAZI=io.github.yazi-rs
FIREFOX_RE='^(firefox|org\.mozilla\.firefox)$'

log() { printf '\e[1;33m[screencast]\e[0m %s\n' "$*" >&2; logger -t screencast -- "$*"; }
die() { printf '\e[1;31m[screencast]\e[0m %s\n' "$*" >&2; logger -t screencast -p user.err -- "$*"; exit 1; }

# ── Keys ──────────────────────────────────────────────────────────────────────

# Key codes (linux/input-event-codes.h) the clips need.
declare -A KC=(
    [super]=125 [shift]=42 [ctrl]=29 [alt]=56
    [left]=105 [right]=106 [up]=103 [down]=108 [enter]=28 [space]=57
    [d]=32 [e]=18 [f]=33 [h]=35 [m]=50 [n]=49 [q]=16 [t]=20 [z]=44
    [1]=2 [2]=3 [3]=4 [4]=5 [5]=6 [6]=7 [7]=8 [8]=9 [9]=10 [0]=11
    [f1]=59 [f2]=60 [f3]=61 [f4]=62 [f5]=63 [f6]=64 [f7]=65 [f8]=66 [f9]=67 [f10]=68
)

ydo() { ydotool "$@" > /dev/null || die "ydotool $1 failed: is ydotoold answering?"; }

# key Super+Shift+h: presses the keys in order and releases them in reverse.
key() {
    local -a parts down=() up=()
    local p c
    IFS=+ read -ra parts <<< "$1"
    for p in "${parts[@]}"; do
        c=${KC[${p,,}]:-}
        [[ -n $c ]] || die "unknown key: $p"
        down+=("$c:1")
        up=("$c:0" "${up[@]}")
    done
    ydo key -d 30 "${down[@]}" "${up[@]}"
}

release_modifiers() { ydotool key 125:0 42:0 29:0 56:0 > /dev/null 2>&1 || true; }

# ── Sway tree ─────────────────────────────────────────────────────────────────

tree() { swaymsg -t get_tree; }

# The windows on workspace number $1, one per line: "app_id id".
windows_on() {
    tree | jq -r --arg n "$1" '
        .. | objects | select(.type == "workspace" and (.name | test("^" + $n + "(:|$)")))
        | .. | objects | select((.type == "con" or .type == "floating_con") and .pid != null)
        | "\(.app_id) \(.id)"'
}

focused_app() { tree | jq -r 'first(.. | objects | select(.focused == true)) | .app_id // ""'; }

# rect APP: "x y width height" of the first window with that app_id.
rect() {
    tree | jq -r --arg a "$1" '
        first(.. | objects | select(.app_id? == $a)) | .rect | "\(.x) \(.y) \(.width) \(.height)"'
}

center() { local x y w h; read -r x y w h < <(rect "$1"); echo "$((x + w / 2)) $((y + h / 2))"; }

con_id() { tree | jq -r --arg a "$1" 'first(.. | objects | select(.app_id? == $a)) | .id'; }

# wait_focus APP: waits for the window just opened to take the focus.
wait_focus() {
    local i
    for ((i = 0; i < 150; i++)); do
        [[ $(focused_app) == "$1" ]] && { sleep 0.4; return; }
        sleep 0.1
    done
    die "$1 did not open (or did not take the focus) within 15 seconds"
}

# open KEY APP: the key that opens APP, then waits for it to have the focus.
open() { key "$1"; wait_focus "$2"; }

# The editor (avim, on handler_scatter.go) opens with neo-tree on the left,
# which Space e closes.
open_vim() { open Super+F9 vim; sleep 0.5; key Space; key e; sleep 0.3; }

# And it is closed with Space Q: a kill would close the terminal under nvim,
# which would leave the swap file, and its warning, for the next time.
close_vim() { key Space; key Shift+q; }

goto_ws() { swaymsg -q "workspace number $1"; sleep 0.3; }

# fresh N: closes the windows the script opened on workspace N.
fresh() {
    local i id
    [[ -z $(windows_on "$1") ]] && return
    # yazi runs in ghostty, which on a kill asks for confirmation before closing
    # a terminal with a program running in it: it is closed from inside, with q.
    # The same goes for avim, with Space Q.
    for id in $(windows_on "$1" | awk -v a="$YAZI" '$1 == a { print $2 }'); do
        swaymsg -q "[con_id=$id] focus"; sleep 0.3
        key q
    done
    for id in $(windows_on "$1" | awk '$1 == "vim" { print $2 }'); do
        swaymsg -q "[con_id=$id] focus"; sleep 0.3
        close_vim
    done
    swaymsg -q "[workspace=\"^$1(:|\$)\"] kill"
    for ((i = 0; i < 100; i++)); do
        [[ -z $(windows_on "$1") ]] && return
        sleep 0.1
    done
    die "something on workspace $1 does not close (a dialog?)"
}

# ── Pointer ───────────────────────────────────────────────────────────────────

CX=960 CY=540

pointer_set() { CX=$1 CY=$2; swaymsg -q "seat - cursor set $CX $CY"; }

# glide X Y [ms]: moves the pointer to X,Y smoothly (speeding up and slowing
# down), in steps of `seat cursor set`, which is exact to the pixel.
glide() {
    local steps=40 x y
    local pause
    pause=$(awk -v ms="${3:-800}" -v n=$steps 'BEGIN { printf "%.3f", ms / n / 1000 }')
    while read -r x y; do
        swaymsg -q "seat - cursor set $x $y"
        sleep "$pause"
    done < <(awk -v a="$CX" -v b="$CY" -v c="$1" -v d="$2" -v n=$steps 'BEGIN {
        for (i = 1; i <= n; i++) { t = (1 - cos(3.14159265 * i / n)) / 2
            printf "%d %d\n", a + (c - a) * t, b + (d - b) * t } }')
    CX=$1 CY=$2
}

glide_to() { local x y; read -r x y < <(center "$1"); glide "$x" "$y" "${2:-800}"; }

# A real one-pixel move back and forth: `seat cursor set` moves the pointer
# but does not trigger focus_follows_mouse, while a mouse event does.
nudge() { ydo mousemove -- 1 0; ydo mousemove -- -1 0; }

click() { ydo click 0xC0; }

# ── Recording ─────────────────────────────────────────────────────────────────

# screencast.fish plays the countdown, starts gpu-screen-recorder detached and
# exits; run while it is recording, it stops it. Here we wait for the process
# to show up and, at the end, to go away: only then is the file closed.

GSR_PID=''

# The recorder, not the queries like --list-capture-options that
# screencast.fish runs before starting: it is the one with the output file.
# On the full command line, because the process name is truncated.
gsr_pid() { pgrep --uid "$(id -u)" --full '^gpu-screen-recorder .* -o ' | head -n 1 || true; }

# A process that has ended stays a zombie until bash reaps it, and kill -0
# would still report it as alive.
alive() { local st; st=$(ps -o stat= -p "$1" 2> /dev/null) && [[ $st != Z* ]]; }

rec_start() {
    local fish i
    SCREENCAST_NOTE=$1 "$SCREENCAST" &
    fish=$!
    for ((i = 0; i < 150; i++)); do
        GSR_PID=$(gsr_pid)
        [[ -n $GSR_PID ]] && return
        alive "$fish" || break
        sleep 0.1
    done
    GSR_PID=$(gsr_pid)
    [[ -n $GSR_PID ]] || die "gpu-screen-recorder did not start (see the notifications and ~/.local/state/screencast/gsr.log)"
}

rec_stop() {
    [[ -n $GSR_PID ]] || return 0
    local out i
    out=$(cat "$GSR_RUNDIR/output" 2> /dev/null || true)
    "$SCREENCAST"
    for ((i = 0; i < 300; i++)); do
        kill -0 "$GSR_PID" 2> /dev/null || break
        sleep 0.1
    done
    kill -0 "$GSR_PID" 2> /dev/null && die "gpu-screen-recorder does not stop (pid $GSR_PID)"
    GSR_PID=''
    log "saved: ${out:-?}"
}

# ── Start and end of a clip ───────────────────────────────────────────────────

clip_begin() {
    sleep "$OVERLAY_TTL"
    if [[ -n ${NO_REC:-} ]]; then
        log "clip $1 (dry run, not recording)"
    else
        log "clip $1: recording"
        rec_start "$1"
    fi
    sleep "$STILL"
}

clip_end() {
    sleep "$STILL"
    rec_stop
}

# ── The clips ─────────────────────────────────────────────────────────────────

clip_1() { # icons.webp: the bar changing as apps are opened and closed
    fresh 7; fresh 8; goto_ws 7
    clip_begin icons
    open Super+Shift+h htop;     sleep 1
    open Super+F8 cava;          sleep 1
    open Super+F7 lazygit;       sleep 1
    key Super+8;                 sleep 0.7
    open Super+F10 $PHOTOCRAFT;  sleep 2
    open Super+Shift+f $YAZI;    sleep 1
    key Super+7;                 sleep 0.8
    [[ $(focused_app) == lazygit ]] || die "on 7 the focus is not on lazygit"
    key Alt+F4;                  sleep 1.5
    clip_end
}

clip_2() { # autotiling.webp: 30% of the longer side, a tab instead of a sliver
    fresh 7; goto_ws 7
    clip_begin autotiling
    open Super+Shift+h htop;     sleep 1
    open Super+Shift+m mc;       sleep 1
    open Super+F8 cava;          sleep 1
    open_vim;                    sleep 2
    close_vim;                   sleep 1
    clip_end
}

# htop | mc / cava on 7, focus on cava: the final state of clip 2.
setup_3() {
    local apps
    apps=$(windows_on 7 | cut -d' ' -f1 | sort | tr '\n' ' ')
    if [[ $apps != "cava htop mc " ]]; then
        fresh 7; goto_ws 7
        open Super+Shift+h htop
        open Super+Shift+m mc
        open Super+F8 cava
    else
        goto_ws 7
        swaymsg -q '[app_id="^cava$"] focus'
    fi
    sleep 0.5
}

clip_3() { # maximize.webp
    setup_3
    clip_begin maximize
    sleep 1
    key Super+z;                 sleep 2.5
    key Super+z;                 sleep 1
    clip_end
}

clip_4() { # expose.webp: the round twice, so it ends the way it starts
    local x y w h
    fresh 8; goto_ws 8
    open Super+F10 $PHOTOCRAFT;  sleep 2
    open Super+Shift+h htop
    key Super+t;                 sleep 0.5
    open Super+Shift+m mc
    open Super+F7 lazygit
    key Super+Left;              sleep 0.3
    key Super+Left;              sleep 0.5
    [[ $(focused_app) == htop ]] || die "on 8 the focused tab is not htop"
    read -r x y w h < <(rect htop)
    pointer_set $((x + w / 2)) $((y + h / 6))   # in the column, where htop will go

    clip_begin expose
    sleep 1
    key Super+F5;                sleep 1
    glide_to lazygit 900; nudge; sleep 0.5
    key Super+F5;                sleep 1.5
    key Super+F5;                sleep 1
    glide_to htop 900; nudge;    sleep 0.5
    key Super+F5;                sleep 1
    clip_end
}

# Six windows on 9, three visible and three hidden: on the left tabs
# PhotoCraft/vim, top right a stack htop/lazygit, bottom right tabs mc/cava.
# Focus and pointer on lazygit.
setup_5() {
    local x y
    if [[ $(windows_on 9 | wc -l) -eq 6 ]]; then
        goto_ws 9
        swaymsg -q '[app_id="^lazygit$"] focus'
    else
        fresh 9; goto_ws 9
        open Super+F10 $PHOTOCRAFT;  sleep 2
        open Super+Shift+h htop
        open Super+Shift+m mc
        open Super+F8 cava
        key Super+Up;                sleep 0.5
        open Super+F7 lazygit
        key Super+Left;              sleep 0.5
        open_vim
        key Super+Right;             sleep 0.5
        [[ $(focused_app) == lazygit ]] || die "on 9 the focus is not on lazygit"
    fi
    read -r x y < <(center lazygit)
    pointer_set "$x" "$y"
}

clip_5a() { # scatter.webp: a click on htop, then the number of lazygit
    local n
    setup_5
    clip_begin scatter
    sleep 1
    key Super+F3;                sleep 1.5
    glide_to $PHOTOCRAFT 700;    sleep 0.3
    glide_to mc 700;             sleep 0.3
    glide_to cava 700;           sleep 0.3
    glide_to htop 700;           sleep 0.4
    click;                       sleep 1.5
    key Super+F3;                sleep 1.5
    n=$(jq --arg id "$(con_id lazygit)" '[.decor[].id | tostring] | index($id) + 1' "$SCATTER_JSON")
    ((n >= 1 && n <= 9)) || die "cannot find the number of lazygit in $SCATTER_JSON"
    key "$n";                    sleep 1.5
    clip_end
    read -r CX CY < <(center lazygit)   # the scatter has moved the pointer there
}

clip_5b() { # scatter-grid.webp
    setup_5
    clip_begin scatter-grid
    sleep 1
    key Super+F6;                sleep 2.5
    key Super+F6;                sleep 1
    clip_end
}

clip_6() { # firefox-rules.webp: the rule on the title must already be in the file
    local ff
    ff=$(tree | jq -r --arg re "$FIREFOX_RE" '
        .. | objects | select(.type == "workspace" and (.name | test("^2(:|$)")))
        | first(.. | objects | select(.app_id? // "" | test($re))) | .id')
    [[ -n $ff ]] || die "no Firefox on workspace 2"
    fresh 6
    goto_ws 2
    swaymsg -q "[con_id=$ff] focus"; sleep 0.5

    clip_begin firefox-rules
    sleep 1
    key Ctrl+n;                  sleep 1.5
    ydo type -d 60 -H 30 github.com/pdonadeo/swayvane
    sleep 0.5
    key Enter
    local i
    for ((i = 0; i < 150; i++)); do [[ -n $(windows_on 6) ]] && break; sleep 0.1; done
    [[ -n $(windows_on 6) ]] || log "the window did not reach 6: check the rule"
    sleep 2
    clip_end
    fresh 6
}

# ── Setup and cleanup ─────────────────────────────────────────────────────────

YDO_PID='' OVERLAY_STARTED='' DND_WAS='' START_WS=''

cleanup() {
    local rc=$?
    release_modifiers
    rec_stop
    if [[ $rc -eq 0 ]]; then
        local n
        for n in "${WORKSPACES[@]}"; do fresh "$n" || true; done
    else
        log "interrupted: the windows stay on workspaces ${WORKSPACES[*]}"
    fi
    [[ -n $OVERLAY_STARTED ]] && "$OVERLAY_SCRIPT"
    [[ $DND_WAS == false ]] && swaync-client --dnd-off > /dev/null
    [[ -n $YDO_PID ]] && { kill "$YDO_PID" 2> /dev/null; rm -f "$YDOTOOL_SOCKET"; }
    [[ -n $START_WS ]] && swaymsg -q "workspace number $START_WS"
    exit $rc
}

# The workspaces each clip uses.
declare -A CLIP_WS=([1]="7 8" [2]=7 [3]=7 [4]=8 [5a]=9 [5b]=9 [6]=6)

main() {
    local -a clips=("$@")
    ((${#clips[@]})) || clips=(1 2 3 4 5a 5b)

    local c n i
    local -a ws
    WORKSPACES=()
    for c in "${clips[@]}"; do
        [[ -n ${CLIP_WS[$c]:-} ]] || die "unknown clip: $c (valid: 1 2 3 4 5a 5b 6)"
        read -ra ws <<< "${CLIP_WS[$c]}"
        WORKSPACES+=("${ws[@]}")
    done
    mapfile -t WORKSPACES < <(printf '%s\n' "${WORKSPACES[@]}" | sort -u)

    for c in ydotool ydotoold jq swaync-client "$SCREENCAST"; do
        command -v $c > /dev/null || die "missing $c"
    done
    pgrep -x swayvane > /dev/null || die "swayvane is not running"
    [[ -n ${NO_REC:-} || -z $(gsr_pid) ]] \
        || die "gpu-screen-recorder is already recording: stop it first (the script starts and stops it for each clip)"
    for c in "${WORKSPACES[@]}"; do
        [[ -z $(windows_on "$c") ]] || die "workspace $c must be empty"
    done

    START_WS=$(swaymsg -t get_workspaces | jq -r '.[] | select(.focused) | .num')
    trap cleanup EXIT
    trap 'exit 130' INT TERM
    # With set -e a failing command ends the script without a word.
    trap 'log "error at line $LINENO: $BASH_COMMAND"' ERR

    if ! pgrep -u "$(id -u)" -x ydotoold > /dev/null; then
        rm -f "$YDOTOOL_SOCKET"   # ydotoold does not remove it when killed
        ydotoold --socket-path="$YDOTOOL_SOCKET" --socket-own="$(id -u):$(id -g)" > /dev/null 2>&1 &
        YDO_PID=$!
        sleep 1.5   # Sway needs to notice the new devices
    fi
    ydotool mousemove -- 0 0 > /dev/null 2>&1 \
        || die "ydotool cannot talk to ydotoold ($YDOTOOL_SOCKET)"
    DND_WAS=$(swaync-client --get-dnd)
    swaync-client --dnd-on > /dev/null
    if ! pgrep -x wl-showkeys > /dev/null; then
        "$OVERLAY_SCRIPT"
        OVERLAY_STARTED=1
    fi

    log "clips: ${clips[*]} — hands off the mouse and keyboard"
    for ((i = 0; i < ${#clips[@]}; i++)); do
        c=${clips[i]}
        ((i == 0)) || sleep "$BETWEEN"
        "clip_$c"
        # Each clip closes its windows as soon as it ends, so the next one
        # really opens them again (PhotoCraft keeps a single instance: run
        # again, it hands the file to the open one instead of opening a
        # window). Except when the next one picks up where this one left off.
        case "$c ${clips[i + 1]:-}" in
            "2 3" | "5a 5b") ;;
            *) read -ra ws <<< "${CLIP_WS[$c]}"; for n in "${ws[@]}"; do fresh "$n"; done ;;
        esac
    done
    log "done"
}

main "$@"
