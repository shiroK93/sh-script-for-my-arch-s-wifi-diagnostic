#!/bin/bash

# ============================================================
# Network Recovery & Diagnostic (extended)
# Goal:
#   1. Detect why NetworkManager sees devices as unmanaged
#   2. Repair safe NetworkManager state
#   3. Re-check Wi-Fi/Ethernet interface / driver / rfkill
#   4. Check connection, IP, routing, DNS, actual connectivity
#   5. Produce a final diagnosis that pinpoints the layer at fault
# ============================================================

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
RESET='\033[0m'

log()  { echo -e "${CYAN}[INFO]${RESET} $*"; }
ok()   { echo -e "${GREEN}[ OK ]${RESET} $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET} $*"; }
fail() { echo -e "${RED}[FAIL]${RESET} $*"; }

if [[ $EUID -ne 0 ]]; then
    echo "Run with: sudo $0"
    exit 1
fi

echo
echo "=============================================="
echo " Network Recovery & Diagnostic"
echo "=============================================="
echo

# ------------------------------------------------------------
# 1. Basic hardware/interface inventory (wifi + ethernet)
# ------------------------------------------------------------

log "Checking network interfaces..."

IP_LINK="$(ip link)"
echo "$IP_LINK"

WIFI_IFACE="$(ip -o link show | awk -F': ' '$2 ~ /^(wl|wlan)/ {print $2; exit}')"
ETH_IFACE="$(ip -o link show | awk -F': ' '$2 ~ /^(en|eth)/ {print $2; exit}')"

if [[ -n "$WIFI_IFACE" ]]; then
    ok "Wi-Fi interface detected: $WIFI_IFACE"
else
    warn "No Wi-Fi interface detected by ip link."
fi

if [[ -n "$ETH_IFACE" ]]; then
    ok "Ethernet interface detected: $ETH_IFACE"
else
    warn "No Ethernet interface detected by ip link."
fi

echo

# ------------------------------------------------------------
# 2. NetworkManager state
# ------------------------------------------------------------

log "Checking NetworkManager networking state..."

NETWORKING="$(nmcli networking 2>/dev/null || true)"

echo "nmcli networking: $NETWORKING"

if [[ "$NETWORKING" == "disabled" ]]; then
    warn "NetworkManager networking is DISABLED."
    log "Enabling NetworkManager networking..."
    nmcli networking on

    sleep 2

    NETWORKING="$(nmcli networking 2>/dev/null || true)"

    if [[ "$NETWORKING" == "enabled" ]]; then
        ok "NetworkManager networking enabled."
    else
        fail "Could not enable NetworkManager networking."
    fi
else
    ok "NetworkManager networking is enabled."
fi

echo

# ------------------------------------------------------------
# 3. Device management state
# ------------------------------------------------------------

log "Checking device management..."

nmcli device status

echo

UNMANAGED_COUNT="$(nmcli -t -f DEVICE,STATE device status 2>/dev/null \
    | grep -c ':unmanaged' || true)"

if [[ "$UNMANAGED_COUNT" -gt 0 ]]; then
    warn "$UNMANAGED_COUNT device(s) are still unmanaged."
else
    ok "No unmanaged devices detected."
fi

# ------------------------------------------------------------
# 4. NetworkManager config + udev unmanaged rules
# ------------------------------------------------------------

echo
log "Checking NetworkManager configuration..."

NM_CONFIG="/etc/NetworkManager/NetworkManager.conf"

if [[ -f "$NM_CONFIG" ]]; then
    echo "----- $NM_CONFIG -----"
    cat "$NM_CONFIG"
    echo "----------------------"
else
    warn "NetworkManager.conf not found."
fi

echo

log "Searching for unmanaged configuration (NetworkManager)..."

grep -RniE 'unmanaged|managed=' \
    /etc/NetworkManager \
    2>/dev/null || true

log "Searching for unmanaged configuration (udev rules)..."
# A very common Arch gotcha: some udev rule (often shipped by a VPN app,
# virtualization tool, or a leftover custom rule) sets NM_UNMANAGED=1 on
# a device that matches by driver/name, which nmcli config alone won't show.
grep -RniE 'NM_UNMANAGED' \
    /etc/udev/rules.d \
    /usr/lib/udev/rules.d \
    /run/udev/rules.d \
    2>/dev/null || echo "No NM_UNMANAGED udev rules found."

# ------------------------------------------------------------
# 5. Competing network services + backend conflicts
# ------------------------------------------------------------

echo
log "Checking competing network services..."

systemctl --type=service --state=running 2>/dev/null \
    | grep -Ei 'network|iwd|dhcpcd|connman' \
    || echo "No obvious competing network service."

echo
log "Checking Wi-Fi backend (iwd vs wpa_supplicant)..."

IWD_ACTIVE="$(systemctl is-active iwd 2>/dev/null || true)"
WPA_ACTIVE="$(systemctl is-active wpa_supplicant 2>/dev/null || true)"
NM_BACKEND="$(grep -RhiE '^\s*wifi\.backend' /etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d/*.conf 2>/dev/null || true)"

echo "iwd.service: ${IWD_ACTIVE:-not found}"
echo "wpa_supplicant.service: ${WPA_ACTIVE:-not found}"
echo "NetworkManager wifi.backend setting: ${NM_BACKEND:-<not set, defaults to wpa_supplicant>}"

if [[ "$IWD_ACTIVE" == "active" && "$WPA_ACTIVE" == "active" ]]; then
    warn "Both iwd and wpa_supplicant are active at the same time — this is a classic conflict cause."
elif [[ "$IWD_ACTIVE" == "active" && "$NM_BACKEND" != *iwd* ]]; then
    warn "iwd is running but NetworkManager is not configured to use it (wifi.backend != iwd). This can leave the Wi-Fi device unmanaged or in a stuck state."
else
    ok "No obvious iwd/wpa_supplicant backend conflict detected."
fi

# ------------------------------------------------------------
# 6. Restart NetworkManager
# ------------------------------------------------------------

echo
log "Restarting NetworkManager..."

systemctl restart NetworkManager

sleep 3

if systemctl is-active --quiet NetworkManager; then
    ok "NetworkManager is running."
else
    fail "NetworkManager failed to start."
fi

echo

# ------------------------------------------------------------
# 7. Re-check device state
# ------------------------------------------------------------

log "Re-checking devices after repair..."

nmcli device status

echo

UNMANAGED_COUNT="$(nmcli -t -f DEVICE,STATE device status 2>/dev/null \
    | grep -c ':unmanaged' || true)"

if [[ "$UNMANAGED_COUNT" -eq 0 ]]; then
    ok "NetworkManager now manages the devices."
else
    warn "Devices are still unmanaged."
fi

# ------------------------------------------------------------
# 8. rfkill
# ------------------------------------------------------------

echo
log "Checking rfkill..."

rfkill list || true

RFKILL_BLOCKED="$(rfkill list 2>/dev/null \
    | grep -c 'blocked: yes' || true)"

if [[ "$RFKILL_BLOCKED" -gt 0 ]]; then
    warn "A radio is blocked. Attempting to unblock..."
    rfkill unblock all
    sleep 2
else
    ok "No rfkill blocks detected."
fi

# ------------------------------------------------------------
# 9. Hardware enumeration (PCI + USB)
# ------------------------------------------------------------

echo
log "Checking PCI network hardware..."

LSPCI="$(lspci -nnk 2>/dev/null | grep -A4 -Ei 'network controller|ethernet controller' || true)"

if [[ -n "$LSPCI" ]]; then
    echo "$LSPCI"
    ok "PCI network hardware detected."
else
    warn "No PCI network controller detected."
fi

echo
log "Checking USB network hardware (dongles/adapters)..."

LSUSB_NET="$(lsusb 2>/dev/null | grep -Ei 'wireless|wlan|network|ethernet|realtek|ralink|atheros' || true)"

if [[ -n "$LSUSB_NET" ]]; then
    echo "$LSUSB_NET"
    ok "USB network hardware detected."
else
    log "No USB network adapter detected (fine if you're on built-in hardware)."
fi

echo

# ------------------------------------------------------------
# 10. Driver/kernel messages
# ------------------------------------------------------------

log "Checking recent network driver/kernel errors (dmesg)..."

dmesg 2>/dev/null \
    | grep -Ei 'wifi|wlan|iwlwifi|ath|brcm|rtl|mt76|firmware|network' \
    | tail -40 \
    || true

echo
log "Checking kernel ring buffer via journalctl (survives dmesg rotation)..."
# dmesg's buffer can rotate out the exact moment the last outage happened;
# journalctl -k keeps it across the current boot and can go back further.
journalctl -k -p warning --no-pager -n 60 2>/dev/null || warn "journalctl -k unavailable (no systemd journal?)."

echo
log "Checking NetworkManager's own journal for errors/warnings..."

journalctl -u NetworkManager -p warning --no-pager -n 60 2>/dev/null || warn "journalctl -u NetworkManager unavailable."

# ------------------------------------------------------------
# 11. Final Wi-Fi scan
# ------------------------------------------------------------

echo
log "Attempting Wi-Fi scan..."

if [[ -n "$WIFI_IFACE" ]]; then
    nmcli device wifi rescan ifname "$WIFI_IFACE" 2>/dev/null || true
    sleep 3
fi

nmcli device wifi list 2>/dev/null || true

# ------------------------------------------------------------
# 12. Active connection / IP / routing / DNS / real connectivity
# ------------------------------------------------------------
# Everything above only tells you whether the interface EXISTS and is
# MANAGED. None of it proves you actually have working internet — that
# needs association, an IP lease, a route, and DNS to all be checked
# separately, because each one fails differently and looks identical
# from the nmcli device status output alone.

echo
log "Checking active connections..."

nmcli -t -f NAME,DEVICE,STATE connection show --active 2>/dev/null || true

# Prefer whichever interface nmcli reports as "connected"
PRIMARY_IFACE="$(nmcli -t -f DEVICE,STATE device status 2>/dev/null | awk -F: '$2=="connected"{print $1; exit}')"
[[ -z "$PRIMARY_IFACE" ]] && PRIMARY_IFACE="${WIFI_IFACE:-$ETH_IFACE}"

if [[ -n "$PRIMARY_IFACE" ]]; then
    ok "Using $PRIMARY_IFACE for IP/route/DNS/connectivity checks."
else
    warn "No interface to test IP/route/DNS/connectivity against."
fi

echo
log "Checking IP address assignment..."

IP_ADDR_OUT="$(ip -4 addr show "$PRIMARY_IFACE" 2>/dev/null || true)"
echo "$IP_ADDR_OUT"

IP_ASSIGNED="no"
if echo "$IP_ADDR_OUT" | grep -q 'inet '; then
    IP_ASSIGNED="yes"
    ok "IP address assigned on $PRIMARY_IFACE."
else
    warn "No IPv4 address on $PRIMARY_IFACE. Likely a DHCP failure, not a Wi-Fi/driver problem."
fi

echo
log "Checking routing table..."

ROUTE_OUT="$(ip route show 2>/dev/null || true)"
echo "$ROUTE_OUT"

GATEWAY="$(echo "$ROUTE_OUT" | awk '/^default/{print $3; exit}')"
ROUTE_OK="no"
if [[ -n "$GATEWAY" ]]; then
    ROUTE_OK="yes"
    ok "Default gateway found: $GATEWAY"
else
    warn "No default route/gateway. Even with an IP, nothing will reach outside your subnet."
fi

echo
log "Checking DNS configuration..."

if command -v resolvectl >/dev/null 2>&1; then
    resolvectl status 2>/dev/null || true
elif [[ -f /etc/resolv.conf ]]; then
    echo "----- /etc/resolv.conf -----"
    cat /etc/resolv.conf
    echo "-----------------------------"
else
    warn "No resolvectl and no /etc/resolv.conf found."
fi

echo
log "Testing actual connectivity (this is the part nmcli/rfkill/lspci can never tell you)..."

GATEWAY_OK="no"
IP_INTERNET_OK="no"
DNS_OK="no"

if [[ -n "$GATEWAY" ]] && ping -c2 -W2 "$GATEWAY" >/dev/null 2>&1; then
    GATEWAY_OK="yes"
    ok "Gateway ($GATEWAY) reachable."
else
    warn "Gateway not reachable (or no gateway to test)."
fi

if ping -c2 -W2 1.1.1.1 >/dev/null 2>&1; then
    IP_INTERNET_OK="yes"
    ok "External IP (1.1.1.1) reachable — routing/internet is fine."
else
    warn "External IP not reachable."
fi

if ping -c2 -W2 archlinux.org >/dev/null 2>&1; then
    DNS_OK="yes"
    ok "DNS resolution + connectivity working (archlinux.org)."
else
    warn "Could not resolve/reach archlinux.org."
fi

# ------------------------------------------------------------
# 13. Firewall inspection (nftables / iptables / ufw)
# ------------------------------------------------------------
# This section only DETECTS DROP/REJECT rules — it does NOT conclude the
# firewall broke your connectivity. A DROP rule on INPUT with OUTPUT
# ACCEPT is completely normal and won't stop you from reaching the
# internet. The final verdict below correlates this with the actual
# connectivity results from section 12, instead of assuming causation.

echo
log "Checking firewall rules..."

FIREWALL_RULES_PRESENT="no"

NFT_RULES="$(nft list ruleset 2>/dev/null || true)"
if [[ -n "$NFT_RULES" ]]; then
    echo "----- nftables -----"
    echo "$NFT_RULES"
    echo "--------------------"
    if echo "$NFT_RULES" | grep -Eq '\b(drop|reject)\b'; then
        warn "nftables ruleset contains DROP/REJECT rules (see above)."
        FIREWALL_RULES_PRESENT="yes"
    else
        ok "No DROP/REJECT rules in the nftables ruleset."
    fi
else
    log "No nftables ruleset loaded."
fi

if command -v iptables >/dev/null 2>&1; then
    echo "----- iptables -----"
    iptables -L -n -v 2>/dev/null || true
    echo "--------------------"
fi

if command -v ufw >/dev/null 2>&1; then
    echo "----- ufw -----"
    ufw status verbose 2>/dev/null || true
    echo "---------------"
fi

# ------------------------------------------------------------
# 14. Wi-Fi association quality + power save
# ------------------------------------------------------------
# nmcli tells you "connected". iw tells you HOW WELL. Power-save mode is a
# well-known cause of random silent drops on iwlwifi/rtl/mt76 drivers that
# never shows up as an error anywhere else.

echo
log "Checking Wi-Fi association details (signal, power save)..."

if [[ -n "$WIFI_IFACE" ]] && command -v iw >/dev/null 2>&1; then
    IW_LINK="$(iw dev "$WIFI_IFACE" link 2>/dev/null || true)"
    echo "$IW_LINK"
    if echo "$IW_LINK" | grep -q 'Not connected'; then
        warn "Not associated to any AP at the driver level."
    else
        ok "Associated to AP — check signal above (below ~-75 dBm is weak)."
    fi

    POWER_SAVE="$(iw dev "$WIFI_IFACE" get power_save 2>/dev/null || true)"
    echo "$POWER_SAVE"
    if echo "$POWER_SAVE" | grep -q 'on'; then
        warn "Power save is ON — known to cause random drops on some drivers (iwlwifi, rtl, mt76). Try: iw dev $WIFI_IFACE set power_save off"
    fi
else
    warn "iw not available or no Wi-Fi interface — skipping association detail check."
fi

# ------------------------------------------------------------
# 15. MAC address / cloned-mac-address
# ------------------------------------------------------------
# Checks the ACTIVE connection profile specifically (per-connection setting
# overrides the global config file, so grepping NetworkManager.conf alone
# can miss it). Routers doing MAC filtering / static DHCP leases will
# silently fail to hand out an IP to a randomized MAC — flagged here as a
# possible cause, not a confirmed one.

echo
log "Checking MAC address configuration..."

MAC_RANDOMIZED="no"

if [[ -n "$WIFI_IFACE" ]]; then
    ip link show "$WIFI_IFACE" 2>/dev/null || true

    nmcli -f GENERAL.HWADDR,GENERAL.CONNECTION device show "$WIFI_IFACE" 2>/dev/null || true

    ACTIVE_WIFI_CONN="$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null \
        | awk -F: -v iface="$WIFI_IFACE" '$2==iface {print $1; exit}')"

    if [[ -n "$ACTIVE_WIFI_CONN" ]]; then
        echo "Connection profile: $ACTIVE_WIFI_CONN"
        CLONED_MAC="$(nmcli -g 802-11-wireless.cloned-mac-address connection show "$ACTIVE_WIFI_CONN" 2>/dev/null || true)"
        echo "802-11-wireless.cloned-mac-address: ${CLONED_MAC:-<unset>}"
        if echo "$CLONED_MAC" | grep -qiE 'random|stable'; then
            warn "MAC randomization is enabled on this connection profile."
            echo "If the router uses MAC filtering or a static DHCP reservation, this may prevent it from assigning an IP."
            MAC_RANDOMIZED="yes"
        else
            ok "No MAC randomization on this connection profile."
        fi
    else
        warn "Could not determine the active connection profile for $WIFI_IFACE."
    fi
else
    warn "No Wi-Fi interface — skipping MAC check."
fi

# ------------------------------------------------------------
# 16. Regulatory domain
# ------------------------------------------------------------
# A wrong/unset regulatory domain can silently hide 5GHz channels from scan
# results — the AP is right there, but the card refuses to even see it.

echo
log "Checking Wi-Fi regulatory domain..."

if command -v iw >/dev/null 2>&1; then
    REG_OUT="$(iw reg get 2>/dev/null || true)"
    echo "$REG_OUT"
    if echo "$REG_OUT" | grep -q 'country 00:'; then
        warn "Regulatory domain is unset/global (00) — this CAN restrict channel availability/power limits on some hardware, worth checking if 5GHz networks aren't showing up in the scan."
    fi
else
    warn "iw not available — skipping regulatory domain check."
fi

# ------------------------------------------------------------
# 17. resolv.conf / systemd-resolved sanity
# ------------------------------------------------------------
# Section 12 already checked resolv.conf CONTENT. This checks whether it's
# even pointed at the right place — a stale symlink here means DNS looks
# "configured" but systemd-resolved's actual state is never consulted.

echo
log "Checking /etc/resolv.conf integrity..."

if [[ -e /etc/resolv.conf ]]; then
    ls -l /etc/resolv.conf
    echo "----- /etc/resolv.conf -----"
    cat /etc/resolv.conf
    echo "----------------------------"

    if [[ -L /etc/resolv.conf ]]; then
        RESOLV_TARGET="$(readlink -f /etc/resolv.conf)"
        echo "Resolved symlink target: $RESOLV_TARGET"
        if systemctl is-active --quiet systemd-resolved 2>/dev/null && [[ "$RESOLV_TARGET" != *"systemd/resolve"* ]]; then
            warn "systemd-resolved is active but resolv.conf points elsewhere ($RESOLV_TARGET) — DNS config may be stale. (Not necessarily wrong if you deliberately manage DNS another way.)"
        fi
    else
        ok "/etc/resolv.conf is a regular file (not a systemd-resolved symlink) — this is a normal, valid setup too."
    fi
else
    warn "/etc/resolv.conf missing entirely."
fi

if command -v resolvectl >/dev/null 2>&1; then
    echo
    log "Checking systemd-resolved status..."
    systemctl is-active systemd-resolved 2>/dev/null || true
    resolvectl status 2>/dev/null || true
fi

# ------------------------------------------------------------
# 18. Competing network stack (systemd-networkd)
# ------------------------------------------------------------
# Section 5 already checked iwd/wpa_supplicant/connman. systemd-networkd is
# a separate, easy-to-miss case: two full network managers fighting over
# the same interface produces symptoms that look random and unreproducible.

echo
log "Checking systemd-networkd..."

NETWORKD_ACTIVE="$(systemctl is-active systemd-networkd 2>/dev/null || true)"
echo "systemd-networkd: ${NETWORKD_ACTIVE:-inactive/not found}"

if [[ "$NETWORKD_ACTIVE" == "active" ]]; then
    warn "systemd-networkd is also active alongside NetworkManager. This isn't automatically a conflict — some setups deliberately split interfaces between the two — but if the same interface is claimed by both, that's a classic silent-failure cause. Check ownership below:"
    networkctl list 2>/dev/null || true
else
    ok "systemd-networkd is not active — no split-ownership risk."
fi

# ------------------------------------------------------------
# 19. Routing overview (VPN / multiple default routes)
# ------------------------------------------------------------
# Cheap, informational only — no metric analysis. If a VPN/tunnel is up
# and something looks wrong upstream, this is where to glance first.

echo
log "Checking routing table for multiple default routes / VPN interfaces..."

IPV4_ROUTES="$(ip route show 2>/dev/null || true)"
IPV6_ROUTES="$(ip -6 route show 2>/dev/null || true)"

echo "----- ip route -----"
echo "$IPV4_ROUTES"
echo "----- ip -6 route -----"
echo "$IPV6_ROUTES"
echo "------------------------"

DEFAULT_ROUTE_COUNT="$(echo "$IPV4_ROUTES" | grep -c '^default' || true)"
if [[ "$DEFAULT_ROUTE_COUNT" -gt 1 ]]; then
    warn "$DEFAULT_ROUTE_COUNT default routes present — informational, but if a VPN/tunnel is involved and something's wrong upstream, route priority here is the first place to look."
fi

if echo "$IPV4_ROUTES" | grep -qE 'tun[0-9]|tap[0-9]|wg[0-9]'; then
    log "A tunnel/VPN-style interface (tun/tap/wg) appears in the routing table."
fi

# ------------------------------------------------------------
# 20. NetworkManager connection profiles audit (ALL profiles)
# ------------------------------------------------------------
# Everything above only looked at the ACTIVE connection. Two profiles
# pointing at the same SSID (different autoconnect-priority), or a stale
# profile with a hand-set static IP left over from another network, are
# classic Arch causes of "sometimes connects, sometimes doesn't" or
# "IP assigned but wrong subnet" that section 12 alone can't distinguish
# from a plain DHCP failure.

echo
log "Auditing all NetworkManager connection profiles..."

nmcli -t -f NAME,TYPE,AUTOCONNECT,AUTOCONNECT-PRIORITY connection show 2>/dev/null \
    | while IFS=: read -r P_NAME P_TYPE P_AUTOCONN P_PRIO; do
        echo "  $P_NAME  [type=$P_TYPE autoconnect=$P_AUTOCONN priority=$P_PRIO]"
    done

echo
log "Checking for duplicate Wi-Fi SSID profiles..."

WIFI_PROFILES="$(nmcli -t -f NAME,TYPE connection show 2>/dev/null | awk -F: '$2=="802-11-wireless"{print $1}')"

declare -A SSID_SEEN
DUP_SSID_FOUND="no"
while IFS= read -r PROFILE; do
    [[ -z "$PROFILE" ]] && continue
    SSID="$(nmcli -g 802-11-wireless.ssid connection show "$PROFILE" 2>/dev/null)"
    [[ -z "$SSID" ]] && continue
    if [[ -n "${SSID_SEEN[$SSID]:-}" ]]; then
        warn "Multiple profiles target SSID '$SSID': '${SSID_SEEN[$SSID]}' and '$PROFILE' — NetworkManager may pick the wrong one depending on autoconnect-priority."
        DUP_SSID_FOUND="yes"
    else
        SSID_SEEN["$SSID"]="$PROFILE"
    fi
done <<< "$WIFI_PROFILES"

if [[ "$DUP_SSID_FOUND" == "no" ]]; then
    ok "No duplicate SSID profiles detected."
fi

echo
log "Checking for leftover static-IP profiles..."

STATIC_FOUND="no"
while IFS= read -r PROFILE; do
    [[ -z "$PROFILE" ]] && continue
    METHOD="$(nmcli -g ipv4.method connection show "$PROFILE" 2>/dev/null)"
    if [[ "$METHOD" == "manual" ]]; then
        warn "Profile '$PROFILE' uses a static IPv4 (ipv4.method=manual). Fine if intentional, but a common leftover cause of subnet mismatches when this profile auto-applies on a different network."
        STATIC_FOUND="yes"
    fi
done < <(nmcli -t -f NAME connection show 2>/dev/null)

if [[ "$STATIC_FOUND" == "no" ]]; then
    ok "No leftover static-IP profiles found."
fi

# ------------------------------------------------------------
# 21. NetworkManager dispatcher scripts
# ------------------------------------------------------------
# A broken/misbehaving hook in dispatcher.d runs on every connect/disconnect
# event and can silently break networking right after NM reports "connected".
# Nothing in nmcli or journalctl -u NetworkManager's normal output points
# here unless you know to look at the scripts directly.

echo
log "Checking NetworkManager dispatcher scripts..."

DISPATCH_DIR="/etc/NetworkManager/dispatcher.d"

if [[ -d "$DISPATCH_DIR" ]]; then
    DISPATCH_SCRIPTS="$(find "$DISPATCH_DIR" -maxdepth 1 -type f 2>/dev/null)"
    if [[ -n "$DISPATCH_SCRIPTS" ]]; then
        while IFS= read -r SCRIPT; do
            [[ -z "$SCRIPT" ]] && continue
            if [[ -x "$SCRIPT" ]]; then
                ok "Executable: $SCRIPT"
            else
                warn "$SCRIPT exists but is NOT executable — NetworkManager silently skips it. If you meant for it to run: chmod +x $SCRIPT"
            fi
        done <<< "$DISPATCH_SCRIPTS"

        log "Checking journal for dispatcher-related errors..."
        journalctl -u NetworkManager --no-pager -n 200 2>/dev/null | grep -i 'dispatcher' \
            || echo "No dispatcher-related entries in recent journal."
    else
        ok "No dispatcher scripts present."
    fi
else
    ok "No dispatcher.d directory — no custom hooks to worry about."
fi

# ------------------------------------------------------------
# 22. DHCP backend sanity
# ------------------------------------------------------------
# If dhcp= in NetworkManager.conf points at a client binary that isn't
# installed (dhclient, dhcpcd), NM fails to obtain a lease with no error
# that ties back to this setting — it just looks like plain "no IP" from
# section 12, with no clue why.

echo
log "Checking NetworkManager's configured DHCP backend..."

DHCP_BACKEND="$(grep -RhiE '^\s*dhcp\s*=' /etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d/*.conf 2>/dev/null \
    | tail -1 | cut -d= -f2 | tr -d '[:space:]')"

echo "Configured dhcp backend: ${DHCP_BACKEND:-<unset, defaults to internal>}"

case "${DHCP_BACKEND:-internal}" in
    internal)
        ok "Using NetworkManager's internal DHCP client (no external dependency)."
        ;;
    dhclient)
        if command -v dhclient >/dev/null 2>&1; then
            ok "dhcp=dhclient configured and dhclient is installed."
        else
            fail "dhcp=dhclient is configured but the dhclient binary is NOT installed — DHCP will fail silently. Install dhclient or switch dhcp=internal."
        fi
        ;;
    dhcpcd)
        if command -v dhcpcd >/dev/null 2>&1; then
            ok "dhcp=dhcpcd configured and dhcpcd is installed."
        else
            fail "dhcp=dhcpcd is configured but the dhcpcd binary is NOT installed — DHCP will fail silently. Install dhcpcd or switch dhcp=internal."
        fi
        ;;
    *)
        warn "Unrecognized/custom dhcp backend '$DHCP_BACKEND' — verify it manually."
        ;;
esac

# ------------------------------------------------------------
# 23. System time sync
# ------------------------------------------------------------
# Clock skew breaks TLS certificate validation ("not yet valid"/"expired"),
# which looks exactly like "no internet" in a browser while ping and DNS
# both work fine. Nothing else in this script would ever catch that.

echo
log "Checking system time sync..."

if command -v timedatectl >/dev/null 2>&1; then
    timedatectl status 2>/dev/null || true

    NTP_SYNC="$(timedatectl show 2>/dev/null | grep -oP '(?<=NTPSynchronized=).*')"
    if [[ "$NTP_SYNC" == "yes" ]]; then
        ok "System clock is NTP-synchronized."
    else
        warn "System clock is NOT NTP-synchronized. If HTTPS sites fail while ping/DNS work fine, check the date first: date"
    fi
else
    warn "timedatectl not available — skipping time sync check."
fi

# ------------------------------------------------------------
# 24. IPv6 actual reachability
# ------------------------------------------------------------
# Section 19 only checked whether a v6 default route EXISTS. A present-but-
# dead v6 path is worse than no v6 at all: some browsers (Chromium
# especially) prefer v6 and will stall on it before falling back to v4.

echo
log "Testing actual IPv6 reachability (not just route presence)..."

IPV6_INTERNET_OK="no"
if ping -6 -c2 -W2 2606:4700:4700::1111 >/dev/null 2>&1; then
    IPV6_INTERNET_OK="yes"
    ok "IPv6 external address reachable (Cloudflare 2606:4700:4700::1111)."
elif echo "$IPV6_ROUTES" | grep -q '^default'; then
    warn "A default IPv6 route exists but IPv6 ping failed — this can cause slow/hanging connections on dual-stack sites even when IPv4 is completely fine."
else
    log "No default IPv6 route and IPv6 ping failed — effectively IPv4-only, which is fine."
fi

# ------------------------------------------------------------
# 25. FINAL VERDICT
# ------------------------------------------------------------

echo
echo "=============================================="
echo " FINAL DIAGNOSIS"
echo "=============================================="

FINAL_DEVICES="$(nmcli -t -f DEVICE,TYPE,STATE device status 2>/dev/null || true)"

FINAL_WIFI="$(echo "$FINAL_DEVICES" \
    | grep -E ':wifi:' \
    | head -1 || true)"

FINAL_WIFI_IFACE="$(echo "$FINAL_WIFI" | cut -d: -f1)"
FINAL_WIFI_STATE="$(echo "$FINAL_WIFI" | cut -d: -f3)"

# Layer 1: is the hardware/driver/NM-management chain OK at all?
if [[ -n "$FINAL_WIFI_IFACE" && "$FINAL_WIFI_STATE" != "unmanaged" ]]; then
    HW_LAYER_OK="yes"
elif [[ -n "$WIFI_IFACE" ]]; then
    HW_LAYER_OK="unmanaged"
else
    HW_LAYER_OK="no"
fi

if [[ "$HW_LAYER_OK" == "yes" ]]; then

    # Hardware/driver/NM layer is fine — now branch based on IP/route/DNS/ping
    if [[ "$IP_ASSIGNED" == "yes" && "$ROUTE_OK" == "yes" && "$IP_INTERNET_OK" == "yes" && "$DNS_OK" == "yes" ]]; then
        ok "RESULT: FULLY WORKING"
        echo
        echo "Network stack:"
        echo "  [ok] interface"
        echo "  [ok] NetworkManager"
        echo "  [ok] IP assigned"
        echo "  [ok] route"
        echo "  [ok] gateway"
        echo "  [ok] internet"
        echo "  [ok] DNS"
        echo
        if [[ "${FIREWALL_RULES_PRESENT:-no}" == "yes" ]]; then
            echo "Firewall:"
            echo "  [!] DROP/REJECT rules detected (section 13) — but the connectivity tests above all passed,"
            echo "      so they did NOT block gateway/internet/DNS. They may still affect specific apps/ports."
        fi
        if [[ "${IPV6_INTERNET_OK:-no}" == "no" ]] && echo "$IPV6_ROUTES" | grep -q '^default'; then
            echo "IPv6:"
            echo "  [!] Default IPv6 route present but IPv6 ping failed (section 24) — dual-stack sites may"
            echo "      stall trying v6 before falling back to IPv4. Consider disabling IPv6 on this connection"
            echo "      profile if this keeps causing slow page loads."
        fi
        exit 0

    elif [[ "$IP_ASSIGNED" == "no" ]]; then
        warn "RESULT: NO IP ADDRESS"
        echo
        # Association-first decision tree: no point blaming DHCP if the
        # card never even associated to the AP in the first place.
        if echo "${IW_LINK:-}" | grep -q 'Not connected'; then
            echo "Root cause: not associated to the AP at all (section 14 — 'Not connected')."
            echo "This is BEFORE DHCP. Check Wi-Fi password, signal strength, and AP band/channel compatibility —"
            echo "a DHCP server can't hand out an IP to a device that never associated."
        elif [[ "${MAC_RANDOMIZED:-no}" == "yes" ]]; then
            echo "Associated to the AP, but MAC randomization is enabled on this connection profile (section 15)."
            echo "If this router uses MAC filtering or a static DHCP reservation, that's the likely cause."
            echo "Otherwise, treat this as a secondary lead, not a confirmed diagnosis."
        else
            echo "Associated to the AP, but no DHCP lease was obtained."
            echo "Possible causes:"
            echo "  - DHCP server/router not responding"
            echo "  - NetworkManager connection profile misconfigured (static IP left over, etc.)"
            echo "Try: nmcli connection up <profile-name>, or check journalctl -u NetworkManager above."
        fi
        exit 6

    elif [[ "$ROUTE_OK" == "no" ]]; then
        warn "RESULT: IP ASSIGNED BUT NO DEFAULT ROUTE"
        echo
        echo "You have an address but no gateway — router/DHCP is only handing out a partial lease,"
        echo "or a VPN/manual route wiped the default route."
        exit 7

    elif [[ "$GATEWAY_OK" == "no" ]]; then
        warn "RESULT: ROUTE EXISTS BUT GATEWAY UNREACHABLE"
        echo
        echo "This points to the router itself, or the AP association being flaky"
        echo "(low signal, wrong channel/band, driver power-save bug)."
        exit 8

    elif [[ "$IP_INTERNET_OK" == "no" ]]; then
        warn "RESULT: GATEWAY OK, NO EXTERNAL INTERNET"
        echo
        echo "Your machine and router are fine — the problem is upstream"
        echo "(ISP outage, router's WAN link down, or router itself has no internet)."
        exit 9

    elif [[ "$DNS_OK" == "no" ]]; then
        warn "RESULT: INTERNET OK, DNS BROKEN"
        echo
        echo "IP connectivity works (1.1.1.1 reachable) but domain resolution fails."
        echo "Check /etc/resolv.conf / resolvectl output above — likely a bad DNS server"
        echo "or systemd-resolved not being picked up by NetworkManager."
        exit 10
    fi

elif [[ "$HW_LAYER_OK" == "unmanaged" ]]; then

    warn "RESULT: WIFI INTERFACE EXISTS BUT IS UNMANAGED"
    echo
    echo "The kernel sees the Wi-Fi interface. NetworkManager still refuses to manage it."
    echo "Check the udev NM_UNMANAGED search and the iwd/wpa_supplicant backend check above —"
    echo "these are the two most common causes of this specific state on Arch."
    exit 3

else

    if [[ -n "$LSPCI" || -n "$LSUSB_NET" ]]; then
        warn "RESULT: HARDWARE ENUMERATED, WIFI INTERFACE MISSING"
        echo
        echo "PCI/USB hardware exists, but no Wi-Fi interface was created."
        echo "Likely driver/firmware/kernel issue — check the dmesg/journalctl -k output above"
        echo "for firmware load failures right after the last suspend/resume or kernel update."
        exit 4
    else
        fail "RESULT: NETWORK HARDWARE NOT ENUMERATED"
        echo
        echo "No network controller was detected by PCI or USB enumeration."
        echo "This raises suspicion of:"
        echo "  - hardware/connection failure"
        echo "  - BIOS/UEFI disable"
        echo "  - USB adapter disconnect"
        echo "  - severe driver/platform issue"
        echo
        echo "Hardware failure is possible, but NOT proven."
        exit 5
    fi
fi
