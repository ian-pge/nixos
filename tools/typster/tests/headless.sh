#!/usr/bin/env bash
# Runs typster in a headless sway and saves screenshots of it. The compositor
# has no window on the desktop and no input device of its own: nothing typed
# on the desktop reaches it, nothing typed here reaches the desktop, and the
# screenshots never show the desktop. It gets its own runtime directory and
# no D-Bus session, so the typster under test only sees the relays started
# here.
#
#   tests/headless.sh TYPSTER FILE OUTDIR [STEP...]
#
# A screenshot of the first frame is saved as OUTDIR/00.png, then one after
# each STEP (01.png, 02.png, ...):
#   "j j j", "ctrl-d"     keystrokes in GPUI's notation, typed one by one
#   text:WORDS            WORDS typed as text, for the comment and search fields
#   pointer:COMMANDS      the mouse, driven by examples/pointer ("click X Y",
#                         "drag X1 Y1 X2 Y2 ...", "move X Y"), in pixels
#   ctrl-click:X Y        a click with Ctrl held
#   open:PATH             Zed opens PATH: its text goes through a typster relay
#   edit:PATH:SED         Zed's text of PATH changes by the sed script SED
#                         (a whole new text, as Zed sends on some edits)
#   save:PATH             Zed saves PATH (ctrl-s)
#   @COMMAND              COMMAND runs in the session, with $TYPSTER and $FILE
#   wait:SECONDS          no screenshot, just time
# The editor typster opens (ctrl+click, Enter) is a stand-in that writes its
# arguments to OUTDIR/editor.log. typster's log is OUTDIR/typster.log.
#
# Run it from the Rust dev shell, which provides sway, grim, wtype and jq and
# the libraries typster loads at run time. HEADLESS_SIZE sets the output size
# (1000x1200), HEADLESS_SCALE its scale (1), HEADLESS_SETTLE the delay before
# each screenshot (0.6 seconds), HEADLESS_POINTER the mouse program
# (examples/pointer next to TYPSTER, as cargo builds it).
set -euo pipefail

if (($# < 3)); then
    sed -n '2,31p' "$0"
    exit 2
fi
typster=$(realpath "$1")
file=$(realpath "$2")
outdir=$(realpath -m "$3")
shift 3
mkdir -p "$outdir"
rm -f "$outdir"/*.png "$outdir/editor.log"

runtime=$(mktemp -d /tmp/typster-headless-XXXXXX)
chmod 700 "$runtime"
typster_pid=

# Ends every process of the session, whatever started it: sway runs under
# dbus-run-session, typster starts editors and viewers, and the input devices
# sleep without noticing that sway is gone. All of them were given the
# session's runtime directory.
end_session() {
    local signal pids
    for signal in TERM TERM KILL; do
        mapfile -t pids < <(grep -lzxF "XDG_RUNTIME_DIR=$runtime" /proc/[0-9]*/environ \
            2>/dev/null | cut -d/ -f3)
        ((${#pids[@]})) || break
        kill -s "$signal" "${pids[@]}" 2>/dev/null || true
        sleep 0.3
    done
    rm -rf "$runtime"
}
cleanup() {
    { exec 3>&-; } 2>/dev/null || true
    end_session
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
# The session also ends if this script is killed outright.
script=$$
(
    trap '' INT TERM HUP
    while kill -0 "$script" 2>/dev/null; do
        sleep 1
    done
    end_session
) </dev/null >/dev/null 2>&1 &

size=${HEADLESS_SIZE:-1000x1200}
cat >"$runtime/sway.conf" <<EOF
output HEADLESS-1 resolution $size position 0 0 scale ${HEADLESS_SCALE:-1}
default_border none
default_floating_border none
focus_follows_mouse no
EOF

# Everything that could lead to the desktop's session is left out.
session() {
    env -u WAYLAND_DISPLAY -u DISPLAY -u DBUS_SESSION_BUS_ADDRESS -u SWAYSOCK \
        -u HYPRLAND_INSTANCE_SIGNATURE -u NOTIFY_SOCKET \
        XDG_RUNTIME_DIR="$runtime" "$@"
}

session WLR_BACKENDS=headless WLR_RENDERER="${HEADLESS_RENDERER:-gles2}" \
    sway --config "$runtime/sway.conf" </dev/null >"$runtime/sway.log" 2>&1 &

inside() {
    session WAYLAND_DISPLAY="$display" SWAYSOCK="$swaysock" "$@"
}

wait_for() {
    local description=$1
    shift
    for _ in $(seq 200); do
        if "$@" 2>/dev/null; then
            return 0
        fi
        sleep 0.05
    done
    echo "timeout: $description" >&2
    return 1
}

compositor_ready() {
    local entry
    display='' swaysock=''
    for entry in "$runtime"/wayland-[0-9]*; do
        [[ -S $entry ]] && display=${entry##*/} && break
    done
    for entry in "$runtime"/sway-ipc.*.sock; do
        [[ -S $entry ]] && swaysock=$entry && break
    done
    [[ -n $display && -n $swaysock ]] && inside swaymsg -t get_outputs >/dev/null
}
wait_for "headless sway" compositor_ready || { cat "$runtime/sway.log" >&2; exit 1; }
read -r width height < <(inside swaymsg -t get_outputs -r |
    jq -r '.[0] | "\(.rect.width) \(.rect.height)"')
pointer=${HEADLESS_POINTER:-$(dirname "$typster")/examples/pointer}
pointer=$(realpath "$pointer")

# A mouse and a keyboard that stay for the whole session: the seat has a
# pointer and a keyboard before typster starts, so that typster listens to
# them, and the clicks and keys sent later through other virtual devices
# reach it.
inside "$pointer" "$width" "$height" move $((width / 2)) $((height / 2)) wait 86400000 \
    </dev/null >/dev/null 2>&1 &
inside wtype -s 86400000 </dev/null >/dev/null 2>&1 &

# The editor typster opens.
cat >"$runtime/editor" <<EOF
#!/bin/sh
echo "\$@" >>"$outdir/editor.log"
EOF
chmod +x "$runtime/editor"

# A relay as Zed's Typst extension starts it, in front of a language server
# that reads everything and answers nothing.
cat >"$runtime/tinymist" <<'EOF'
#!/bin/sh
exec cat >/dev/null
EOF
chmod +x "$runtime/tinymist"
mkfifo "$runtime/lsp"
inside TYPSTER_TINYMIST="$runtime/tinymist" "$typster" relay lsp \
    <"$runtime/lsp" >/dev/null 2>"$outdir/relay.log" &
exec 3>"$runtime/lsp"

declare -A versions=() texts=()
opened=0
lsp_send() {
    local body=$1
    printf 'Content-Length: %d\r\n\r\n%s' "$(printf '%s' "$body" | wc -c)" "$body" >&3
}
uri_of() {
    printf 'file://%s' "$(realpath "$1")"
}
lsp_open() {
    local path text
    path=$(realpath "$1")
    opened=$((opened + 1))
    text="$runtime/text-$opened"
    cp "$path" "$text"
    texts[$path]=$text
    versions[$path]=1
    lsp_send "$(jq -cn --arg uri "$(uri_of "$path")" --rawfile text "$text" \
        '{jsonrpc: "2.0", method: "textDocument/didOpen", params: {textDocument:
          {uri: $uri, languageId: "typst", version: 1, text: $text}}}')"
}
lsp_edit() {
    local path=$1 script=$2
    path=$(realpath "$path")
    [[ -n ${texts[$path]:-} ]] || lsp_open "$path"
    sed -i -e "$script" "${texts[$path]}"
    versions[$path]=$((versions[$path] + 1))
    lsp_send "$(jq -cn --arg uri "$(uri_of "$path")" --argjson version "${versions[$path]}" \
        --rawfile text "${texts[$path]}" \
        '{jsonrpc: "2.0", method: "textDocument/didChange", params: {textDocument:
          {uri: $uri, version: $version}, contentChanges: [{text: $text}]}}')"
}

inside RUST_LOG="${RUST_LOG:-typster=debug}" "$typster" "$file" --editor "$runtime/editor" \
    --no-pdf </dev/null >"$outdir/typster.log" 2>&1 &
typster_pid=$!

typster_mapped() {
    kill -0 "$typster_pid" &&
        inside swaymsg -t get_tree -r |
        jq -e '[.. | objects | select(.app_id? == "typster" and .visible == true)] | length > 0' \
            >/dev/null
}
if ! wait_for "typster window" typster_mapped; then
    cat "$outdir/typster.log" >&2
    exit 1
fi
inside swaymsg '[app_id="typster"] focus' >/dev/null

shot=0
screenshot() {
    sleep "${HEADLESS_SETTLE:-0.6}"
    local out
    out=$(printf '%s/%02d.png' "$outdir" "$shot")
    inside grim "$out"
    echo "$out"
    shot=$((shot + 1))
}

# Types one keystroke written like GPUI bindings ("ctrl-d", "shift-g", "+").
# Each one is a separate wtype call: wtype joins its text arguments with
# spaces, which would type extra spaces between keys.
press() {
    local keystroke=$1 key modifiers=()
    if [[ $keystroke == - ]]; then
        key=-
        keystroke=
    elif [[ $keystroke == *-- ]]; then
        key=-
        keystroke=${keystroke%--}
    else
        key=${keystroke##*-}
        [[ $keystroke == *-* ]] && keystroke=${keystroke%-*} || keystroke=
    fi
    if [[ -n $keystroke ]]; then
        IFS=- read -r -a modifiers <<<"$keystroke"
    fi
    case $key in
        +) key=plus ;;
        -) key=minus ;;
        =) key=equal ;;
        /) key=slash ;;
        [[]) key=bracketleft ;;
        []]) key=bracketright ;;
        $) key=dollar ;;
        ^) key=asciicircum ;;
        enter) key=Return ;;
        escape) key=Escape ;;
        tab) key=Tab ;;
        space) key=space ;;
        backspace) key=BackSpace ;;
        delete) key=Delete ;;
        up | down | left | right | home | end) key=${key^} ;;
        pagedown) key=Next ;;
        pageup) key=Prior ;;
    esac
    local arguments=()
    for modifier in "${modifiers[@]}"; do
        arguments+=(-M "${modifier/super/logo}")
    done
    arguments+=(-k "$key")
    for modifier in "${modifiers[@]}"; do
        arguments+=(-m "${modifier/super/logo}")
    done
    inside wtype "${arguments[@]}"
}

screenshot
for step in "$@"; do
    case $step in
        @*)
            inside env TYPSTER="$typster" FILE="$file" sh -c "${step#@}"
            ;;
        text:*)
            inside wtype -- "${step#text:}"
            ;;
        pointer:*)
            # shellcheck disable=SC2086 # the commands are words
            inside "$pointer" "$width" "$height" ${step#pointer:}
            ;;
        ctrl-click:*)
            inside wtype -M ctrl -s 700 -m ctrl &
            sleep 0.25
            # shellcheck disable=SC2086
            inside "$pointer" "$width" "$height" click ${step#ctrl-click:}
            wait $!
            ;;
        open:*)
            lsp_open "${step#open:}"
            ;;
        edit:*)
            rest=${step#edit:}
            lsp_edit "${rest%%:*}" "${rest#*:}"
            ;;
        save:*)
            path=$(realpath "${step#save:}")
            lsp_send "$(jq -cn --arg uri "$(uri_of "$path")" \
                '{jsonrpc: "2.0", method: "textDocument/didSave", params: {textDocument: {uri: $uri}}}')"
            ;;
        wait:*)
            sleep "${step#wait:}"
            continue
            ;;
        *)
            for keystroke in $step; do
                press "$keystroke"
                sleep 0.05
            done
            ;;
    esac
    screenshot
done

if ! kill -0 "$typster_pid" 2>/dev/null; then
    echo "typster exited early" >&2
    cat "$outdir/typster.log" >&2
    exit 1
fi
