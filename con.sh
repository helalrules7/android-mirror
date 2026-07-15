#!/usr/bin/env bash
#
# android-auto-connect.sh
# Connects to an Android phone over Wi-Fi (adb TCP/IP) and launches scrcpy.
#
# Features:
#   - Self-building device database: every successful connection is saved
#     (serial, model, MAC, last IP) so next time you just pick it by number.
#   - Interactive menu: pick a saved device, search by model pattern, by MAC,
#     or scan for ANY device with wireless debugging / scrcpy enabled.
#   - Dependency check: offers to install missing tools via Homebrew.
#   - Readiness check: confirms the device is adb-authorized (scrcpy-ready).
#   - Clear red box telling you to enable Wireless Debugging when nothing found.
#
# Usage: ./android-auto-connect.sh
#

set -euo pipefail

# ----------------------------- Configurable settings -----------------------------
MODEL_MATCH="motorola|edge"              # default pattern for "search by pattern"
TARGET_MAC=""                            # optional MAC for non-interactive runs
ADB_PORT="5555"                          # adb-over-network port

# scrcpy display options — leave empty to use scrcpy's own defaults.
SCRCPY_MAX_SIZE=""                       # limit resolution, e.g. 1024  (--max-size)
SCRCPY_BIT_RATE=""                       # video bitrate, e.g. 8M       (--video-bit-rate)
SCRCPY_EXTRA_ARGS=""                     # any extra flags, e.g. "--turn-screen-off --stay-awake"

DB_DIR="${HOME}/.cache/android-auto-connect"
DB_FILE="${DB_DIR}/devices.tsv"          # serial \t model \t macs \t ips \t last_seen
DB_MAX_IPS=10                            # how many past IPs/MACs to remember per device

# Simple colored output (auto-disabled when stdout is not a terminal)
if [[ -t 1 ]]; then
  C_INFO=$'\033[1;34m'; C_OK=$'\033[1;32m'; C_WARN=$'\033[1;33m'
  C_ERR=$'\033[1;31m'; C_RST=$'\033[0m'
else
  C_INFO=""; C_OK=""; C_WARN=""; C_ERR=""; C_RST=""
fi

log()  { printf '%s[*]%s %s\n' "$C_INFO" "$C_RST" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_OK"   "$C_RST" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_WARN" "$C_RST" "$*" >&2; }
err()  { printf '%s[x]%s %s\n' "$C_ERR"  "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }

# Draw a clearly visible red box around the given lines.
red_box() {
  local max=0 l bar
  for l in "$@"; do (( ${#l} > max )) && max=${#l}; done
  bar="$(printf '%*s' $((max+2)) '')"; bar="${bar// /═}"
  printf '%s╔%s╗%s\n' "$C_ERR" "$bar" "$C_RST" >&2
  for l in "$@"; do printf '%s║ %-*s ║%s\n' "$C_ERR" "$max" "$l" "$C_RST" >&2; done
  printf '%s╚%s╝%s\n' "$C_ERR" "$bar" "$C_RST" >&2
}

# ----------------------------- Dependency handling -----------------------------
# Offer to install a missing tool via Homebrew. Returns 0 if available afterwards.
brew_install() {
  local label="$1" formula="$2" as_cask="${3:-}" ans
  warn "Missing tool: $label"
  if ! command -v brew >/dev/null 2>&1; then
    red_box "Homebrew is not installed." \
            "Install it first:  https://brew.sh" \
            "Then re-run this script."
    return 1
  fi
  if [[ -t 0 ]]; then
    printf '%s[?]%s Install %s now via Homebrew? [Y/n] ' "$C_WARN" "$C_RST" "$label"
    read -r ans || true
  else
    ans="y"
  fi
  case "${ans:-y}" in n|N) return 1 ;; esac
  if [[ -n "$as_cask" ]]; then brew install --cask "$formula"; else brew install "$formula"; fi
}

ensure_deps() {
  log "Checking required tools..."

  if ! command -v adb >/dev/null 2>&1; then
    brew_install "adb (android-platform-tools)" "android-platform-tools" cask || true
    command -v adb >/dev/null 2>&1 || die "adb is required but not installed."
  fi
  ok "adb: $(command -v adb)"

  if ! command -v scrcpy >/dev/null 2>&1; then
    brew_install "scrcpy" "scrcpy" || true
    command -v scrcpy >/dev/null 2>&1 || die "scrcpy is required but not installed."
  fi
  ok "scrcpy: $(command -v scrcpy)"

  if command -v nmap >/dev/null 2>&1; then
    HAVE_NMAP=1; ok "nmap: $(command -v nmap)"
  else
    if brew_install "nmap (network scanning)" "nmap" && command -v nmap >/dev/null 2>&1; then
      HAVE_NMAP=1
    else
      HAVE_NMAP=0
      warn "Continuing without nmap — only saved IPs / MAC lookups will work."
    fi
  fi

  adb start-server >/dev/null 2>&1 || true
}

# ----------------------------- Generic helpers -----------------------------
is_valid_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.' octet
  for octet in $ip; do (( octet >= 0 && octet <= 255 )) || return 1; done
  return 0
}

normalize_mac() {
  printf '%s\n' "$1" | tr 'A-Z' 'a-z' | awk -F: '{
    out=""; for(i=1;i<=NF;i++){ o=$i; if(length(o)<2) o="0" o; out=(out=="")?o:out":"o } print out
  }'
}

get_ip_mac() { normalize_mac "$(arp -n "$1" 2>/dev/null | awk '{print $4}' | head -1)"; }

# adb state for ip:port ("device" = authorized & ready). Connects first (idempotent).
ip_state() {
  adb connect "${1}:${ADB_PORT}" >/dev/null 2>&1 || true
  adb -s "${1}:${ADB_PORT}" get-state 2>/dev/null | tr -d '\r'
}
ip_serial() { adb -s "${1}:${ADB_PORT}" shell getprop ro.serialno 2>/dev/null | tr -d '\r'; }
ip_model() {
  printf '%s %s' \
    "$(adb -s "${1}:${ADB_PORT}" shell getprop ro.product.manufacturer 2>/dev/null | tr -d '\r')" \
    "$(adb -s "${1}:${ADB_PORT}" shell getprop ro.product.model        2>/dev/null | tr -d '\r')"
}

# True if the device is authorized and ready for scrcpy.
is_scrcpy_ready() {
  [[ "$(ip_state "$1")" == "device" ]] || return 1
  adb -s "${1}:${ADB_PORT}" shell true >/dev/null 2>&1
}

detect_network() {
  local iface
  iface="$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}')" || true
  [[ -z "${iface:-}" ]] && die "Could not determine the active network interface. Are you on Wi-Fi?"

  local ipinfo
  ipinfo="$(ifconfig "$iface" 2>/dev/null | awk '/inet /{print $2" "$4; exit}')" || true
  [[ -z "${ipinfo:-}" ]] && die "Could not read the IP address for interface $iface."

  LOCAL_IP="${ipinfo%% *}"
  local netmask_hex="${ipinfo##* }"
  local prefix=0 byte
  for i in 0 2 4 6; do
    byte=$((16#${netmask_hex:$((2+i)):2}))
    while (( byte )); do prefix=$(( prefix + (byte & 1) )); byte=$(( byte >> 1 )); done
  done

  local IFS='.' o1 o2 o3 o4
  read -r o1 o2 o3 o4 <<< "$LOCAL_IP"
  local ip_int=$(( (o1<<24)|(o2<<16)|(o3<<8)|o4 ))
  local mask_int=$(( 0xFFFFFFFF << (32 - prefix) & 0xFFFFFFFF ))
  local net_int=$(( ip_int & mask_int ))
  SUBNET_CIDR="$(( (net_int>>24)&255 )).$(( (net_int>>16)&255 )).$(( (net_int>>8)&255 )).$(( net_int&255 ))/${prefix}"
  log "Network: $LOCAL_IP on $iface  (subnet $SUBNET_CIDR)"
}

# ----------------------------- Device database -----------------------------
# Prepend a value to a comma-separated list: newest first, de-duplicated, capped.
csv_prepend() {
  local val="$1" csv="$2" cap="${3:-$DB_MAX_IPS}" out x
  [[ -z "$val" ]] && { printf '%s' "$csv"; return; }
  out="$val"
  for x in $(printf '%s' "$csv" | tr ',' ' '); do
    [[ -z "$x" || "$x" == "$val" ]] && continue
    out="${out},${x}"
  done
  printf '%s' "$out" | awk -F, -v n="$cap" '{m=NF<n?NF:n; for(i=1;i<=m;i++) printf (i>1?",":"") $i}'
}

# Insert/update a device (keyed by serial). Keeps a HISTORY of IPs and MACs so
# the same phone is found across different networks/locations.
db_upsert() {
  local serial="$1" model="$2" mac="$3" ip="$4" seen tmp oldline macs ips
  [[ -z "$serial" ]] && return 0
  seen="$(date '+%Y-%m-%d %H:%M')"
  mkdir -p "$DB_DIR" 2>/dev/null || true
  touch "$DB_FILE"
  oldline="$(awk -F'\t' -v s="$serial" '$1==s{print; exit}' "$DB_FILE")"
  macs="$(csv_prepend "$mac" "$(printf '%s' "$oldline" | cut -f3)")"
  ips="$(csv_prepend "$ip"  "$(printf '%s' "$oldline" | cut -f4)")"
  tmp="${DB_FILE}.tmp.$$"
  awk -F'\t' -v s="$serial" 'NF && $1!=s' "$DB_FILE" > "$tmp" 2>/dev/null || true
  printf '%s\t%s\t%s\t%s\t%s\n' "$serial" "$model" "$macs" "$ips" "$seen" >> "$tmp"
  mv "$tmp" "$DB_FILE"
}

# Remove a device (by serial) from the database.
db_delete() {
  local serial="$1" tmp
  [[ -z "$serial" || ! -f "$DB_FILE" ]] && return 0
  tmp="${DB_FILE}.tmp.$$"
  awk -F'\t' -v s="$serial" 'NF && $1!=s' "$DB_FILE" > "$tmp" 2>/dev/null || true
  mv "$tmp" "$DB_FILE"
}

db_load() {
  DB_REC=()
  [[ -f "$DB_FILE" ]] || return 0
  local line
  while IFS= read -r line; do [[ -n "$line" ]] && DB_REC+=("$line"); done < "$DB_FILE"
}

# ----------------------------- Scanning -----------------------------
# Print one line per host with adb port open:
#   ip <TAB> status(ok|unauth) <TAB> serial <TAB> model <TAB> mac
scan_adb_hosts() {
  [[ "${HAVE_NMAP:-0}" -eq 1 ]] || { warn "nmap is required to scan."; return 1; }
  local cands ip state serial model mac
  cands="$(nmap -p "$ADB_PORT" --open -n -Pn --max-retries 1 --host-timeout 15s -T4 \
             "$SUBNET_CIDR" 2>/dev/null | awk '/report for/{print $NF}')" || true
  [[ -z "${cands:-}" ]] && return 1

  while IFS= read -r ip; do
    ip="$(printf '%s' "$ip" | tr -d '()')"
    is_valid_ipv4 "$ip" || continue
    state="$(ip_state "$ip")"
    if [[ "$state" == "device" ]]; then
      serial="$(ip_serial "$ip")"; model="$(ip_model "$ip")"; mac="$(get_ip_mac "$ip")"
      printf '%s\tok\t%s\t%s\t%s\n' "$ip" "$serial" "$model" "$mac"
    else
      # adb port open but not authorized/offline — still worth reporting.
      printf '%s\tunauth\t\t\t%s\n' "$ip" "$(get_ip_mac "$ip")"
    fi
  done < <(printf '%s\n' "$cands")
}

find_ip_by_mac() {
  local want line mac ip; want="$(normalize_mac "$1")"
  [[ "${HAVE_NMAP:-0}" -eq 1 ]] && nmap -sn -n --max-retries 1 "$SUBNET_CIDR" >/dev/null 2>&1 || true
  while IFS= read -r line; do
    mac="$(printf '%s' "$line" | awk '{print $4}')"
    [[ -z "$mac" || "$mac" == *incomplete* ]] && continue
    [[ "$(normalize_mac "$mac")" == "$want" ]] || continue
    ip="$(printf '%s' "$line" | awk '{print $2}' | tr -d '()')"
    is_valid_ipv4 "$ip" && { FOUND_IP="$ip"; return 0; }
  done < <(arp -a 2>/dev/null)
  return 1
}

# Scan, filter by model pattern, let the user pick if multiple. Sets FOUND_IP.
# Records any unauthorized hosts in the global UNAUTH_HOSTS array.
scan_and_pick() {
  local pat="$1" l status model ip i c
  UNAUTH_HOSTS=()
  log "Scanning $SUBNET_CIDR for adb-enabled devices..."
  local SCAN=() MATCH=()
  while IFS= read -r l; do [[ -n "$l" ]] && SCAN+=("$l"); done < <(scan_adb_hosts)
  [[ "${#SCAN[@]}" -eq 0 ]] && { no_device_message; return 1; }

  for l in "${SCAN[@]}"; do
    status="$(printf '%s' "$l" | cut -f2)"
    ip="$(printf '%s' "$l" | cut -f1)"
    if [[ "$status" == "unauth" ]]; then UNAUTH_HOSTS+=("$ip"); continue; fi
    model="$(printf '%s' "$l" | cut -f4)"
    printf '%s' "$model" | grep -qiE "$pat" && MATCH+=("$l")
  done

  if [[ "${#MATCH[@]}" -eq 0 ]]; then
    no_device_message
    return 1
  fi
  if [[ "${#MATCH[@]}" -eq 1 ]]; then
    FOUND_IP="$(printf '%s' "${MATCH[0]}" | cut -f1)"
    ok "Found $(printf '%s' "${MATCH[0]}" | cut -f4) at $FOUND_IP"
    return 0
  fi

  echo "Multiple devices found:"
  i=0
  while [[ "$i" -lt "${#MATCH[@]}" ]]; do
    printf '  %d) %-28s %s\n' "$((i+1))" \
      "$(printf '%s' "${MATCH[$i]}" | cut -f4)" "$(printf '%s' "${MATCH[$i]}" | cut -f1)"
    i=$((i+1))
  done
  printf 'Select [1]: '; read -r c || true; [[ -z "${c:-}" ]] && c=1
  if printf '%s' "$c" | grep -qE '^[0-9]+$' && [[ "$c" -ge 1 && "$c" -le "${#MATCH[@]}" ]]; then
    FOUND_IP="$(printf '%s' "${MATCH[$((c-1))]}" | cut -f1)"; return 0
  fi
  warn "Invalid choice."; return 1
}

resolve_known() {
  local rec="$1" serial model macs ips ip mac l status sip ss
  serial="$(printf '%s' "$rec" | cut -f1)"
  model="$(printf '%s' "$rec" | cut -f2)"
  macs="$(printf '%s' "$rec" | cut -f3)"
  ips="$(printf '%s' "$rec" | cut -f4)"
  UNAUTH_HOSTS=()
  log "Locating '$model'..."

  # Try every remembered IP (newest first) — covers multiple networks/locations.
  for ip in $(printf '%s' "$ips" | tr ',' ' '); do
    is_valid_ipv4 "$ip" || continue
    log "  trying IP $ip ..."
    if [[ "$(ip_state "$ip")" == "device" ]] && [[ "$(ip_serial "$ip")" == "$serial" ]]; then
      FOUND_IP="$ip"; ok "Found at $ip"; return 0
    fi
  done

  # Try every remembered MAC.
  for mac in $(printf '%s' "$macs" | tr ',' ' '); do
    [[ -z "$mac" ]] && continue
    if find_ip_by_mac "$mac" \
       && [[ "$(ip_state "$FOUND_IP")" == "device" ]] && [[ "$(ip_serial "$FOUND_IP")" == "$serial" ]]; then
      ok "Found by MAC at $FOUND_IP"; return 0
    fi
  done

  log "  scanning to locate by serial..."
  while IFS= read -r l; do
    [[ -z "$l" ]] && continue
    status="$(printf '%s' "$l" | cut -f2)"
    sip="$(printf '%s' "$l" | cut -f1)"
    [[ "$status" == "unauth" ]] && { UNAUTH_HOSTS+=("$sip"); continue; }
    ss="$(printf '%s' "$l" | cut -f3)"
    [[ "$ss" == "$serial" ]] && { FOUND_IP="$sip"; ok "Found at $sip"; return 0; }
  done < <(scan_adb_hosts)

  warn "Could not locate '$model' on this network."
  no_device_message
  return 1
}

# Read the phone's Wi-Fi IPv4 (over an existing adb connection). Empty if none.
adb_wifi_ip() {
  adb -s "$1" shell ip -f inet addr show wlan0 2>/dev/null \
    | awk '/inet /{print $2}' | cut -d/ -f1 | tr -d '\r' | head -1
}

# Connect via a USB cable. If the phone is on Wi-Fi, switch to wireless adb so
# the cable can be unplugged; otherwise mirror over USB directly.
# Sets FOUND_IP (wireless) or USB_SERIAL (cable). Returns 1 on failure.
connect_via_usb() {
  USB_SERIAL=""
  adb start-server >/dev/null 2>&1 || true

  local l serial state usb=() pick c wifi
  while IFS= read -r l; do
    serial="$(printf '%s' "$l" | awk '{print $1}')"
    state="$(printf '%s' "$l" | awk '{print $2}')"
    [[ -z "$serial" || "$state" != "device" ]] && continue
    case "$serial" in *:*) continue ;; esac      # skip wireless (ip:port) entries
    usb+=("$serial")
  done < <(adb devices | sed '1d')

  if [[ "${#usb[@]}" -eq 0 ]]; then
    red_box "No USB device detected." \
            "Plug the phone in with a USB cable, and on the phone" \
            "ACCEPT the 'Allow USB debugging' prompt, then try again."
    return 1
  fi

  pick="${usb[0]}"
  if [[ "${#usb[@]}" -gt 1 ]]; then
    echo "USB devices:"; local i=0
    while [[ "$i" -lt "${#usb[@]}" ]]; do
      printf '  %d) %s (%s)\n' "$((i+1))" "${usb[$i]}" \
        "$(adb -s "${usb[$i]}" shell getprop ro.product.model 2>/dev/null | tr -d '\r')"
      i=$((i+1))
    done
    printf 'Select [1]: '; read -r c || true; [[ -z "${c:-}" ]] && c=1
    if printf '%s' "$c" | grep -qE '^[0-9]+$' && [[ "$c" -ge 1 && "$c" -le "${#usb[@]}" ]]; then
      pick="${usb[$((c-1))]}"
    else warn "Invalid choice."; return 1; fi
  fi
  ok "USB device: $pick"

  # Try to move to wireless so the cable becomes optional.
  wifi="$(adb_wifi_ip "$pick")"
  if is_valid_ipv4 "$wifi"; then
    log "Phone Wi-Fi IP is $wifi — enabling wireless adb (tcpip $ADB_PORT)..."
    adb -s "$pick" tcpip "$ADB_PORT" >/dev/null 2>&1 || true
    sleep 2
    if adb connect "${wifi}:${ADB_PORT}" 2>&1 | grep -qiE 'connected to|already connected'; then
      FOUND_IP="$wifi"
      ok "Switched to wireless at $wifi — you can unplug the USB cable now."
      return 0
    fi
    warn "Wireless switch failed; mirroring over the USB cable instead."
  else
    warn "Phone has no Wi-Fi IP; mirroring over the USB cable."
  fi

  USB_SERIAL="$pick"
  return 0
}

# ----------------------------- Selection -----------------------------
interactive_select() {
  db_load
  local n="${#DB_REC[@]}" i=0 rec model last_ip seen def choice p mc inip dn drec dserial dmodel

  echo
  printf '%s== Saved devices ==%s\n' "$C_INFO" "$C_RST"
  [[ "$n" -eq 0 ]] && echo "  (none yet — your first connection will be saved here)"
  local ips first_ip extra
  while [[ "$i" -lt "$n" ]]; do
    rec="${DB_REC[$i]}"
    model="$(printf '%s' "$rec" | cut -f2)"
    ips="$(printf '%s' "$rec" | cut -f4)"
    seen="$(printf '%s' "$rec" | cut -f5)"
    first_ip="${ips%%,*}"
    extra="$(printf '%s' "$ips" | awk -F, '{print NF-1}')"
    [[ "${extra:-0}" -gt 0 ]] && first_ip="${first_ip} (+${extra} more)"
    printf '  %d) %-28s  ip: %-22s  seen: %s\n' "$((i+1))" "$model" "$first_ip" "$seen"
    i=$((i+1))
  done
  echo "  ---"
  echo "  u) Connect via USB cable"
  echo "  i) Connect by IP address directly"
  echo "  p) Search by model pattern"
  echo "  m) Connect by MAC address"
  echo "  s) Scan for ANY device (wireless debugging / scrcpy)"
  echo "  d) Forget a saved device"
  echo "  q) Quit"

  def="s"; [[ "$n" -ge 1 ]] && def="1"
  printf 'Select [%s]: ' "$def"; read -r choice || true; [[ -z "${choice:-}" ]] && choice="$def"

  case "$choice" in
    q|Q) exit 0 ;;
    u|U) connect_via_usb ;;
    i|I) printf 'IP address: '; read -r inip || true
         if is_valid_ipv4 "${inip:-}"; then FOUND_IP="$inip"; ok "Using $FOUND_IP"; return 0
         else warn "Invalid IP address: '${inip:-}'"; return 1; fi ;;
    p|P) printf 'Model pattern [%s]: ' "$MODEL_MATCH"; read -r p || true
         [[ -z "${p:-}" ]] && p="$MODEL_MATCH"; scan_and_pick "$p" ;;
    m|M) printf 'MAC address: '; read -r mc || true; [[ -z "${mc:-}" ]] && return 1
         if find_ip_by_mac "$mc"; then ok "Found at $FOUND_IP"; return 0
         else warn "MAC not found on this network."; return 1; fi ;;
    s|S) scan_and_pick ".*" ;;
    d|D) if [[ "$n" -eq 0 ]]; then warn "No saved devices to delete."; return 1; fi
         printf 'Forget which number? '; read -r dn || true
         if printf '%s' "${dn:-}" | grep -qE '^[0-9]+$' && [[ "$dn" -ge 1 && "$dn" -le "$n" ]]; then
           drec="${DB_REC[$((dn-1))]}"
           dserial="$(printf '%s' "$drec" | cut -f1)"; dmodel="$(printf '%s' "$drec" | cut -f2)"
           db_delete "$dserial"; ok "Removed '$dmodel' from the device list."
         else warn "Invalid number."; fi
         return 1 ;;
    *)   if printf '%s' "$choice" | grep -qE '^[0-9]+$' && [[ "$choice" -ge 1 && "$choice" -le "$n" ]]; then
           resolve_known "${DB_REC[$((choice-1))]}"
         else warn "Invalid choice."; return 1; fi ;;
  esac
}

auto_select() {
  FOUND_IP=""
  db_load
  local rec serial ips ip
  for rec in "${DB_REC[@]:-}"; do
    [[ -z "$rec" ]] && continue
    serial="$(printf '%s' "$rec" | cut -f1)"; ips="$(printf '%s' "$rec" | cut -f4)"
    for ip in $(printf '%s' "$ips" | tr ',' ' '); do
      is_valid_ipv4 "$ip" || continue
      if [[ "$(ip_state "$ip")" == "device" ]] && [[ "$(ip_serial "$ip")" == "$serial" ]]; then
        FOUND_IP="$ip"; ok "Found known device at $ip"; return 0
      fi
    done
  done
  [[ -n "${TARGET_MAC:-}" ]] && find_ip_by_mac "$TARGET_MAC" && return 0
  scan_and_pick "$MODEL_MATCH"
}

# ----------------------------- Connect and mirror -----------------------------
# Mirror an adb target (either "ip:port" for wireless, or a USB serial).
# Returns non-zero on any failure so the caller can go back to the menu.
mirror_target() {
  local target="$1" wireless="$2" out state serial model mac ip kind
  kind="$([[ "$wireless" == "1" ]] && echo wireless || echo USB)"

  if [[ "$wireless" == "1" ]]; then
    log "Connecting to $target ..."
    out="$(adb connect "$target" 2>&1)" || true
    printf '    %s\n' "$out"
    if ! printf '%s' "$out" | grep -qiE 'connected to|already connected'; then
      warn "adb connection failed for $target."
      return 1
    fi
  fi

  # Verify the device is authorized / ready for scrcpy.
  state="$(adb -s "$target" get-state 2>/dev/null | tr -d '\r')"
  if [[ "$state" != "device" ]] || ! adb -s "$target" shell true >/dev/null 2>&1; then
    red_box "Device '$target' is NOT ready for scrcpy." \
            "adb state: ${state:-offline} (unauthorized or offline)." \
            "" \
            "On the phone, accept the debugging authorization prompt," \
            "then choose it again from the menu."
    return 1
  fi
  ok "Device is authorized and scrcpy-ready."

  # Save / refresh the device in the database.
  serial="$(adb -s "$target" shell getprop ro.serialno 2>/dev/null | tr -d '\r')"
  if [[ -n "$serial" ]]; then
    model="$(adb -s "$target" shell getprop ro.product.manufacturer 2>/dev/null | tr -d '\r') $(adb -s "$target" shell getprop ro.product.model 2>/dev/null | tr -d '\r')"
    if [[ "$wireless" == "1" ]]; then
      ip="${target%:*}"; mac="$(get_ip_mac "$ip")"
    else
      ip="$(adb_wifi_ip "$target")"; is_valid_ipv4 "$ip" || ip=""
      mac=""; [[ -n "$ip" ]] && mac="$(get_ip_mac "$ip")"
    fi
    db_upsert "$serial" "$model" "$mac" "$ip"
    ok "Saved '$model' to the device list."
  fi

  log "Launching scrcpy ($kind) ... close its window to return to the menu."
  local -a sc_args=(--serial "$target")
  [[ -n "$SCRCPY_MAX_SIZE" ]] && sc_args+=(--max-size "$SCRCPY_MAX_SIZE")
  if [[ -n "$SCRCPY_BIT_RATE" ]]; then
    # Flag name changed in scrcpy 2.0 (--bit-rate -> --video-bit-rate).
    if scrcpy --help 2>&1 | grep -q -- '--video-bit-rate'; then
      sc_args+=(--video-bit-rate "$SCRCPY_BIT_RATE")
    else
      sc_args+=(--bit-rate "$SCRCPY_BIT_RATE")
    fi
  fi
  # shellcheck disable=SC2206  # intentional word-splitting for extra flags
  [[ -n "$SCRCPY_EXTRA_ARGS" ]] && sc_args+=($SCRCPY_EXTRA_ARGS)
  scrcpy "${sc_args[@]}" || warn "scrcpy exited with an error."
  return 0
}

# Red box shown when no device could be selected/found.
no_device_message() {
  if [[ "${#UNAUTH_HOSTS[@]:-0}" -gt 0 ]]; then
    red_box "A device was found but adb is NOT AUTHORIZED:" \
            "  ${UNAUTH_HOSTS[*]}" \
            "" \
            "On the phone: open Developer options > Wireless debugging," \
            "and ACCEPT the authorization prompt for this computer." \
            "Then run this script again."
  else
    red_box "!!  NO DEVICE FOUND  !!" \
            "" \
            "On the phone, enable WIRELESS DEBUGGING:" \
            "  Settings > Developer options > Wireless debugging  = ON" \
            "" \
            "Make sure the phone is on the SAME Wi-Fi as this Mac." \
            "First time only: connect via USB once and run:" \
            "  adb tcpip $ADB_PORT"
  fi
}

# ----------------------------- main -----------------------------
# Run one round: select a target and mirror it. Returns non-zero on any problem
# (so the interactive loop can simply continue back to the menu).
run_once() {
  FOUND_IP=""; USB_SERIAL=""; UNAUTH_HOSTS=()

  if [[ -t 0 && -t 1 ]]; then
    # Handlers (scan/resolve/usb) already report their own failures.
    interactive_select || return 1
  else
    auto_select || true
  fi

  if [[ -n "${USB_SERIAL:-}" ]]; then
    mirror_target "$USB_SERIAL" 0
  elif [[ -n "${FOUND_IP:-}" ]]; then
    mirror_target "${FOUND_IP}:${ADB_PORT}" 1
  else
    return 1
  fi
}

main() {
  ensure_deps
  detect_network

  if [[ -t 0 && -t 1 ]]; then
    # Interactive: never exit on error — always fall back to the menu.
    while true; do
      run_once || warn "Back to the main menu."
      echo
    done
  else
    run_once || exit 1
  fi
}

main "$@"
