#!/bin/bash
# pheme, server side. Routes audio programs to the PC whose mic is forwarded
# over SSH. Each connection forwards its own /run/user/<uid>/pheme-<time>.sock and points the
# link /run/user/<uid>/pheme.sock at it. Needs no root.
# Usage: server.sh install | uninstall
# pheme.ps1 embeds a copy of this file and runs it over SSH; it also works standalone.
set -e
ACTION=${1:-install}
SOCK="/run/user/$(id -u)/pheme.sock"
CONF="$HOME/.config/pheme"
BEGIN='# >>> pheme >>>'
END='# <<< pheme <<<'

strip_block() { [ -f "$1" ] && sed -i "/^$BEGIN\$/,/^$END\$/d" "$1" || true; }

install() {
    mkdir -p "$CONF"
    # Shared memory cannot cross SSH; without this pactl fails with "Expected 1 memfd fd"
    printf 'enable-shm = no\nenable-memfd = no\n' > "$CONF/client.conf"

    cat > "$CONF/env.sh" <<EOF
# Set by pheme: send audio to the PC whose mic is forwarded over SSH
export PULSE_SERVER="unix:$SOCK"
export PULSE_CLIENTCONFIG="$CONF/client.conf"
EOF

    cat > "$CONF/cleanup.sh" <<'EOF'
#!/bin/sh
# Remove per-connection sockets nobody listens on any more (left over after disconnects).
# Sockets of dead sessions the server has not noticed yet stay until it does; they block nothing.
command -v ss >/dev/null 2>&1 || exit 0
for f in /run/user/$(id -u)/pheme-*.sock; do
    [ -S "$f" ] || continue
    ss -xl | grep -qF "$f" || rm -f "$f"
done
EOF

    cat > "$CONF/status.sh" <<'EOF'
#!/bin/sh
# Report the server side of the tunnel as PHEME_* lines (read by pheme.ps1 diag)
S=/run/user/$(id -u)/pheme.sock
. "$HOME/.config/pheme/env.sh"
grep -qF '# >>> pheme >>>' "$HOME/.bashrc" 2>/dev/null && echo PHEME_RC=ok || echo PHEME_RC=missing
command -v pactl >/dev/null 2>&1 && echo PHEME_PACTL=ok || echo PHEME_PACTL=missing
[ -S "$S" ] || { echo "PHEME_TUNNEL=down"; exit 0; }
INFO=$(timeout 5 pactl info 2>/dev/null)
H=$(echo "$INFO" | sed -n 's/^Host Name: //p')
echo "PHEME_TUNNEL=${H:-socket-up-but-no-sound-server}"
echo "PHEME_SOURCE=$(echo "$INFO" | sed -n 's/^Default Source: //p')"
EOF

    cat > "$CONF/test.sh" <<'EOF'
#!/bin/sh
# Countdown, record 5 s from the PC mic, report the peak level, play it back.
# Prints PHEME_* phase markers so the PC can show a countdown and progress bar.
. "$HOME/.config/pheme/env.sh"
S=/run/user/$(id -u)/pheme.sock
[ -S "$S" ] || { echo "PHEME_ERR=the tunnel is down"; exit 1; }
F=$(mktemp); P=$(mktemp)
FMT="--raw --format=s16le --channels=1 --rate=44100"
SEC=88200   # bytes per second: 44100 Hz, 16 bit, mono
echo "PHEME_READY=3"; sleep 3
# Say REC only once audio really flows (opening the stream over the tunnel takes a moment),
# and record by size, 0.5 s past the 5 s bar, so neither the first nor the last word is cut
parecord $FMT --latency-msec=50 2>/dev/null | {
    dd bs=2 count=1 status=none > "$F"
    echo "PHEME_REC=5"
    head -c $((SEC * 11 / 2 - 2)) >> "$F"
}
[ "$(stat -c %s "$F")" -ge "$SEC" ] || { echo "PHEME_ERR=no audio arrived from the PC"; rm -f "$F" "$P"; exit 1; }
PEAK=$(od -An -td2 -v -w2 "$F" | awk '{v = $1 < 0 ? -$1 : $1; if (v > m) m = v} END {print m + 0}')
echo "PHEME_PEAK=$PEAK"
# Pad with silence: a waking output device swallows the first ~0.3 s, and the end needs time to drain
{ head -c $((SEC * 3 / 10)) /dev/zero; cat "$F"; head -c $((SEC / 2)) /dev/zero; } > "$P"
echo "PHEME_PLAY=6"
paplay $FMT < "$P" 2>/dev/null
rm -f "$F" "$P"
echo "PHEME_DONE=1"
EOF
    chmod +x "$CONF"/*.sh

    # Interactive shells (VS Code terminals, Claude sessions) pick up the env
    for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
        [ -f "$rc" ] || [ "$rc" = "$HOME/.bashrc" ] || continue
        strip_block "$rc"
        printf '%s\n[ -f "%s" ] && . "%s"\n%s\n' "$BEGIN" "$CONF/env.sh" "$CONF/env.sh" "$END" >> "$rc"
    done

    # ALSA programs (arecord, some recorders) must go through PulseAudio to honour PULSE_SERVER
    if [ ! -e "$HOME/.asoundrc" ]; then
        printf '%s\npcm.!default { type pulse }\nctl.!default { type pulse }\n%s\n' "$BEGIN" "$END" > "$HOME/.asoundrc"
    elif ! grep -qF "$BEGIN" "$HOME/.asoundrc"; then
        echo "PHEME_WARN=~/.asoundrc exists and was left alone; ALSA-only programs may not use the PC mic"
    fi

    [ -d "/run/user/$(id -u)" ] || echo "PHEME_WARN=/run/user/$(id -u) does not exist; the tunnel socket cannot be created"

    miss=""
    command -v pactl >/dev/null 2>&1 || miss="$miss pulseaudio-utils"
    command -v arecord >/dev/null 2>&1 || miss="$miss alsa-utils"
    plugin=no
    for f in /usr/lib/*/alsa-lib/libasound_module_pcm_pulse.so /usr/lib*/alsa-lib/libasound_module_pcm_pulse.so; do
        [ -e "$f" ] && plugin=yes
    done
    [ "$plugin" = yes ] || miss="$miss libasound2-plugins"
    echo "PHEME_UID=$(id -u)"
    echo "PHEME_MISSING=$miss"
}

uninstall() {
    strip_block "$HOME/.bashrc"
    strip_block "$HOME/.zshrc"
    grep -qF "$BEGIN" "$HOME/.asoundrc" 2>/dev/null && rm -f "$HOME/.asoundrc"
    rm -rf "$CONF"
    rm -f "$SOCK" /run/user/$(id -u)/pheme-*.sock
    echo "PHEME_UNINSTALLED=1"
}

case "$ACTION" in
    install) install ;;
    uninstall) uninstall ;;
    *) echo "usage: $0 install|uninstall" >&2; exit 2 ;;
esac
