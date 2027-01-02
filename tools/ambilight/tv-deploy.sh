#!/usr/bin/env bash
# Deploy the ambilight pipeline to a rooted Hisense VIDAA TV over SSH.
#
# Works on any alvidaa-rooted TV with the tvtools BusyBox staged (default
# /var/local/tvtools/busybox) and a key-only root SSH listener. No SFTP is
# needed: binaries travel as base64 over the SSH command channel with an
# md5 read-back check.
#
# Two ways to run the lights, chosen with --run-mode:
#   app      the Go app (settings page on $BIND:8871 - LAN reachable; screen/music
#            modes, music needs audio-levels built and uploaded)
#   renderer the capture->renderer pipe (hui-capture | alvidaa-ambilight),
#            supports --offset/--reverse/--gamma exactly like the renderer
#
# Usage:
#   tools/ambilight/tv-deploy.sh [options] TOP RIGHT BOTTOM LEFT
#     TOP RIGHT BOTTOM LEFT   LEDs per side, clockwise from the top-left
#
# Options (environment variables in parentheses; defaults are a convenience,
# every value can be overridden and nothing about one specific TV is baked in):
#   --tv IP            TV address            (TV_HOST, required)
#   --dest IP          WLED/ESP controller   (DEST,   required)
#   --port N           DRGB UDP port         (PORT,   default 21324)
#   --ssh-port N       root SSH port         (SSH_PORT, default 2222)
#   --key FILE         SSH private key       (KEY, default ~/.cache/tvtools-build/tv_root_ed25519)
#   --busybox PATH     BusyBox on the TV     (BUSYBOX, default /var/local/tvtools/busybox)
#   --app-dir DIR      install directory     (APP_DIR, default /var/local/ambilight)
#   --hook FILE        boot hook             (HOOK, default /var/local/otaTest.sh)
#   --run-mode M       app | renderer        (RUN_MODE, default app)
#   --offset N         renderer: strip rotation (OFFSET)
#   --reverse          renderer: mirror the order (REVERSE=1)
#   --gamma G          renderer: gamma 0..4  (GAMMA, default 1)
#   --size WxH         capture size          (CAPTURE_SIZE, default 160x90)
#   --capture-args A   extra hui-capture args, e.g. "--type 16" (CAPTURE_ARGS)
#   --skip-build       do not build, require the binaries to exist already
#
# Commands (instead of a deployment):
#   --status           show what is installed and running
#   --stop             stop the lights and the app, leave the files
#   --disable          stop + set the kill-switch (no autostart at boot)
#   --enable           clear the kill-switch and start again
#   --uninstall        stop, remove the hook block and the install directory
#
# Examples:
#   TV_HOST=192.0.2.9 DEST=192.0.2.10 tools/ambilight/tv-deploy.sh 42 25 44 25
#   TV_HOST=192.0.2.9 DEST=192.0.2.10 tools/ambilight/tv-deploy.sh --run-mode renderer --offset 67 --reverse --gamma 1.5 42 25 44 25
# (192.0.2.x are TEST-NET placeholders; the WLED address must be an IPv4.)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=${AMBILIGHT_BUILD_DIR:-"$repo/firmware/ambilight"}

TV_HOST=${TV_HOST:-}
DEST=${DEST:-}
PORT=${PORT:-21324}
SSH_PORT=${SSH_PORT:-2222}
KEY=${KEY:-$HOME/.cache/tvtools-build/tv_root_ed25519}
BUSYBOX=${BUSYBOX:-/var/local/tvtools/busybox}
APP_DIR=${APP_DIR:-/var/local/ambilight}
HOOK=${HOOK:-/var/local/otaTest.sh}
RUN_MODE=${RUN_MODE:-app}
OFFSET=${OFFSET:-0}
REVERSE=${REVERSE:-0}
GAMMA=${GAMMA:-1}
CAPTURE_SIZE=${CAPTURE_SIZE:-160x90}
CAPTURE_ARGS=${CAPTURE_ARGS:-}
SKIP_BUILD=${SKIP_BUILD:-0}
command= sides=()

die() { echo "tv-deploy.sh: $*" >&2; exit 1; }
usage() { sed -n '2,50p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

is_uint() { case "$1" in ''|*[!0-9]*) return 1;; esac; }

# Dotted quad check, then leading zeros stripped (092 -> 92): the Go app's
# parser rejects leading zeros, and config_json() splices $DEST into JSON
# verbatim, so an unnormalised or non-numeric value must never reach it
# (--port abc would otherwise write invalid JSON and the app would
# silently fall back to its serial defaults, losing the deployment).
valid_ipv4() {
    case "$1" in *[!0-9.]*|'') return 1;; esac
    local o1 o2 o3 o4 rest o
    IFS=. read -r o1 o2 o3 o4 rest <<< "$1"
    [ -z "${rest:-}" ] || return 1
    for o in "$o1" "$o2" "$o3" "$o4"; do
        is_uint "$o" && [ ${#o} -le 3 ] && [ $((10#$o)) -le 255 ] || return 1
    done
}
normalize_ipv4() {
    local o1 o2 o3 o4
    IFS=. read -r o1 o2 o3 o4 <<< "$1"
    echo "$((10#$o1)).$((10#$o2)).$((10#$o3)).$((10#$o4))"
}
# Same shape of hostname the app accepts (app/config.go validWLEDHost):
# labels of letters/digits/hyphens, and a digits-and-dots string is a
# mistyped IP, not a hostname.
valid_hostname() {
    local h=$1 label last
    case "$h" in ''|.*|*.|*..*|*[!A-Za-z0-9.-]*) return 1;; esac
    [ ${#h} -le 253 ] || return 1
    case "$h" in *[!0-9.]*) ;; *) return 1;; esac
    last=${h##*.}
    case "$last" in ''|*[!0-9]*) ;; *) return 1;; esac
    while [ -n "$h" ]; do
        case "$h" in *.*) label=${h%%.*}; h=${h#*.} ;; *) label=$h; h="" ;; esac
        [ -n "$label" ] && [ ${#label} -le 63 ] || return 1
        case "$label" in -*|*-) return 1;; esac
    done
}

while [ $# -gt 0 ]; do
    case "$1" in
    --help|-h) usage 0 ;;
    --status|--stop|--disable|--enable|--uninstall) command=$1; shift ;;
    --tv) TV_HOST=$2; shift 2 ;;
    --dest) DEST=$2; shift 2 ;;
    --port) PORT=$2; shift 2 ;;
    --ssh-port) SSH_PORT=$2; shift 2 ;;
    --key) KEY=$2; shift 2 ;;
    --busybox) BUSYBOX=$2; shift 2 ;;
    --app-dir) APP_DIR=$2; shift 2 ;;
    --hook) HOOK=$2; shift 2 ;;
    --run-mode) RUN_MODE=$2; shift 2 ;;
    --offset) OFFSET=$2; shift 2 ;;
    --reverse) REVERSE=1; shift ;;
    --gamma) GAMMA=$2; shift 2 ;;
    --size) CAPTURE_SIZE=$2; shift 2 ;;
    --capture-args) CAPTURE_ARGS=$2; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    -*) die "unknown option: $1 (see --help)" ;;
    *) sides+=("$1"); shift ;;
    esac
done

# --auto picks the first working capture type; never add it on top of an
# explicit --type from the user (hui-capture would override it with --auto).
# Computed after the argument loop: --capture-args read here is the CLI one.
AUTO_ARGS=$CAPTURE_ARGS
case " $CAPTURE_ARGS " in *" --type "*) ;; *) AUTO_ARGS="$CAPTURE_ARGS --auto" ;; esac

case "$RUN_MODE" in app|renderer) ;; *) die "--run-mode must be app or renderer" ;; esac
case "$command" in
"") [ -n "$TV_HOST" ] || die "--tv (TV_HOST) is required for a deployment"
    [ -n "$DEST" ] || die "--dest (DEST) is required for a deployment"
    [ ${#sides[@]} -eq 4 ] || die "need four side counts: TOP RIGHT BOTTOM LEFT (see --help)"
    for n in "${sides[@]}"; do case "$n" in ''|*[!0-9]*) die "side count '$n' is not a number";; esac; done
    for i in 0 1 2 3; do sides[$i]=$((10#${sides[$i]})); done # JSON has no octal: 08 must not reach config_json
    [ "$((sides[0]+sides[1]+sides[2]+sides[3]))" -gt 0 ] || die "the four sides add up to zero LEDs"
    # Everything spliced into the generated config.json / run.sh below is
    # validated (and normalised) here, on the host, before anything is
    # uploaded: a bad value would otherwise produce invalid JSON, a
    # supervisor loop dying on a usage error every two seconds, or a
    # silently wrong capture size.
    is_uint "$PORT" && [ $((10#$PORT)) -ge 1 ] && [ $((10#$PORT)) -le 65535 ] || die "--port must be 1..65535"
    PORT=$((10#$PORT))
    is_uint "$SSH_PORT" && [ $((10#$SSH_PORT)) -ge 1 ] && [ $((10#$SSH_PORT)) -le 65535 ] || die "--ssh-port must be 1..65535"
    SSH_PORT=$((10#$SSH_PORT))
    is_uint "$OFFSET" && [ $((10#$OFFSET)) -le 490 ] || die "--offset must be 0..490"
    OFFSET=$((10#$OFFSET))
    case "$GAMMA" in ''|*[!0-9.]*|.*|*.|*.*.*) die "--gamma must be a number such as 1.5";; esac
    awk -v g="$GAMMA" 'BEGIN { exit !(g > 0 && g <= 4) }' || die "--gamma must be > 0 and <= 4"
    case "$CAPTURE_SIZE" in *x*) ;; *) die "--size must be WxH, e.g. 160x90";; esac
    cw=${CAPTURE_SIZE%%x*} ch=${CAPTURE_SIZE#*x}
    is_uint "$cw" && is_uint "$ch" || die "--size must be WxH with numeric sides"
    [ $((10#$cw)) -ge 1 ] && [ $((10#$ch)) -ge 1 ] || die "--size sides must be at least 1"
    # hui-capture writes into a fixed 8 MiB BGRA buffer (4 bytes/pixel).
    [ $((10#$cw * 10#$ch)) -le 2097152 ] || die "--size $CAPTURE_SIZE exceeds the capture buffer (max 2097152 pixels)"
    CAPTURE_SIZE="$((10#$cw))x$((10#$ch))"
    if valid_ipv4 "$DEST"; then
        DEST=$(normalize_ipv4 "$DEST")
    elif [ "$RUN_MODE" = app ] && valid_hostname "$DEST"; then
        : # the Go app resolves hostnames; the renderer does not
    elif [ "$RUN_MODE" = renderer ]; then
        die "--dest must be an IPv4 address for --run-mode renderer"
    else
        die "--dest must be an IPv4 address or a hostname"
    fi
    ;;
esac
[ -f "$KEY" ] || die "SSH key not found: $KEY (set --key or KEY)"
B=$BUSYBOX # expanded into every remote command below

ssh_opts=(-q -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -p "$SSH_PORT" -i "$KEY")
tv() { ssh "${ssh_opts[@]}" "root@$TV_HOST" "$1"; }
tv_stdin() { ssh "${ssh_opts[@]}" "root@$TV_HOST" "$1"; } # reads the script's stdin

md5_of() { if command -v md5sum >/dev/null; then md5sum < "$1" | cut -d' ' -f1; else busybox md5sum < "$1" | cut -d' ' -f1; fi; }

# put <local file> <remote path> <mode>: base64 over SSH, md5 read-back check.
put() {
    local sum remote=$2 mode=$3 got
    sum=$(md5_of "$1")
    base64 "$1" | tv_stdin "$B base64 -d > '$remote.new'"
    got=$(tv "$B md5sum '$remote.new' | $B cut -d' ' -f1")
    [ "$got" = "$sum" ] || die "md5 mismatch uploading $remote (got $got, want $sum)"
    tv "chmod $mode '$remote.new' && mv '$remote.new' '$remote'"
    echo "uploaded $remote (md5 $sum verified)"
}

build() {
    if [ "$SKIP_BUILD" != 1 ]; then
        echo "== building (host + ARM) =="
        "$here/build.sh" >&2 || die "build.sh failed"
        if command -v go >/dev/null || [ -n "${GO:-}" ]; then
            GO=${GO:-go}
            (cd "$here/app" && "$GO" test . && CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 "$GO" \
                build -trimpath -ldflags='-s -w' -o "$out/ambilight-app-arm" .) || die "Go app build failed"
        else
            echo "warning: no Go toolchain found, the app binary is not rebuilt" >&2
        fi
    fi
    for f in hui-capture alvidaa-ambilight; do
        [ -s "$out/$f" ] || die "missing $out/$f (run without --skip-build)"
    done
}

config_json() { # writes the app settings for this deployment to stdout
    cat <<EOF
{
  "on": true,
  "output": "wled",
  "wledIp": "$DEST",
  "wledPort": $PORT,
  "mode": "screen",
  "color": "#ffa050",
  "brightness": 60,
  "saturation": 120,
  "smoothing": 60,
  "sides": [
    {"count": ${sides[0]}, "on": true},
    {"count": ${sides[1]}, "on": true},
    {"count": ${sides[2]}, "on": true},
    {"count": ${sides[3]}, "on": true}
  ],
  "corner": "tl",
  "clockwise": true
}
EOF
}

run_sh() { # the supervisor script, written to $APP_DIR/run.sh
    local w=${CAPTURE_SIZE%%x*} h=${CAPTURE_SIZE#*x} rev=""
    [ "$REVERSE" = 1 ] && rev="--reverse"
    cat <<EOF
#!/bin/sh
# ALVIDAA ambilight supervisor, installed by tools/ambilight/tv-deploy.sh.
APP=$APP_DIR
DEST=$DEST
PORT=$PORT
MODE=$RUN_MODE
B=$BUSYBOX
LOG=$APP_DIR/run.log
LD_LIBRARY_PATH=/usr/local/lib:/vendor/lib/utopia:/vendor/lib:/basic/lib:/usr/lib:/system/lib
export LD_LIBRARY_PATH
cd \$APP || exit 1
while :; do
    [ -f "\$LOG" ] && [ "\$("\$B" wc -c < "\$LOG" 2>/dev/null || echo 0)" -ge 65536 ] && "\$B" mv -f "\$LOG" "\$LOG.previous"
    [ -f \$APP/disabled ] && { sleep 5; continue; }
    case \$MODE in
    renderer)
        # The pipeline breaks after the | operator, which sh allows across
        # a newline. No backslash continuations here: this text is expanded
        # through an unquoted heredoc, where a trailing backslash is eaten
        # or doubled depending on the shell, mangling the generated script.
        \$APP/hui-capture $AUTO_ARGS --stream 0 2>> \$LOG |
            \$APP/alvidaa-ambilight --raw $w $h ${sides[0]} ${sides[1]} ${sides[2]} ${sides[3]} \$DEST \$PORT --offset $OFFSET $rev --gamma $GAMMA 2>> \$LOG
        echo "renderer pipeline exited, restarting" >> \$LOG
        ;;
    app)
        BIND=\$([ -f \$APP/config.bind ] && \$B cat \$APP/config.bind)
        [ -n "\$BIND" ] || BIND=0.0.0.0
        AMBILIGHT_SUPERVISOR=1 \$APP/ambilight-app-arm --addr "\$BIND:8871" --config \$APP/config.json --capture \$APP/hui-capture --capture-args "$AUTO_ARGS" >> \$LOG 2>&1
        [ \$? -ne 0 ] && \$APP/ambilight-app-arm --addr 127.0.0.1:8871 --config \$APP/config.json --capture \$APP/hui-capture --capture-args "$AUTO_ARGS" >> \$LOG 2>&1
        echo "app exited, restarting" >> \$LOG
        ;;
    esac
    sleep 2
done
EOF
}

hook_block() {
    cat <<EOF
# BEGIN ALVIDAA_AMBILIGHT
if [ -x $APP_DIR/run.sh ] && [ ! -f $APP_DIR/disabled ]; then
    $B setsid $B sh $APP_DIR/run.sh </dev/null >/dev/null 2>&1 &
fi
# END ALVIDAA_AMBILIGHT
EOF
}

stop_tv() {
    # BusyBox ps may lack -o; probe it once and pick the working syntax so the
    # kill loop can never silently degrade into a no-op (duplicated processes).
    if tv "\$B ps -o pid,args >/dev/null 2>&1"; then
        tv "for p in \$(\$B ps -o pid,args | \$B grep -E '$APP_DIR/run.sh|ambilight-app-arm|alvidaa-ambilight' | \$B grep -v grep | \$B awk '{print \$1}'); do kill \$p 2>/dev/null; done; true"
    else
        tv "for p in \$(\$B ps w | \$B grep -E '$APP_DIR/run.sh|ambilight-app-arm|alvidaa-ambilight' | \$B grep -v grep | \$B awk '{print \$1}'); do kill \$p 2>/dev/null; done; true"
    fi
}

case "$command" in
--status)
    tv "$B ls -l $APP_DIR 2>/dev/null; $B grep -c 'BEGIN ALVIDAA_AMBILIGHT' $HOOK 2>/dev/null; [ -f $APP_DIR/disabled ] && echo 'kill-switch ON' || echo 'kill-switch off'; $B ps w | $B grep -E 'run.sh|ambilight' | $B grep -v grep; $B tail -n 15 $APP_DIR/run.log 2>/dev/null; true"
    exit 0 ;;
--stop) stop_tv; echo stopped; exit 0 ;;
--disable) stop_tv; tv "touch $APP_DIR/disabled"; echo "disabled (kill-switch $APP_DIR/disabled)"; exit 0 ;;
--enable) tv "rm -f $APP_DIR/disabled; $B setsid $B sh $APP_DIR/run.sh </dev/null >/dev/null 2>&1 &"; echo enabled; exit 0 ;;
--uninstall)
    stop_tv
    tv "H=$HOOK; N=\$H.new-alvidaa
        if [ -f \$H ] && $B grep -q 'BEGIN ALVIDAA_AMBILIGHT' \$H; then
            $B sed '/^# BEGIN ALVIDAA_AMBILIGHT/,/^# END ALVIDAA_AMBILIGHT/d' \$H > \$N
            $B sh -n \$N && mv \$N \$H && echo 'hook block removed'
        else echo 'no hook block found'; fi
        rm -rf $APP_DIR; sync"
    exit 0 ;;
esac

build

echo "== connecting to $TV_HOST:$SSH_PORT =="
tv "$B echo root-ok" || die "cannot reach root SSH on $TV_HOST:$SSH_PORT (is the TV on?)"
tv "[ -x $B ]" || die "BusyBox not found at $BUSYBOX (set --busybox)"

echo "== installing files to $APP_DIR =="
tv "mkdir -p $APP_DIR"
put "$out/hui-capture" "$APP_DIR/hui-capture" 755
put "$out/alvidaa-ambilight" "$APP_DIR/alvidaa-ambilight" 755
# music mode needs the loudness probe; without it the app falls back to the
# fixed colour whenever the sound-driven mode has no data.
if [ -s "$out/audio-levels" ]; then
    put "$out/audio-levels" "$APP_DIR/audio-levels" 755
else
    echo "note: audio-levels missing; music mode will not have loudness data" >&2
fi
if [ -s "$out/ambilight-app-arm" ]; then
    put "$out/ambilight-app-arm" "$APP_DIR/ambilight-app-arm" 755
else
    echo "warning: no Go app binary, --run-mode app would not work" >&2
fi
run_sh > "$out/run.sh.generated"
put "$out/run.sh.generated" "$APP_DIR/run.sh" 755
config_json > "$out/config.json.generated"
# The strip layout (sides/corner/clockwise) lives in config-setup.json, which
# newEngine() loads over config.json; write both so a fresh install has a
# consistent layout, but never overwrite either file if the user already
# tuned it from the settings page.
if ! tv "[ -f $APP_DIR/config.json ]"; then
    put "$out/config.json.generated" "$APP_DIR/config.json" 644
else
    echo "keeping existing $APP_DIR/config.json (user tuning)" >&2
fi
if ! tv "[ -f $APP_DIR/config-setup.json ]"; then
    put "$out/config.json.generated" "$APP_DIR/config-setup.json" 644
else
    echo "keeping existing $APP_DIR/config-setup.json (user tuning)" >&2
fi

echo "== planting the boot hook block in $HOOK =="
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
tv "$B base64 $HOOK" > "$work/hook.b64" 2>/dev/null || true
if [ -s "$work/hook.b64" ]; then
    base64 -d "$work/hook.b64" > "$work/hook" 2>/dev/null || die "hook read-back is not base64"
else
    printf '#!/bin/sh\n# ALVIDAA boot hook (created by tools/ambilight/tv-deploy.sh)\n' > "$work/hook"
fi
if grep -q 'BEGIN ALVIDAA_AMBILIGHT' "$work/hook"; then
    sed '/^# BEGIN ALVIDAA_AMBILIGHT/,/^# END ALVIDAA_AMBILIGHT/d' "$work/hook" > "$work/hook.stripped"
else
    cp "$work/hook" "$work/hook.stripped"
fi
{ cat "$work/hook.stripped"; hook_block; } > "$work/hook.new"
sh -n "$work/hook.new" || die "the new hook is not valid shell"
sum=$(md5_of "$work/hook.new")
base64 "$work/hook.new" | tv_stdin "$B base64 -d > '$HOOK.new-alvidaa'"
got=$(tv "$B md5sum '$HOOK.new-alvidaa' | $B cut -d' ' -f1")
[ "$got" = "$sum" ] || die "hook md5 mismatch (got $got, want $sum)"
tv "$B cmp -s '$HOOK.new-alvidaa' '$HOOK' || cp -p '$HOOK' '$HOOK.bak-alvidaa' 2>/dev/null; chmod 755 '$HOOK.new-alvidaa'; mv '$HOOK.new-alvidaa' '$HOOK'; sync"
[ "$(tv "$B grep -c 'BEGIN ALVIDAA_AMBILIGHT' '$HOOK'")" = "1" ] || die "marker not found after install"

echo "== starting =="
stop_tv
tv "rm -f $APP_DIR/disabled; $B setsid $B sh $APP_DIR/run.sh </dev/null >/dev/null 2>&1 &"
sleep 3
tv "$B ps w | $B grep -E 'run.sh|ambilight' | $B grep -v grep; $B tail -n 5 $APP_DIR/run.log 2>/dev/null; true"
echo
echo "Deployed $RUN_MODE pipeline to $TV_HOST:$APP_DIR (DRGB -> $DEST:$PORT)."
echo "Settings page (app mode): ssh -p $SSH_PORT -i $KEY -L 8871:127.0.0.1:8871 root@$TV_HOST"
echo "Stop: $0 --stop   Disable at boot: $0 --disable   Remove: $0 --uninstall"
