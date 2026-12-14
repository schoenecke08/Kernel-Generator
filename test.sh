#!/usr/bin/env bash
#
# test.sh
# Last updated: 2026-11-17 EST
# Changes (11-17): non-interactive mode for the test controller:
#            test.sh --run -f PROFILE -d SECONDS -m MULT [--sync IFACE|off]
#                    [--trex-dir DIR]
#          sends the sync packet (unless off) and starts T-Rex with no menu.
#          Without --run the menu works exactly as before.
# Changes (14:55): sync packet - just before starting TRex, sends one IPv4/UDP
#          packet out the chosen test port, waits 50 ms, then starts TRex.
#          A target running visual-monitor (Start = on test traffic) begins
#          recording on that packet. Port choice is remembered between runs.
#
# TRex traffic generator launcher with an nmtui-style (whiptail) menu.
# Original command:  sudo ./t-rex-64 -f cap2/http.yaml -d 60 -m 60

TREX_DIR="$HOME/v2.87"
TITLE="TRex Test Launcher"

# Defaults
DURATION=60
MULTIPLIER=60
PROFILE="cap2/http.yaml"

# Sync packet settings. It goes out SYNC_IFACE as a layer-2 broadcast, so it
# reaches the target NIC with no ARP/MAC setup; the target kernel drops it.
# Addresses match T-Rex's default client/server ranges.
SYNC_CONF="$HOME/.config/trex-launcher-sync"   # remembers the chosen port
SYNC_IFACE=""                                  # "" = not chosen, "off" = disabled
SYNC_SRC_IP="16.0.0.1"
SYNC_DST_IP="48.0.0.1"
SYNC_DST_PORT=9                                # UDP discard
SYNC_DELAY=0.05                                # seconds between packet and TRex start
[[ -r "$SYNC_CONF" ]] && SYNC_IFACE=$(sed -n 's/^SYNC_IFACE=//p' "$SYNC_CONF" | head -1)

# --- Non-interactive mode (used by the test controller) ---------------------
BATCH=0
if [[ "$1" == --run ]]; then
    BATCH=1; shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f) PROFILE="$2"; shift 2 ;;
            -d) DURATION="$2"; shift 2 ;;
            -m) MULTIPLIER="$2"; shift 2 ;;
            --sync) SYNC_IFACE="$2"; shift 2 ;;
            --trex-dir) TREX_DIR="$2"; shift 2 ;;
            *) echo "Error: unknown option '$1'"
               echo "Usage: $0 --run -f PROFILE -d SECONDS -m MULT [--sync IFACE|off] [--trex-dir DIR]"
               exit 1 ;;
        esac
    done
    [[ -z "$SYNC_IFACE" ]] && SYNC_IFACE=off
fi

# In --run mode problems are printed; in menu mode they are shown in a box
fail() {
    if (( BATCH )); then echo "Error: ${1//\\n/ }"; else whiptail --title "$TITLE" --msgbox "$1" 10 60; fi
    exit 1
}

(( BATCH )) || command -v whiptail >/dev/null 2>&1 || { echo "whiptail is required (sudo apt install whiptail)"; exit 1; }

[[ -d "$TREX_DIR" ]] || fail "TRex directory not found:\n\n$TREX_DIR"
cd "$TREX_DIR" || exit 1
[[ -x ./t-rex-64 ]] || fail "t-rex-64 not found or not executable in:\n\n$TREX_DIR"

is_posint() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 > 0 )); }
is_posnum() { [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]] && [[ ! "$1" =~ ^0+([.]0+)?$ ]]; }

prompt_custom() {  # $1 = label, $2 = current value, $3 = validator
    local val
    while true; do
        val=$(whiptail --title "$TITLE" --inputbox "Enter custom $1:" 10 50 "$2" 3>&1 1>&2 2>&3) || return 1
        if "$3" "$val"; then echo "$val"; return 0; fi
        whiptail --title "$TITLE" --msgbox "Invalid $1: '$val'" 8 50
    done
}

pick_duration() {
    local choice
    choice=$(whiptail --title "$TITLE" --default-item "$DURATION" --menu "Select test duration (seconds):" 18 50 8 \
        10 "10 seconds" \
        30 "30 seconds" \
        60 "1 minute" \
        120 "2 minutes" \
        300 "5 minutes" \
        600 "10 minutes" \
        custom "Enter custom value..." 3>&1 1>&2 2>&3) || return
    if [[ "$choice" == custom ]]; then
        choice=$(prompt_custom "duration (seconds)" "$DURATION" is_posint) || return
    fi
    DURATION="$choice"
}

pick_multiplier() {
    local choice
    choice=$(whiptail --title "$TITLE" --default-item "$MULTIPLIER" --menu "Select rate multiplier (-m):" 18 50 8 \
        1 "x1" \
        10 "x10" \
        30 "x30" \
        60 "x60" \
        100 "x100" \
        200 "x200" \
        custom "Enter custom value..." 3>&1 1>&2 2>&3) || return
    if [[ "$choice" == custom ]]; then
        choice=$(prompt_custom "multiplier" "$MULTIPLIER" is_posnum) || return
    fi
    MULTIPLIER="$choice"
}

sync_label() {
    case "$SYNC_IFACE" in
        "")  echo "port not chosen - select to set" ;;
        off) echo "off" ;;
        *)   echo "1 packet on $SYNC_IFACE, then TRex after ${SYNC_DELAY}s" ;;
    esac
}

pick_sync() {
    # Ports the kernel can still send on (DPDK-bound ports are not listed)
    local items=() i state choice
    for i in $(ls /sys/class/net); do
        [[ "$i" == lo ]] && continue
        state=$(cat "/sys/class/net/$i/operstate" 2>/dev/null)
        items+=("$i" "link $state")
    done
    items+=("off" "Don't send a sync packet")
    choice=$(whiptail --title "$TITLE" --default-item "${SYNC_IFACE:-off}" --menu \
        "Port to send the sync packet on (the one cabled to the target):\n\nPorts bound to DPDK by TRex are not listed - if the test port is\nmissing, choose off; the target monitor will start on TRex's first\npacket instead." \
        20 74 8 "${items[@]}" 3>&1 1>&2 2>&3) || return
    SYNC_IFACE="$choice"
    mkdir -p "$(dirname "$SYNC_CONF")" && echo "SYNC_IFACE=$SYNC_IFACE" > "$SYNC_CONF"
}

# send_sync_packet <iface>: one Ethernet/IPv4/UDP frame, broadcast MAC.
# Prints the reason and returns non-zero on failure.
send_sync_packet() {
    local iface="$1"
    if [[ ! -e "/sys/class/net/$iface" ]]; then
        echo "port $iface has no kernel interface (TRex/DPDK may own it)"; return 1
    fi
    if [[ "$(cat "/sys/class/net/$iface/operstate" 2>/dev/null)" == down ]]; then
        echo "port $iface link is down"; return 1
    fi
    sudo python3 -I - "$iface" "$SYNC_SRC_IP" "$SYNC_DST_IP" "$SYNC_DST_PORT" <<'EOF' 2>&1
import socket, struct, sys
iface, src, dst, dport = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
payload = b"MONITOR-SYNC"
udp = struct.pack("!HHHH", 1024, dport, 8 + len(payload), 0) + payload  # IPv4 UDP checksum 0 = none
def csum(b):
    s = sum(struct.unpack("!%dH" % (len(b) // 2), b))
    s = (s >> 16) + (s & 0xFFFF); s += s >> 16
    return ~s & 0xFFFF
hdr = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 0, 0x4000, 64, 17, 0,
                  socket.inet_aton(src), socket.inet_aton(dst))
hdr = hdr[:10] + struct.pack("!H", csum(hdr)) + hdr[12:]
try:
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
    s.bind((iface, 0))
    smac = s.getsockname()[4]
    frame = b"\xff" * 6 + smac + b"\x08\x00" + hdr + udp
    s.send(frame.ljust(60, b"\x00"))
except OSError as e:
    print(f"could not send on {iface}: {e.strerror or e}")
    sys.exit(1)
EOF
}

pick_profile() {
    local items=() f choice
    # Build list from the cap2 profiles actually present in the TRex folder
    while IFS= read -r f; do
        items+=("$f" "")
    done < <(find cap2 -maxdepth 1 -name '*.yaml' 2>/dev/null | sort)

    if (( ${#items[@]} == 0 )); then
        whiptail --title "$TITLE" --msgbox "No .yaml profiles found in $TREX_DIR/cap2" 8 60
        return
    fi
    choice=$(whiptail --title "$TITLE" --default-item "$PROFILE" --menu "Select packet/traffic profile:" 22 70 14 \
        "${items[@]}" 3>&1 1>&2 2>&3) || return
    PROFILE="$choice"
}

if (( BATCH )); then
    is_posint "$DURATION" || fail "duration '$DURATION' is not a positive whole number"
    is_posnum "$MULTIPLIER" || fail "multiplier '$MULTIPLIER' is not a positive number"
    [[ -f "$PROFILE" ]] || fail "profile '$PROFILE' not found in $TREX_DIR"
    CMD=(./t-rex-64 -f "$PROFILE" -d "$DURATION" -m "$MULTIPLIER")
    (( EUID != 0 )) && CMD=(sudo "${CMD[@]}")
    if [[ "$SYNC_IFACE" != off ]]; then
        if ERR=$(send_sync_packet "$SYNC_IFACE"); then
            sleep "$SYNC_DELAY"
            echo "Sync packet sent on $SYNC_IFACE; started TRex ${SYNC_DELAY}s later."
        else
            echo "Warning: sync packet NOT sent: $ERR"
            echo "         The target monitor will start on TRex's first packet instead."
        fi
    fi
    echo "Running in $TREX_DIR:"
    echo "  ${CMD[*]}"
    echo
    exec "${CMD[@]}"
fi

while true; do
    choice=$(whiptail --title "$TITLE" --ok-button "Select" --cancel-button "Quit" \
        --menu "Configure the test, then choose Run.\n\nDirectory: $TREX_DIR" 19 76 6 \
        "Time"       "$DURATION sec" \
        "Multiplier" "x$MULTIPLIER" \
        "Packet"     "$PROFILE" \
        "Sync"       "$(sync_label)" \
        "Run"        "Start the test" \
        "Quit"       "Exit without running" 3>&1 1>&2 2>&3) || exit 0

    case "$choice" in
        Time)       pick_duration ;;
        Multiplier) pick_multiplier ;;
        Packet)     pick_profile ;;
        Sync)       pick_sync ;;
        Run)
            # First run: ask which port the sync packet goes out on
            if [[ -z "$SYNC_IFACE" ]]; then
                pick_sync
                [[ -z "$SYNC_IFACE" ]] && continue
            fi
            CMD=(sudo ./t-rex-64 -f "$PROFILE" -d "$DURATION" -m "$MULTIPLIER")
            SYNC_NOTE="Sync: off"
            [[ "$SYNC_IFACE" != off ]] && SYNC_NOTE="Sync: 1 packet on $SYNC_IFACE ($SYNC_SRC_IP -> $SYNC_DST_IP), then wait ${SYNC_DELAY}s"
            if whiptail --title "$TITLE" --yesno "Run the following command?\n\n${CMD[*]}\n\n$SYNC_NOTE" 13 76; then
                clear
                # Ask for the sudo password now, so it can't land between the
                # sync packet and the TRex start
                sudo -v || exit 1
                if [[ "$SYNC_IFACE" != off ]]; then
                    if ERR=$(send_sync_packet "$SYNC_IFACE"); then
                        sleep "$SYNC_DELAY"
                        echo "Sync packet sent on $SYNC_IFACE; started TRex ${SYNC_DELAY}s later."
                    elif ! whiptail --title "$TITLE" --yesno \
                        "Sync packet NOT sent:\n  $ERR\n\nRun TRex anyway? The target monitor will start on TRex's first packet instead." 13 76; then
                        continue
                    else
                        clear
                    fi
                fi
                echo "Running in $TREX_DIR:"
                echo "  ${CMD[*]}"
                echo
                exec "${CMD[@]}"
            fi
            ;;
        Quit) exit 0 ;;
    esac
done
