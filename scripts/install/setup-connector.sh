#!/bin/bash
# One-step connector setup for MetaTrader on macOS and Linux (Wine).
# It finds the MetaTrader data folder, closes MetaTrader, installs the verified EA, attaches it to a
# chart with your connector settings and DLL imports allowed for this EA only (so no WebRequest
# allow-list is needed), switches Algo Trading on, and starts MetaTrader again.
#
# Normally started by the downloaded setup file, which sets:
#   CONNECTOR_SETUP        base64 of {"platform","ingest_url","connector_id","connector_secret","secret_version"}
#   CONNECTOR_RELEASE_TAG  release to install, for example v1.0.7
#   CONNECTOR_ASSET_BASE   only a loopback http address (tests) is honoured; the assets always come from the
#                          GitHub release of CONNECTOR_RELEASE_TAG
#   CONNECTOR_SETUP_FILE   the downloaded setup file; deleted after success (it holds the secret)
# Options: --data-dir DIR (pick the terminal data folder), --no-restart, --yes (no questions).
#
# Update mode (--update, started by the downloaded update file; no secret, no account data) needs only
# CONNECTOR_RELEASE_TAG. It finds every terminal that has the connector EA, keeps each
# one's build (standard or no-DLL), verifies the release checksums, replaces only the EA file, and restarts the
# terminals it had to close. Charts, inputs and account data are never changed. Open positions and
# orders are never touched. It reads the connector settings from the connector's own chart only to sign the
# same setup ping the setup sends (the new installer version); the secret is never printed or sent.
# Bash 3.2 compatible (macOS). Never prints the connector secret.
set -euo pipefail
umask 077

DATA_DIR_OVERRIDE=""
RESTART=1
ASSUME_YES=0
UPDATE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --data-dir) DATA_DIR_OVERRIDE="${2:-}"; shift 2 ;;
    --no-restart) RESTART=0; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --update) UPDATE=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

say() { printf '%s\n' "$*"; }
TAB="$(printf '\t')"
BOM="$(printf '\357\273\277')"           # UTF-8 byte order mark
crlf() { awk '{printf "%s\r\n", $0}'; }   # portable (BSD sed has no \r)
# Setup ping: a signed progress report (step, ok/fail, a short reason code, installer version, OS: never the
# secret or account data), so a stalled setup shows where it stopped. A failed ping never affects setup.
PING_READY=0; PING_FAILURES=0; STEP=started; FAIL_REASON=""
WIRE="$(printf '\130\055\106\151\156\141\164\151\143\055')"   # request header prefix, spelled out like REPO below (installer files carry no brand name)
step_fail_reason() {
  case "$STEP" in
    found_terminal) printf terminal_not_found ;;
    closed_terminal) printf terminal_still_running ;;
    installed_ea) printf ea_install_failed ;;
    attached_chart) printf chart_write_failed ;;
    enabled_algo) printf algo_flag_failed ;;
    restarted) printf terminal_start_failed ;;
    *) printf setup_failed ;;
  esac
}
fail_code() { # REASON MESSAGE...
  local code="$1"; shift
  printf 'Setup stopped: %s\n' "$*" >&2
  ping_setup "$STEP" fail "$code"
  exit 1
}
fail() { fail_code "${FAIL_REASON:-$(step_fail_reason)}" "$@"; }

# The release build writes its own tag and commit here (release_stamp.ps1).
STAMPED_TAG='__CONNECTOR_RELEASE_TAG__'
STAMPED_COMMIT='__CONNECTOR_RELEASE_COMMIT__'

# ---- 1. Settings -----------------------------------------------------------------------------
TAG="${CONNECTOR_RELEASE_TAG:-}"
printf '%s' "$TAG" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || fail "invalid release tag."
# Release files come from the release itself. Only a loopback http address may replace that (tests): the
# checksum list and the EA must not be trusted just because the environment (or a tampered setup file) names a host.
REPO="$(printf '\106\151\156\141\164\151\143\117\122\107\057\106\151\156\141\164\151\143\115\124\103\157\156\156\145\143\164\157\162')"
ASSET_BASE="https://github.com/$REPO/releases/download/$TAG"
LOOPBACK=0
if printf '%s' "${CONNECTOR_ASSET_BASE:-}" | grep -Eq '^http://(127\.0\.0\.1|localhost)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'; then
  ASSET_BASE="$CONNECTOR_ASSET_BASE"; LOOPBACK=1
fi
# Never follow a redirect to plain http; a loopback test server needs http for the first request only.
if [ "$LOOPBACK" = 1 ]; then CURL_PROTO='=https,http'; else CURL_PROTO='=https'; fi
download() { curl -fsSL --proto "$CURL_PROTO" --proto-redir '=https' --retry 2 --max-time 120 -o "$2" "$ASSET_BASE/$1"; }

# HMAC-SHA256 (hex) of $1 with CONNECTOR_SECRET, built from openssl's plain SHA-256 so the secret never appears on a command line.
hmac_sha256_hex() {
  local keyhex i=0 b byte ipad="" opad="" inner
  if [ ${#CONNECTOR_SECRET} -gt 64 ]; then
    keyhex="$(printf '%s' "$CONNECTOR_SECRET" | openssl dgst -sha256 -r | cut -c1-64)"
  else
    keyhex="$(printf '%s' "$CONNECTOR_SECRET" | od -An -v -tx1 | tr -d ' \n')"
  fi
  while [ ${#keyhex} -lt 128 ]; do keyhex="${keyhex}00"; done
  while [ $i -lt 128 ]; do
    b=$((16#${keyhex:$i:2}))
    printf -v byte '%02x' $((b ^ 54)); ipad="$ipad\\x$byte"
    printf -v byte '%02x' $((b ^ 92)); opad="$opad\\x$byte"
    i=$((i + 2))
  done
  inner="$( { printf "$ipad"; printf '%s' "$1"; } | openssl dgst -sha256 -binary | od -An -v -tx1 | tr -d ' \n')"
  { printf "$opad"; printf "$(printf '%s' "$inner" | sed 's/../\\x&/g')"; } | openssl dgst -sha256 -r | cut -c1-64
}

ping_setup() { # STEP STATUS [REASON]
  [ "$PING_READY" = 1 ] || return 0
  local reason="" body sig
  [ -n "${3:-}" ] && reason="\"reason\":\"$3\","
  body="{\"payload\":{\"installer_version\":\"${TAG#v}\",\"os\":\"$PING_OS\",${reason}\"source\":\"installer\",\"status\":\"$2\",\"step\":\"$1\"},\"platform\":\"$PLATFORM\",\"secret_version\":$SECRET_VERSION,\"sequence\":0}"
  sig="$(hmac_sha256_hex "$body" 2>/dev/null)" && [ ${#sig} = 64 ] || { PING_READY=0; return 0; }
  # Short timeouts; two failures in a row (offline) end the pings.
  if printf '%s' "$body" | curl -fsS --max-time 5 --connect-timeout 3 --proto "$PING_PROTO" --proto-redir '=https' -o /dev/null \
      -H 'Content-Type: application/json' -H "${WIRE}Timestamp: $(date +%s)" -H "${WIRE}Signature: $sig" \
      --data-binary @- "$PING_URL" >/dev/null 2>&1; then
    PING_FAILURES=0
  else
    PING_FAILURES=$((PING_FAILURES + 1)); [ $PING_FAILURES -lt 2 ] || PING_READY=0
  fi
  return 0
}

valid_settings() { # INGEST_URL CONNECTOR_ID CONNECTOR_SECRET SECRET_VERSION are set and well formed
  printf '%s' "$INGEST_URL" | grep -Eq '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/[A-Za-z0-9._~/%-]*$' || { SETTINGS_PROBLEM="ingest URL"; return 1; }
  printf '%s' "$CONNECTOR_ID" | grep -Eq '^[A-Za-z0-9-]{8,64}$' || { SETTINGS_PROBLEM="connector id"; return 1; }
  { [ ${#CONNECTOR_SECRET} -le 256 ] && printf '%s' "$CONNECTOR_SECRET" | grep -Eq '^[A-Za-z0-9_=+/.-]{16,}$'; } || { SETTINGS_PROBLEM="connector secret"; return 1; }
  printf '%s' "$SECRET_VERSION" | grep -Eq '^[0-9]{1,6}$' || { SETTINGS_PROBLEM="secret version"; return 1; }
}

# Pings go to the connector's own ingest URL; only a loopback http address may replace it (tests), and
# CONNECTOR_SETUP_PING=off (or no openssl / curl) turns them off.
init_ping() {
  PING_READY=0; PING_FAILURES=0
  PING_URL="$INGEST_URL/setup-ping"; PING_PROTO='=https'
  if printf '%s' "${CONNECTOR_PING_BASE:-}" | grep -Eq '^http://(127\.0\.0\.1|localhost)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'; then
    PING_URL="$CONNECTOR_PING_BASE/setup-ping"; PING_PROTO='=https,http'
  fi
  if [ "${CONNECTOR_SETUP_PING:-on}" != off ] && command -v openssl >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then PING_READY=1; fi
  if [ "$(uname -s)" = Darwin ]; then PING_OS=macos; else PING_OS=linux; fi
}

set_platform() { # PLATFORM -> EA_NAME EA_FILE NODLL_FILE MQL EXE APP_NAME
  if [ "$PLATFORM" = mt5 ]; then
    EA_NAME=MT5ConnectorEA; EA_FILE=MT5ConnectorEA.ex5; NODLL_FILE=MT5ConnectorEANoDLL.ex5; MQL=MQL5; EXE=terminal64.exe; APP_NAME="MetaTrader 5"
  else
    EA_NAME=MT4ConnectorEA; EA_FILE=MT4ConnectorEA.ex4; NODLL_FILE=MT4ConnectorEANoDLL.ex4; MQL=MQL4; EXE=terminal.exe; APP_NAME="MetaTrader 4"
  fi
}

if [ "$UPDATE" = 0 ]; then
[ -n "${CONNECTOR_SETUP:-}" ] || fail "no connector settings. Download the setup file again from the connect page."
CONFIG="$(printf '%s' "$CONNECTOR_SETUP" | base64 --decode 2>/dev/null || printf '%s' "$CONNECTOR_SETUP" | base64 -D 2>/dev/null)" \
  || fail "the connector settings are damaged. Download the setup file again."
json_field() { # flat JSON only: "key":"string" or "key":number
  printf '%s' "$CONFIG" | tr -d '\n' | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p"
}
PLATFORM="$(json_field platform)"
INGEST_URL="$(json_field ingest_url)"
CONNECTOR_ID="$(json_field connector_id)"
CONNECTOR_SECRET="$(json_field connector_secret)"
SECRET_VERSION="$(json_field secret_version)"
case "$PLATFORM" in mt4|mt5) ;; *) fail "unknown platform in the settings." ;; esac
valid_settings || fail "invalid $SETTINGS_PROBLEM in the settings."
set_platform
init_ping
ping_setup started ok
else
  PLATFORM=mt5; set_platform   # run_update goes through both platforms
fi

# ---- 2. Find the terminal data folder -------------------------------------------------------
# Data folders live inside Wine prefixes: normal installs under users/*/AppData/Roaming/MetaQuotes/Terminal/<id>,
# portable installs next to the terminal executable.
prefix_roots() {
  local h="$HOME"
  [ -n "${WINEPREFIX:-}" ] && printf '%s\n' "$WINEPREFIX"
  printf '%s\n' "$h/Library/Application Support/net.metaquotes.wine.metatrader5" \
    "$h/Library/Application Support/net.metaquotes.wine.metatrader4" \
    "$h/.mt5" "$h/.mt4" "$h/.wine"
  local d
  for d in "$h/Library/Application Support/CrossOver/Bottles"/* "$h/.local/share/wineprefixes"/* \
           "$h/.PlayOnLinux/wineprefix"/* "$h/.local/share/bottles/bottles"/* \
           "$h/.var/app/com.usebottles.bottles/data/bottles/bottles"/*; do
    [ -d "$d" ] && printf '%s\n' "$d"
  done
  return 0
}

list_data_dirs() {
  local root d
  prefix_roots | while IFS= read -r root; do
    [ -d "$root/drive_c" ] || continue
    for d in "$root"/drive_c/users/*/AppData/Roaming/MetaQuotes/Terminal/*/ \
             "$root"/drive_c/users/*/"Application Data"/MetaQuotes/Terminal/*/ \
             "$root/drive_c/Program Files"/*/ "$root/drive_c/Program Files (x86)"/*/; do
      d="${d%/}"
      [ -d "$d/$MQL/Experts" ] || continue
      # A portable install folder is only a data folder when it holds the terminal itself.
      case "$d" in */"Program Files"*) [ -f "$d/$EXE" ] || continue ;; esac
      printf '%s\t%s\n' "$root" "$d"
    done
  done
}

# Newest activity wins: the folder whose logs changed last is the terminal the trader uses.
activity() {
  local newest=0 f t
  for f in "$1/logs" "$1/$MQL/Logs" "$1/$MQL/logs" "$1/config"; do
    [ -e "$f" ] || continue
    t="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)"
    [ "$t" -gt "$newest" ] && newest="$t"
  done
  printf '%s' "$newest"
}

# Is the terminal of $PREFIX running?
running() {
  local pid env want
  # Wine shows Windows processes by their command line: "terminal64.exe ..." or "C:\\...\\terminal64.exe ...".
  for pid in $(pgrep -f "(^|[\\\\/])${EXE%.exe}\\.exe( |\$)" 2>/dev/null || true); do
    # On Linux only count terminals of this Wine prefix (other prefixes are other installs).
    if [ -n "$PREFIX" ] && [ -r "/proc/$pid/environ" ]; then
      env="$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^WINEPREFIX=//p' | head -n1)"
      want="${env:-$HOME/.wine}"
      [ "${want%/}" = "${PREFIX%/}" ] || continue
    fi
    return 0
  done
  return 1
}
scan_data_dirs() {
  local best=-1 root d t
  PREFIX=""; DATA=""; count=0; CANDIDATES=""
  while IFS="$TAB" read -r root d; do
    [ -n "$d" ] || continue
    count=$((count + 1))
    t="$(activity "$d")"
    CANDIDATES="$CANDIDATES$t$TAB$root$TAB$d
"
    if [ "$t" -gt "$best" ]; then best="$t"; PREFIX="$root"; DATA="$d"; fi
  done <<EOF
$(list_data_dirs)
EOF
}

# Several terminals on one computer (the broker's own, MetaQuotes', a prop firm's) is normal: never guess
# silently. List them with the account server each last used; the trader picks (Enter = the one used most
# recently). Without a keyboard (--yes, no terminal) the most recent is used and the list says how to pick another.
describe_data_dir() { # data folder, last-activity epoch -> "server, last used ..."
  local server when=""
  server="$(last_server "$1")"
  [ -n "$server" ] || server="not logged in yet"
  when="$(date -d "@$2" '+%Y-%m-%d %H:%M' 2>/dev/null || date -r "$2" '+%Y-%m-%d %H:%M' 2>/dev/null || true)"
  printf '%s' "$server"
  if [ -n "$when" ]; then printf ', last used %s' "$when"; fi
  return 0
}
choose_data_dir() {
  [ "$count" -gt 1 ] || return 0
  local sorted i=0 line t root d answer="" pick
  sorted="$(printf '%s' "$CANDIDATES" | sort -t "$TAB" -k1,1nr)"
  say "Found $count $APP_NAME terminals on this computer:"
  while IFS="$TAB" read -r t root d; do
    [ -n "$d" ] || continue
    i=$((i + 1))
    say "  $i) $d"
    say "     $(describe_data_dir "$d" "$t")"
  done <<EOF
$sorted
EOF
  if [ "$ASSUME_YES" = 0 ] && [ -t 0 ]; then
    ping_setup started ok waiting_choose_terminal   # the last finished step: reads as waiting for the trader, not failed
    printf 'Which one do you trade in? Enter its number [1]: '
    read -r answer || true
    case "$answer" in
      "") pick=1 ;;
      *[!0-9]*) fail "that is not one of the numbers above. Run this setup file again." ;;
      *) pick="$answer" ;;
    esac
    if [ "$pick" -lt 1 ] || [ "$pick" -gt "$count" ]; then fail "that is not one of the numbers above. Run this setup file again."; fi
  else
    pick=1
    say "Using number 1, the most recently used. To pick another, run the setup with --data-dir <folder>."
  fi
  line="$(printf '%s' "$sorted" | sed -n "${pick}p")"
  PREFIX="$(printf '%s' "$line" | cut -f2)"; DATA="$(printf '%s' "$line" | cut -f3)"
}

# ---- Text helpers (profiles and ini files keep their own encoding) ---------------------------------
# MT5 profiles are UTF-16LE text (MQL5/Profiles/Charts/<profile>); MT4 profiles are ANSI text (profiles/<profile>).
from_mt() { if [ "$PLATFORM" = mt5 ]; then iconv -f UTF-16LE -t UTF-8 "$1" | sed "1s/^$BOM//" | tr -d '\r'; else tr -d '\r' < "$1"; fi; }
to_mt() { # stdin (UTF-8, LF) -> $1 in the terminal's encoding, CRLF
  if [ "$PLATFORM" = mt5 ]; then
    { printf '%s' "$BOM"; crlf; } | iconv -f UTF-8 -t UTF-16LE > "$1.tmp"
  else
    crlf > "$1.tmp"
  fi
  mv -f "$1.tmp" "$1"
}
ini_get() { # file section key
  from_ini "$1" | awk -v s="[$2]" -v k="$3" -F= '$0==s{f=1;next} /^\[/{f=0} f&&$1==k{print substr($0,length(k)+2);exit}'
}
from_ini() { if [ "$(head -c 2 "$1" | od -An -tx1 | tr -d ' ')" = fffe ]; then iconv -f UTF-16LE -t UTF-8 "$1" | sed "1s/^$BOM//" | tr -d '\r'; else tr -d '\r' < "$1"; fi; }
ini_set() { # file section key value (keeps the file's encoding; creates the section when missing)
  local f="$1" utf16=0 body
  [ -f "$f" ] && [ "$(head -c 2 "$f" | od -An -tx1 | tr -d ' ')" = fffe ] && utf16=1
  body="$( { [ -f "$f" ] && from_ini "$f"; } || true)"
  body="$(printf '%s\n' "$body" | awk -v s="[$2]" -v k="$3" -v v="$4" -F= '
    $0==s {print; f=1; seen=1; next}
    /^\[/ { if (f && !done) {print k"="v; done=1} f=0 }
    f && $1==k { if (!done) {print k"="v; done=1}; next }
    {print}
    END { if (!seen) {print s; print k"="v} else if (f && !done) print k"="v }')"
  if [ "$utf16" = 1 ]; then
    { printf '%s' "$BOM"; printf '%s\n' "$body" | sed '/^$/d' | crlf; } | iconv -f UTF-8 -t UTF-16LE > "$f.tmp"
  else
    printf '%s\n' "$body" | sed '/^$/d' | crlf > "$f.tmp"
  fi
  mv -f "$f.tmp" "$f"
}

# The account server the terminal last used; empty when unknown. MT5 writes it to config/common.ini. MT4's
# settings files are binary: it keeps history/<server>/symbols.raw for each server it has used.
last_server() { # data folder
  if [ "$PLATFORM" = mt5 ]; then
    if [ -f "$1/config/common.ini" ]; then ini_get "$1/config/common.ini" Common Server 2>/dev/null || true; fi
    return 0
  fi
  local f
  f="$(ls -t "$1"/history/*/symbols.raw "$1"/History/*/symbols.raw 2>/dev/null | head -n1 || true)"
  if [ -n "$f" ]; then basename "$(dirname "$f")"; fi
  return 0
}

# The chart folder of the profile the terminal last used. Sets PROFILE and PROFILE_DIR.
find_profile_dir() { # DATA
  local config profiles
  config="$(pick_dir "$1/config" "$1/Config")"
  if [ "$PLATFORM" = mt5 ]; then
    PROFILE="$( [ -f "$config/common.ini" ] && ini_get "$config/common.ini" Charts ProfileLast || true)"
    [ -n "$PROFILE" ] || PROFILE=Default
    PROFILE_DIR="$(ci_child "$(ci_child "$(pick_dir "$1/MQL5/Profiles" "$1/MQL5/profiles")" Charts)" "$PROFILE")"
  else
    profiles="$(pick_dir "$1/profiles" "$1/Profiles")"
    PROFILE="$( [ -f "$profiles/lastprofile.ini" ] && head -n1 "$profiles/lastprofile.ini" | tr -d '\r\n' || true)"
    [ -n "$PROFILE" ] || PROFILE=default
    PROFILE_DIR="$(ci_child "$profiles" "$PROFILE")"
  fi
}

# A chart is only opened when its symbol exists at the broker (a chart for a missing symbol is dropped and the
# EA never runs). With no chart to copy, use a symbol this terminal already holds history for (prefer EURUSD*).
pick_chart_symbol() { # data folder -> symbol name
  local server dir list="" sym=""
  server="$(last_server "$1")"
  if [ -n "$server" ]; then
    if [ "$PLATFORM" = mt5 ]; then
      dir="$(pick_dir "$1/bases/$server/history" "$1/Bases/$server/history")"
      [ -d "$dir" ] && list="$(ls "$dir" 2>/dev/null)"
    else
      dir="$(pick_dir "$1/history/$server" "$1/History/$server")"
      [ -d "$dir" ] && list="$(ls "$dir" 2>/dev/null | sed -nE 's/^(.*[^0-9])(1|5|15|30|60|240|1440|10080|43200)\.hst$/\1/p' | sort -u)"
    fi
  fi
  sym="$(printf '%s\n' "$list" | grep -E '^EURUSD' | head -n1 || true)"
  [ -n "$sym" ] || sym="$(printf '%s\n' "$list" | grep -E '^[A-Za-z0-9._#-]+$' | head -n1 || true)"
  printf '%s' "${sym:-EURUSD}"
}

# Wine keeps the case the terminal created (config or Config, Logs or logs).
pick_dir() { local c; for c in "$@"; do [ -d "$c" ] && { printf '%s' "$c"; return 0; }; done; printf '%s' "$1"; }
# Windows names are case-insensitive: reuse an existing folder whose name differs only in case.
ci_child() {
  local c lc; lc="$(printf '%s' "$2" | tr 'A-Z' 'a-z')"
  for c in "$1"/*/; do
    c="${c%/}"
    [ "$(basename "$c" | tr 'A-Z' 'a-z')" = "$lc" ] && { printf '%s' "$c"; return 0; }
  done
  printf '%s/%s' "$1" "$2"
}

# ---- 2b. No MetaTrader yet: offer to install the official MetaQuotes build -------------------------
# Downloads come straight from MetaQuotes (we never re-host their installers) and are checked before they run.
MQ_BASE="https://download.mql5.com/cdn/web/metaquotes.software.corp/$PLATFORM"
# SHA-256 of MetaQuotes' mt5linux.sh as reviewed on 2026-12-20; update with each review (a changed script is not run).
MT5LINUX_SHA256="f9418ed388beba4aa9e28cc552da5e1627a6812734887c89f284d0b76c101698"
NOT_FOUND="no $APP_NAME found. Install $APP_NAME, start it once and log in to your account, then run this again."
BROKER_NOTE="If your broker gives you its own $APP_NAME, answer n, install your broker's version, then run this setup file again."
INSTALL_WORK=""
cleanup_install() { [ -n "$INSTALL_WORK" ] && rm -rf "$INSTALL_WORK"; return 0; }

mq_fetch() { # name out min_bytes
  say "Downloading $1 from MetaQuotes..."
  curl -fSL --proto '=https' --tlsv1.2 --retry 2 --max-time 1800 -o "$2" "$MQ_BASE/$1" \
    || fail "could not download $APP_NAME from MetaQuotes. Check your internet connection and try again."
  local size; size="$(wc -c < "$2" | tr -d ' ')"
  [ "$size" -ge "$3" ] && [ "$size" -le 2000000000 ] || fail "the $APP_NAME download has an unexpected size. Nothing was installed."
}
magic() { head -c "$2" "$1" | od -An -tx1 | tr -d ' \n'; }

# Newest terminal executable inside a prefix (the installer picks its own folder name).
installed_terminal() {
  local root="$1" exe best="" bt=-1 t
  for exe in "$root/drive_c/Program Files"/*/"$EXE" "$root/drive_c/Program Files (x86)"/*/"$EXE"; do
    [ -f "$exe" ] || continue
    t="$(stat -c %Y "$exe" 2>/dev/null || stat -f %m "$exe" 2>/dev/null || echo 0)"
    if [ "$t" -gt "$bt" ]; then bt="$t"; best="$exe"; fi
  done
  printf '%s' "$best"
}

install_linux() {
  local prefix setup
  if [ "$PLATFORM" = mt5 ]; then prefix="$HOME/.mt5"; setup=mt5setup.exe; else prefix="$HOME/.mt4"; setup=mt4setup.exe; fi
  if ! command -v wine >/dev/null 2>&1; then
    [ "$PLATFORM" = mt5 ] || fail "$APP_NAME needs Wine on Linux. Install Wine (https://www.winehq.org), then run this setup file again."
    # MetaQuotes' own Linux script installs Wine and MetaTrader 5 into ~/.mt5 (it asks for your password for Wine).
    mq_fetch mt5linux.sh "$INSTALL_WORK/mt5linux.sh" 1000
    # The script runs with the trader's password for sudo, so only the exact script reviewed for this setup file runs.
    # (A loopback test run may name its own fixture hash.)
    local pinned="$MT5LINUX_SHA256"
    [ "$LOOPBACK" = 1 ] && [ -n "${CONNECTOR_MT5LINUX_SHA256:-}" ] && pinned="$CONNECTOR_MT5LINUX_SHA256"
    if [ "$(file_sha "$INSTALL_WORK/mt5linux.sh")" != "$pinned" ]; then
      fail "the MetaQuotes Linux installer is not the version this setup file was checked against, so it was not run. Install Wine and MetaTrader 5 yourself (https://www.metatrader5.com/en/terminal/help/start_advanced/install_linux), then run this setup file again."
    fi
    say "Running the MetaQuotes installer. Follow its steps; it asks for your password to install Wine."
    (cd "$INSTALL_WORK" && bash ./mt5linux.sh) || fail "the MetaQuotes installer did not finish. Run this setup file again to retry."
    command -v wine >/dev/null 2>&1 || fail "Wine was not installed. Install Wine (https://www.winehq.org), then run this setup file again."
  else
    mq_fetch "$setup" "$INSTALL_WORK/$setup" 1000000
    [ "$(magic "$INSTALL_WORK/$setup" 2)" = 4d5a ] || fail "the $APP_NAME installer is not a Windows program. Nothing was installed."
    say "Running the $APP_NAME installer. Follow its steps and click Finish when it is done."
    # MetaTrader needs neither .NET nor Gecko: skip Wine's offers to download them for a new prefix.
    WINEPREFIX="$prefix" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree=;mshtml=" wineboot -u >/dev/null 2>&1 || true
    # The installer's exit code under Wine says nothing reliable; the installed terminal below is the check.
    (cd "$INSTALL_WORK" && WINEPREFIX="$prefix" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree=;mshtml=" wine "./$setup") >/dev/null 2>&1 || true
  fi
  local exe; exe="$(installed_terminal "$prefix")"
  [ -n "$exe" ] || fail "$APP_NAME was not installed. Run this setup file again to retry."
  PREFIX="$prefix"
  if ! running; then
    (cd "$(dirname "$exe")" && WINEPREFIX="$prefix" WINEDEBUG=-all exec nohup wine "$EXE") </dev/null >/dev/null 2>&1 &
  fi
}

install_macos() {
  local app="/Applications/$APP_NAME.app" pkg sig
  mq_fetch "MetaTrader${PLATFORM#mt}.pkg.zip" "$INSTALL_WORK/mt.pkg.zip" 10000000
  [ "$(magic "$INSTALL_WORK/mt.pkg.zip" 4)" = 504b0304 ] || fail "the $APP_NAME download is not a zip archive. Nothing was installed."
  (cd "$INSTALL_WORK" && unzip -q mt.pkg.zip -x '._*') || fail "the $APP_NAME download could not be unpacked."
  pkg="$INSTALL_WORK/$APP_NAME.pkg"
  [ -f "$pkg" ] || fail "the $APP_NAME download holds no installer package."
  # The package must carry a valid Apple Developer ID signature issued to MetaQuotes.
  sig="$(pkgutil --check-signature "$pkg" 2>&1 || true)"
  if ! printf '%s' "$sig" | grep -q 'Status: signed by a developer certificate issued by Apple' \
    || ! printf '%s' "$sig" | grep -q 'Developer ID Installer: MetaQuotes'; then
    fail "the $APP_NAME installer is not signed by MetaQuotes. Nothing was installed."
  fi
  say "Opening the $APP_NAME installer. Follow its steps and close it when it is done."
  open -W "$pkg" || fail "the $APP_NAME installer did not finish. Run this setup file again to retry."
  [ -d "$app" ] || fail "$APP_NAME was not installed. Run this setup file again to retry."
  open -a "$APP_NAME" || true
}

offer_install() {
  if [ "$ASSUME_YES" = 1 ] || [ ! -t 0 ]; then fail_code terminal_not_found "$NOT_FOUND"; fi
  say "$BROKER_NOTE"
  ping_setup started ok waiting_install_choice
  printf '%s isn'"'"'t installed on this computer. Download and install it now? [Y/n] ' "$APP_NAME"
  local answer=""; read -r answer || true
  case "$answer" in ""|y|Y|yes|Yes|YES) ;; *) fail_code terminal_not_found "$NOT_FOUND" ;; esac
  INSTALL_WORK="$(mktemp -d "${TMPDIR:-/tmp}/metatrader-install.XXXXXX")"
  trap cleanup_install EXIT
  if [ "$(uname -s)" = Darwin ]; then install_macos; else install_linux; fi
  ping_setup started ok waiting_first_login
  printf 'Log in to your broker account in %s (File > Login to Trade Account), then press Enter here. ' "$APP_NAME"
  read -r _ || true
  # The terminal creates its data folder on first start: give it a moment.
  local i=0
  while [ $i -lt 60 ]; do
    [ -n "$(list_data_dirs)" ] && break
    sleep 2; i=$((i + 2))
  done
  cleanup_install; INSTALL_WORK=""; trap - EXIT
}

# Installation folder (for restart): portable installs are their own data folder; otherwise origin.txt names it.
find_install_dir() { # DATA PREFIX -> INSTALL_DIR PORTABLE
  INSTALL_DIR=""; PORTABLE=0
  local win unix
  if [ -f "$1/$EXE" ]; then
    INSTALL_DIR="$1"; PORTABLE=1
  elif [ -f "$1/origin.txt" ] && [ -n "$2" ]; then
    win="$(iconv -f UTF-16LE -t UTF-8 "$1/origin.txt" 2>/dev/null | tr -d '\r\n' | sed "s/^$BOM//")"
    [ -n "$win" ] || win="$(tr -d '\r\n' < "$1/origin.txt")"
    unix="$2/drive_c/$(printf '%s' "${win#?:\\}" | tr '\\' '/')"
    if [ -f "$unix/$EXE" ]; then INSTALL_DIR="$unix"; fi
  fi
}

# The terminal program can be given a startup file only when we run it ourselves (not through the macOS app).
can_pass_config() {
  if [ "$(uname -s)" = Darwin ] && open -Ra "$APP_NAME" >/dev/null 2>&1; then return 1; fi
  [ -n "$INSTALL_DIR" ] && [ -n "$PREFIX" ] && command -v wine >/dev/null 2>&1
}
windows_path() { # unix path -> the path Wine shows the terminal
  case "$1" in
    "$PREFIX/drive_c/"*) printf 'C:\\%s' "${1#"$PREFIX/drive_c/"}" | tr '/' '\\' ;;
    *) printf 'Z:%s' "$1" | tr '/' '\\' ;;
  esac
}

# Starts the terminal in INSTALL_DIR again (detached). Returns 1 when it cannot be started from here.
start_terminal() { # [MetaTrader startup file]
  if [ "$(uname -s)" = Darwin ] && open -Ra "$APP_NAME" >/dev/null 2>&1; then
    open -a "$APP_NAME" && return 0
  elif [ -n "$INSTALL_DIR" ] && [ -n "$PREFIX" ] && command -v wine >/dev/null 2>&1; then
    local args=()
    [ "$PORTABLE" = 1 ] && args=(/portable)
    [ -n "${1:-}" ] && args=(${args[@]+"${args[@]}"} "$(windows_path "$1")")
    # Detached, and holding none of this script's output streams.
    (cd "$INSTALL_DIR" && WINEPREFIX="$PREFIX" WINEDEBUG=-all exec nohup wine "$EXE" ${args[@]+"${args[@]}"}) </dev/null >/dev/null 2>&1 &
    return 0
  fi
  return 1
}

# MT5 logs "DLL loading is not allowed" with the EA's name; MT4 logs "Cannot call 'wininet.dll::...', DLL is not
# allowed" without it.
DLL_REFUSAL="ConnectorEA.*DLL loading is not allowed|'wininet\.dll::[A-Za-z]+', DLL is not allowed"

# Those lines already in the newest logs (today's files are appended to).
dll_refusals() { # DATA
  local dir log n=0
  for dir in "$(pick_dir "$1/$MQL/Logs" "$1/$MQL/logs")" "$(pick_dir "$1/Logs" "$1/logs")"; do
    log="$(ls -t "$dir"/*.log 2>/dev/null | head -n1 || true)"
    [ -n "$log" ] || continue
    n=$((n + $(from_mt "$log" 2>/dev/null | grep -aEc "$DLL_REFUSAL" || true)))
  done
  printf '%s' "$n"
}

# The EA only runs once the terminal is logged in. MetaTrader writes Login and Server to common.ini after a
# login; without them it starts at a login window and the connector never starts. Say which it will be.
login_hint() { # DATA -> one line for the trader
  local f="$1/config/common.ini" login="" server
  server="$(last_server "$1")"
  if [ "$PLATFORM" = mt4 ]; then
    login="$server"   # MT4 has no readable login number; a server it holds data for means it has logged in
  elif [ -f "$f" ]; then
    login="$(ini_get "$f" Common Login 2>/dev/null || true)"
  fi
  if [ -n "$login" ] && [ "$login" != 0 ] && [ -n "$server" ]; then
    printf '%s' "$APP_NAME last logged in to server $server and should sign in by itself. If it shows a login window, log in to your account."
  else
    printf '%s' "ACTION NEEDED: log in to your account in $APP_NAME now (File, Login to Trade Account). The connector only starts after you are logged in."
  fi
}
# MT4 holds its log lines in memory for many minutes, so its EA also writes how it started to this file.
start_state_file() { printf '%s' "$1/$MQL/Files/connector-start.txt"; } # DATA
# The newest MQL log and the number of EA start lines in it: the log is the day's, so it holds earlier runs too.
connector_start_lines() { # DATA -> "log<TAB>count"
  local log
  log="$(ls -t "$(pick_dir "$1/$MQL/Logs" "$1/$MQL/logs")"/*.log 2>/dev/null | head -n1 || true)"
  [ -n "$log" ] || return 0
  printf '%s\t%s' "$log" "$(from_mt "$log" 2>/dev/null | grep -a "Connector v" | grep -ac "transport=" || true)"
}
# Waits up to 2 minutes for the EA to start: the file it writes, or (MT5, fallback) a new start line in the MQL
# log. Prints running, dll-blocked or unknown. Before starting the terminal, remove the file and take both counts.
wait_connector_start() { # DATA DLL_REFUSALS_BEFORE STARTED_AT START_LINES_BEFORE
  local now log count before i=0
  while [ $i -lt 120 ]; do
    sleep 2; i=$((i + 2))
    case "$(tr -d '\r\n' 2>/dev/null < "$(start_state_file "$1")" || true)" in
      running) printf 'running'; return 0 ;;
      dll-blocked) printf 'dll-blocked'; return 0 ;;
    esac
    if [ "$(dll_refusals "$1")" -gt "$2" ]; then printf 'dll-blocked'; return 0; fi
    # An MT4 start line in the log can be an earlier run's, written out late: only the file counts there.
    [ "$PLATFORM" = mt5 ] || continue
    now="$(connector_start_lines "$1")"
    [ -n "$now" ] || continue
    log="${now%"$TAB"*}"; count="${now##*"$TAB"}"; before=0
    if [ "${4%"$TAB"*}" = "$log" ]; then before="${4##*"$TAB"}"; fi
    [ "$(stat -c %Y "$log" 2>/dev/null || stat -f %m "$log")" -ge "$3" ] || continue
    if [ "$count" -gt "$before" ]; then printf 'running'; return 0; fi
  done
  printf 'unknown'
}


# ---- Close MetaTrader --------------------------------------------------------------------
# The terminal rewrites its chart profile when it exits, so the chart must be written while it is closed.
# Closes the terminal of $PREFIX gracefully (never forced). Returns 0 when it was running and is now closed, 1 when it was not running.
close_terminal() {
  running || return 1
  if [ "$UPDATE" = 1 ]; then say "Closing $APP_NAME..."; else say "Closing $APP_NAME so the connector can be attached..."; fi
  ask_close() {
    if [ "$(uname -s)" = Darwin ]; then
      osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    elif [ -n "$PREFIX" ] && command -v wine >/dev/null 2>&1; then
      WINEPREFIX="$PREFIX" WINEDEBUG=-all wine taskkill /IM "$EXE" >/dev/null 2>&1 || true
    fi
  }
  # A terminal that is still loading (login, symbol sync) can ignore the first request: repeat it.
  local i=0; while running && [ $i -lt 45 ]; do
    [ $((i % 10)) -eq 0 ] && ask_close
    sleep 1; i=$((i + 1))
  done
  if running; then
    if [ "$ASSUME_YES" = 1 ] || [ ! -t 0 ]; then fail "close $APP_NAME (File > Exit), then run this again."; fi
    ping_setup found_terminal ok waiting_close_terminal
    printf 'Please close %s (File > Exit), then press Enter. ' "$APP_NAME"; read -r _
    i=0; while running && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done
    running && fail "$APP_NAME is still running. Close it, then run this again."
  fi
  return 0
}


# ---- Update mode ---------------------------------------------------------------------------------
# Does a chart that carries the standard EA let it use DLLs? MT5 expertmode bit 4, MT4 flags bit 64. Prints allowed, denied, or nothing when no chart carries the EA.
chart_dll_allowed() { # DATA
  local root f key bit out seen=0 allowed=0
  if [ "$PLATFORM" = mt5 ]; then key=expertmode; bit=4; root="$1"; else key=flags; bit=64; root="$1"; fi
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    out="$(from_mt "$f" 2>/dev/null | awk -v name="$EA_NAME" -v key="$key" -v bit="$bit" '
      /^<expert>$/ {inx=1; mine=0; val=-1; next}
      /^<\/expert>$/ { if (inx && mine) { print "seen"; if (val >= 0 && int(val / bit) % 2 == 1) print "allowed" } inx=0; next }
      inx && $0 == "name=" name {mine=1; next}
      inx && index($0, key "=") == 1 { val = substr($0, length(key) + 2) + 0 }' || true)"
    case "$out" in *seen*) seen=1 ;; esac
    case "$out" in *allowed*) allowed=1 ;; esac
  done <<EOF
$(find "$root" -maxdepth 5 -iname '*.chr' -ipath "$root/*profiles*" 2>/dev/null)
EOF
  if [ "$allowed" = 1 ]; then printf allowed; elif [ "$seen" = 1 ]; then printf denied; fi
}

# MetaTrader 4 refused this connector its DLL import and no chart allows it now: an install from a setup file
# before v1.0.26, or "Allow DLL imports" unticked. The update cannot repair it (MetaTrader removes a refused EA
# from its chart, settings included) and the no-DLL build would not help. MT4 writes its logs out when it exits, so
# a running terminal may not show the refusal yet: ask before (to say so up front) and again once it is closed.
mt4_dll_refused() { # DATA
  [ "$PLATFORM" = mt4 ] && [ ! -f "$1/$MQL/Experts/$NODLL_FILE" ] && [ "$(chart_dll_allowed "$1")" != allowed ] || return 1
  local f
  [ "$(tr -d '\r\n' 2>/dev/null < "$(start_state_file "$1")" || true)" != dll-blocked ] || return 0
  for f in "$(pick_dir "$1/$MQL/Logs" "$1/$MQL/logs")"/*.log; do
    [ -f "$f" ] && grep -aEq "$DLL_REFUSAL" "$f" && return 0
  done
  return 1
}

file_sha() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1; }
release_sha() { sed -n "s/^\([0-9a-f]\{64\}\)  $1\$/\1/p" "$WORK/checksums.sha256" | head -n1; }

# The release must say it is this tag, built from the commit this script was released from (as the Windows installer
# checks). No GitHub API: its anonymous limit (60 an hour per address) stops traders behind a shared IP.
verify_provenance() {
  local want got line commit FAIL_REASON=provenance_failed
  fetch build-provenance.txt "$WORK/build-provenance.txt"
  tr -d '\r' < "$WORK/build-provenance.txt" > "$WORK/build-provenance.lf"
  want="$(release_sha build-provenance.txt)"
  got="$(file_sha "$WORK/build-provenance.txt")"
  [ -n "$want" ] && [ "$want" = "$got" ] || fail "the release provenance failed its checksum. Nothing was changed."
  [ "$(grep -c '^release_tag=' "$WORK/build-provenance.lf")" = 1 ] && [ "$(grep '^release_tag=' "$WORK/build-provenance.lf")" = "release_tag=$TAG" ] \
    || fail "the release provenance is for a different release. Nothing was changed."
  [ "$(grep -c '^commit_sha=' "$WORK/build-provenance.lf")" = 1 ] || fail "the release provenance has no single commit. Nothing was changed."
  line="$(grep '^commit_sha=' "$WORK/build-provenance.lf")"; commit="${line#commit_sha=}"
  printf '%s' "$commit" | grep -Eq '^[0-9a-f]{40}$' || fail "the release provenance commit is malformed. Nothing was changed."
  [ "$TAG" != "$STAMPED_TAG" ] || [ "$commit" = "$STAMPED_COMMIT" ] \
    || fail "the release provenance does not match the release tag. Nothing was changed."
}

# The connector settings of the terminal's own connector chart (to sign the update's setup ping). Never printed.
read_chart_settings() { # DATA
  local f block=""
  find_profile_dir "$1"
  for f in "$PROFILE_DIR"/*.chr "$PROFILE_DIR"/*.CHR; do
    [ -f "$f" ] || continue
    block="$(from_mt "$f" 2>/dev/null | awk -v name="name=$EA_NAME" '
      /^<expert>$/ {inx=1; mine=0; buf=""; next}
      /^<\/expert>$/ { if (inx && mine) { printf "%s", buf; exit } inx=0; next }
      inx && ($0 == name || $0 == name "NoDLL") {mine=1}
      inx {buf = buf $0 "\n"}' || true)"
    [ -z "$block" ] || break
  done
  setting() { printf '%s\n' "$block" | sed -n "s/^$1=//p" | head -n1; }
  INGEST_URL="$(setting IngestUrl)"; CONNECTOR_ID="$(setting ConnectorId)"
  CONNECTOR_SECRET="$(setting ConnectorSecret)"; SECRET_VERSION="$(setting SecretVersion)"
  valid_settings
}

# The update reports the installer version it just installed the same way the setup does.
report_update() { # DATA STATUS REASON
  if read_chart_settings "$1"; then
    init_ping
    ping_setup waiting_login "$2" "$3"
  fi
  PING_READY=0; CONNECTOR_SECRET=""
}

# One tab-separated line per installed connector file: platform prefix data file asset build status.
# The no-DLL file stays the no-DLL build. The standard file stays standard only where its chart lets it use
# DLLs: releases before v1.0.7 sent through WebRequest and need no DLL, so a terminal without DLL permission
# (or without a chart) gets the no-DLL build, which behaves the same way.
plan_terminal() { # PREFIX DATA
  local experts="$2/$MQL/Experts" file asset build status want have dll=""
  for file in "$EA_FILE" "$NODLL_FILE"; do
    [ -f "$experts/$file" ] || continue
    if [ "$file" = "$NODLL_FILE" ]; then
      asset="$NODLL_FILE"
    else
      [ -n "$dll" ] || dll="$(chart_dll_allowed "$2")"
      if [ "$dll" = allowed ]; then asset="$EA_FILE"; else asset="$NODLL_FILE"; fi
    fi
    if [ "$asset" = "$NODLL_FILE" ]; then build="no-DLL"; else build=standard; fi
    want="$(release_sha "$asset")"
    if [ -z "$want" ]; then
      status=unavailable
    else
      have="$(file_sha "$experts/$file")"
      if [ "$have" = "$want" ]; then status=current; else status=update; fi
    fi
    if [ "$status" = update ] && [ "$asset" != "$file" ] && mt4_dll_refused "$2"; then status=broken; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$PLATFORM" "$1" "$2" "$file" "$asset" "$build" "$status"
  done
}

run_update() {
  local plan="$WORK/plan.tsv" groups="$WORK/groups.tsv" root d plat updates=0
  local pf pr data file asset build status g_pf g_pr was failed=0 state refusals start_lines started="" broken="" updated="" unrepairable=0
  : > "$plan"
  fetch checksums.sha256 "$WORK/checksums.sha256"
tr -d '\r' < "$WORK/checksums.sha256" > "$WORK/checksums.lf" && mv "$WORK/checksums.lf" "$WORK/checksums.sha256"  # releases are built on Windows: CRLF
  verify_provenance
  for plat in mt5 mt4; do
    PLATFORM="$plat"; set_platform
    if [ -n "$DATA_DIR_OVERRIDE" ]; then
      d="${DATA_DIR_OVERRIDE%/}"
      [ -d "$d/$MQL/Experts" ] || continue
      root="$(printf '%s' "$d" | sed -n 's#^\(.*\)/drive_c/.*#\1#p')"
      plan_terminal "$root" "$d" >> "$plan"
    else
      while IFS="$(printf '\t')" read -r root d; do
        [ -n "$d" ] || continue
        plan_terminal "$root" "$d" >> "$plan"
      done <<EOF
$(list_data_dirs | awk -F'\t' '!seen[$2]++')
EOF
    fi
  done
  [ -s "$plan" ] || fail "no MetaTrader with the connector was found. Use the setup file from the connect page to install it."
  while IFS="$(printf '\t')" read -r pf pr data file asset build status; do
    PLATFORM="$pf"; set_platform
    case "$status" in
      update) say "$APP_NAME $data: $file ($build build) will be updated to $TAG."; updates=$((updates + 1)) ;;
      current) say "$APP_NAME $data: $file ($build build) is already $TAG." ;;
      broken)
        unrepairable=$((unrepairable + 1)); broken="$broken|$data|"
        say "$APP_NAME $data: this install can't be repaired by the update. $APP_NAME blocked DLL imports for the connector and removed it from its chart, settings included. To repair it, download a new setup file from the connection page and run it. Nothing is changed here." ;;
      *) say "$APP_NAME $data: $file has no $build build in $TAG and stays as it is." ;;
    esac
    if [ "$status" = update ] && [ "$pf" = mt4 ] && [ "$asset" != "$file" ]; then
      PREFIX="$pr"
      if running; then say "  $APP_NAME saves its log when it closes. If the log then shows that DLL imports were blocked, this install is left unchanged and needs a new setup file from the connection page."; fi
    fi
  done < "$plan"
  if [ "$updates" = 0 ]; then
    [ "$unrepairable" = 0 ] || fail "the connector was not updated. Download a new setup file from the connection page and run it."
    say "Nothing to update: the connector is already $TAG."; return 0
  fi
  [ "$unrepairable" = 0 ] || failed=1
  say ""
  say "MetaTrader will be closed and started again to load the new connector (about a minute)."
  say "Close any open manual work in it first, such as an order window you are filling in."
  say "Your open positions and orders are not touched: they stay with your broker. Your connector settings are kept."
  if [ "$ASSUME_YES" != 1 ] && [ -t 0 ]; then
    printf 'Press Enter to update now, or close this window to cancel. '; read -r _ || true
  fi
  # Download and verify everything before MetaTrader is touched.
  while IFS="$(printf '\t')" read -r pf pr data file asset build status; do
    [ "$status" = update ] || continue
    if [ ! -f "$WORK/$asset" ]; then
      fetch "$asset" "$WORK/$asset"
      [ "$(file_sha "$WORK/$asset")" = "$(release_sha "$asset")" ] || fail "the downloaded $asset failed its checksum. Nothing was changed."
    fi
  done < "$plan"
  # One close/restart per terminal program of a Wine prefix: the close request names the program, not a data folder.
  awk -F'\t' '$7 == "update" {print $1 "\t" $2}' "$plan" | sort -u > "$groups"
  while IFS="$(printf '\t')" read -r g_pf g_pr <&3; do
    PLATFORM="$g_pf"; set_platform; PREFIX="$g_pr"
    was=0; if close_terminal; then was=1; fi
    while IFS="$(printf '\t')" read -r pf pr data file asset build status <&4; do
      if [ "$pf" = "$g_pf" ] && [ "$pr" = "$g_pr" ] && [ "$status" = update ]; then
        if [ "$asset" != "$file" ] && mt4_dll_refused "$data"; then
          failed=1; broken="$broken|$data|"
          say "$data: DLL imports were blocked, so the connector never started in this $APP_NAME. Nothing was changed there. To repair it, download a new setup file from the connect page and run it."
          continue
        fi
        cp "$WORK/$asset" "$data/$MQL/Experts/.connector-incoming"
        chmod 644 "$data/$MQL/Experts/.connector-incoming"
        cp -p "$data/$MQL/Experts/$file" "$data/$MQL/Experts/.connector-backup.${file##*.}"
        mv -f "$data/$MQL/Experts/.connector-incoming" "$data/$MQL/Experts/$file"
        updated="$updated|$data|"
        say "Updated $file ($build build) to $TAG."
      fi
    done 4< "$plan"
    if [ "$RESTART" = 0 ] || [ "$was" = 0 ]; then
      while IFS="$(printf '\t')" read -r pf pr data file asset build status <&4; do
        if [ "$pf" = "$g_pf" ] && [ "$pr" = "$g_pr" ] && [ "$status" = update ]; then
          case "$updated" in *"|$data|"*) report_update "$data" ok updated_not_started ;; esac
        fi
      done 4< "$plan"
      case "$broken" in *"|"*) ;; *) say "Done. The new connector loads the next time $APP_NAME starts." ;; esac
      continue
    fi
    # Restart every terminal of this program that has the connector (the close request stopped them all).
    while IFS="$(printf '\t')" read -r pf pr data file asset build status <&4; do
      if [ "$pf" = "$g_pf" ] && [ "$pr" = "$g_pr" ]; then
        case " $started " in *" $data "*) continue ;; esac
        started="$started $data"
        find_install_dir "$data" "$g_pr"
        case "$broken" in *"|$data|"*) start_terminal || true; continue ;; esac
        rm -f "$(start_state_file "$data")"
        refusals="$(dll_refusals "$data")"
        start_lines="$(connector_start_lines "$data")"
        STARTED_AT="$(date +%s)"
        if start_terminal; then
          say "Starting $APP_NAME..."
          state="$(wait_connector_start "$data" "$refusals" "$STARTED_AT" "$start_lines")"
          case "$updated" in
            *"|$data|"*)
              case "$state" in
                running) report_update "$data" ok updated ;;
                dll-blocked) report_update "$data" fail dll_blocked ;;
                *) report_update "$data" ok update_start_unconfirmed ;;
              esac ;;
          esac
          case "$state" in
            running) say "The connector $TAG is running in $APP_NAME. The connect page shows the new version within a minute." ;;
            dll-blocked) failed=1; say "DLL imports are blocked for the connector, so $APP_NAME did not start it. Open the EA's settings (Common tab), tick \"Allow DLL imports\", and click OK, or use the no-DLL build from the setup guide if your prop firm does not allow DLLs." ;;
            *) say "$APP_NAME is starting. If you are asked to log in, log in to your account; the connector then starts by itself." ;;
          esac
        else
          say "Start $APP_NAME again: the new connector loads when it starts."
          case "$updated" in *"|$data|"*) report_update "$data" ok updated_not_started ;; esac
        fi
      fi
    done 4< "$plan"
  done 3< "$groups"
  [ "$failed" = 0 ] || fail "the connector did not start in every terminal. See the message above."
}

if [ "$UPDATE" = 1 ]; then
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/connector-update.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
  fetch() { download "$1" "$2" || fail "download failed ($1). Check your internet connection and try again."; }
  run_update
  exit 0
fi

PREFIX=""; DATA=""; STEP=found_terminal
if [ -n "$DATA_DIR_OVERRIDE" ]; then
  DATA="${DATA_DIR_OVERRIDE%/}"
  [ -d "$DATA/$MQL/Experts" ] || fail_code data_dir_invalid "$DATA is not a $APP_NAME data folder (no $MQL/Experts)."
  PREFIX="$(printf '%s' "$DATA" | sed -n 's#^\(.*\)/drive_c/.*#\1#p')"
else
  scan_data_dirs
  if [ -z "$DATA" ]; then
    FAIL_REASON=metatrader_install_failed; offer_install; FAIL_REASON=""
    scan_data_dirs
    [ -n "$DATA" ] || fail_code data_folder_not_found "$APP_NAME is installed, but its data folder was not found. Start $APP_NAME once and log in to your account, then run this again."
  fi
  choose_data_dir
fi
say "$APP_NAME data folder: $DATA"
ping_setup found_terminal ok

find_install_dir "$DATA" "$PREFIX"

STEP=installed_ea
# ---- 3. Download and verify the EA ------------------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/connector-setup.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fetch() { download "$1" "$2" || fail_code download_failed "download failed ($1). Check your internet connection and try again."; }
fetch checksums.sha256 "$WORK/checksums.sha256"
tr -d '\r' < "$WORK/checksums.sha256" > "$WORK/checksums.lf" && mv "$WORK/checksums.lf" "$WORK/checksums.sha256"  # releases are built on Windows: CRLF
verify_provenance
fetch "$EA_FILE" "$WORK/$EA_FILE"
expected="$(sed -n "s/^\([0-9a-f]\{64\}\)  $EA_FILE\$/\1/p" "$WORK/checksums.sha256")"
[ "$(printf '%s\n' "$expected" | grep -c .)" = 1 ] || fail_code checksum_mismatch "the release checksum list has no single entry for the EA."
actual="$( (sha256sum "$WORK/$EA_FILE" 2>/dev/null || shasum -a 256 "$WORK/$EA_FILE") | cut -d' ' -f1)"
[ "$actual" = "$expected" ] || fail_code checksum_mismatch "the downloaded EA failed its checksum. Nothing was changed."

# ---- 4. Close MetaTrader (close_terminal, defined above) ----------------------------------------
# Only after the download is verified: a failed download leaves the running terminal alone.
STEP=closed_terminal
close_terminal || true
ping_setup closed_terminal ok
STEP=installed_ea

EXPERTS="$DATA/$MQL/Experts"
TARGET="$EXPERTS/$EA_FILE"
if [ -f "$TARGET" ] && cmp -s "$TARGET" "$WORK/$EA_FILE"; then
  say "EA already up to date ($TAG)."
else
  cp "$WORK/$EA_FILE" "$EXPERTS/.connector-incoming"
  if [ -f "$TARGET" ]; then cp -p "$TARGET" "$EXPERTS/.connector-backup.${EA_FILE##*.}"; fi
  chmod 644 "$EXPERTS/.connector-incoming"
  mv -f "$EXPERTS/.connector-incoming" "$TARGET"
  say "Installed the EA ($TAG)."
fi
ping_setup installed_ea ok
STEP=attached_chart

# ---- 5. Attach it to a chart with the settings ------------------------------------------------
CONFIG_DIR="$(pick_dir "$DATA/config" "$DATA/Config")"
find_profile_dir "$DATA"
mkdir -p "$PROFILE_DIR"

# Drop charts that already carry this EA (a rerun replaces the old settings instead of adding a second copy).
TEMPLATE=""
for f in "$PROFILE_DIR"/*.chr "$PROFILE_DIR"/*.CHR; do
  [ -f "$f" ] || continue
  if from_mt "$f" | grep -q "^name=$EA_NAME\$"; then
    rm -f "$f"
  elif [ -z "$TEMPLATE" ]; then
    TEMPLATE="$f"
  fi
done

if [ "$PLATFORM" = mt5 ]; then
  # expertmode: 1 = algo trading allowed, 4 = DLL imports allowed (this EA only; the terminal-wide option stays as it is).
  EXPERT_BLOCK="<expert>
name=$EA_NAME
path=Experts\\$EA_FILE
expertmode=5
<inputs>
Platform=$PLATFORM
ConnectorId=$CONNECTOR_ID
ConnectorSecret=$CONNECTOR_SECRET
IngestUrl=$INGEST_URL
SecretVersion=$SECRET_VERSION
SignEnvelopes=true
</inputs>
</expert>"
else
  # flags 343: live trading (4), DLL imports (64) and external experts (256) allowed for this EA, plus MT4's defaults.
  EXPERT_BLOCK="<expert>
name=$EA_NAME
flags=343
window_num=0
<inputs>
Platform=$PLATFORM
ConnectorId=$CONNECTOR_ID
ConnectorSecret=$CONNECTOR_SECRET
IngestUrl=$INGEST_URL
SecretVersion=$SECRET_VERSION
SignEnvelopes=true
</inputs>
</expert>"
fi

n=1
while [ -e "$PROFILE_DIR/chart$(printf '%02d' $n).chr" ] || [ -e "$PROFILE_DIR/chart$(printf '%02d' $n).CHR" ]; do n=$((n + 1)); done
CHART="$PROFILE_DIR/chart$(printf '%02d' $n).chr"
CHART_ID="$(od -An -N7 -tu8 /dev/urandom 2>/dev/null | tr -d ' ' || date +%s)"
if [ -n "$TEMPLATE" ]; then
  # Copy an existing chart (its symbol exists at this broker), without its own EA, and add ours.
  # The block goes through ENVIRON, not -v: awk -v would eat the backslash in path=Experts\<file>.
  from_mt "$TEMPLATE" | BLOCK="$EXPERT_BLOCK" awk -v id="$CHART_ID" -v mt="$PLATFORM" '
    BEGIN {block=ENVIRON["BLOCK"]}
    /^<expert>$/ {skip=1; next}
    skip && /^<\/expert>$/ {skip=0; next}
    skip {next}
    /^id=/ && !idset {print "id=" id; idset=1; next}
    mt=="mt5" && /^<window>$/ && !placed {print block; print ""; placed=1}
    mt=="mt4" && /^<\/chart>$/ && !placed {print block; placed=1}
    {print}' | to_mt "$CHART"
else
  CHART_SYMBOL="$(pick_chart_symbol "$DATA")"
  if [ "$PLATFORM" = mt5 ]; then
    printf '<chart>\nid=%s\nsymbol=%s\nperiod_type=0\nperiod_size=1\n%s\n\n<window>\nheight=100.000000\nobjects=0\n\n<indicator>\nname=Main\npath=\napply=1\nshow_data=1\nscale_inherit=0\nscale_line=0\nscale_line_percent=50\nscale_line_value=0.000000\nscale_fix_min=0\nscale_fix_min_val=0.000000\nscale_fix_max=0\nscale_fix_max_val=0.000000\nexpertmode=0\nfixed_height=-1\n</indicator>\n</window>\n</chart>\n' "$CHART_ID" "$CHART_SYMBOL" "$EXPERT_BLOCK" | to_mt "$CHART"
  else
    printf '<chart>\nid=%s\nsymbol=%s\nperiod=60\n<window>\nheight=100\n</window>\n%s\n</chart>\n' "$CHART_ID" "$CHART_SYMBOL" "$EXPERT_BLOCK" | to_mt "$CHART"
  fi
fi
chmod 600 "$CHART"
say "Attached the connector to a chart in profile \"$PROFILE\" with your settings."
ping_setup attached_chart ok
STEP=enabled_algo

# MT4's experts.ini is a binary file (400 as a 32-bit number first, 4388 bytes). AutoTrading is the number at
# byte 36. Never rewrite it as text: that loses the trader's Expert Advisor options and WebRequest list.
is_mt4_options() { [ -f "$1" ] && [ "$(wc -c < "$1" | tr -d ' ')" = 4388 ] && [ "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" = 90010000 ]; }
mt4_autotrading_on() { is_mt4_options "$1" && [ "$(od -An -j36 -N4 -tx1 "$1" | tr -d ' \n')" = 01000000 ]; }
enable_mt4_autotrading() { # experts.ini
  is_mt4_options "$1" || return 1
  printf '\001\000\000\000' | dd of="$1" bs=1 seek=36 conv=notrunc 2>/dev/null
}

# Algo Trading on (the toolbar button). DLL imports stay off terminal-wide; only this EA has them.
# An MT4 that never saved its Expert Advisor options has no experts.ini. We do not make that binary file up:
# MetaTrader writes it, with its own defaults, when it starts with MetaQuotes' startup setting ExpertsTrades=true.
AUTOTRADING_HINT="To place orders through the connector, also turn AutoTrading on in $APP_NAME (the toolbar button)."
STARTUP_FILE=""
if [ "$PLATFORM" = mt5 ]; then
  if [ -f "$CONFIG_DIR/common.ini" ]; then ini_set "$CONFIG_DIR/common.ini" Experts Enabled 1; fi
elif ! enable_mt4_autotrading "$CONFIG_DIR/experts.ini"; then
  if [ ! -e "$CONFIG_DIR/experts.ini" ] && [ -d "$CONFIG_DIR" ] && [ "$RESTART" = 1 ] && can_pass_config; then
    STARTUP_FILE="$CONFIG_DIR/connector-start.ini"
    printf 'ExpertsTrades=true\r\n' > "$STARTUP_FILE"
  else
    say "$AUTOTRADING_HINT"
  fi
fi
ping_setup enabled_algo ok
STEP=restarted

# ---- 6. Start MetaTrader and confirm the connector started -------------------------------------
rm -f "$(start_state_file "$DATA")"
DLL_REFUSALS_BEFORE="$(dll_refusals "$DATA")"
START_LINES_BEFORE="$(connector_start_lines "$DATA")"
STARTED_AT="$(date +%s)"
started=0
if [ "$RESTART" = 1 ]; then
  if start_terminal "$STARTUP_FILE"; then started=1; fi
fi
[ -n "${CONNECTOR_SETUP_FILE:-}" ] && [ -f "$CONNECTOR_SETUP_FILE" ] && rm -f -- "$CONNECTOR_SETUP_FILE"
if [ "$started" = 0 ]; then
  if [ "$RESTART" = 1 ]; then ping_setup restarted fail terminal_start_failed; else ping_setup restarted ok not_requested; fi
  say "Done. Start $APP_NAME: the connector starts by itself and the connect page shows Connected."
  if [ -n "$STARTUP_FILE" ]; then rm -f "$STARTUP_FILE"; say "$AUTOTRADING_HINT"; fi
  say "$(login_hint "$DATA")"
  exit 0
fi
ping_setup restarted ok
STEP=waiting_login
say "Starting $APP_NAME..."
NO_DLL_HINT="DLL imports are blocked for the connector, so $APP_NAME did not start it. Download a new setup file from the connect page and run it, or open the EA's settings (Common tab), tick \"Allow DLL imports\", and click OK. If your prop firm does not allow DLLs, use the no-DLL build from the setup guide instead."
START_STATE="$(wait_connector_start "$DATA" "$DLL_REFUSALS_BEFORE" "$STARTED_AT" "$START_LINES_BEFORE")"
# MetaTrader has read its startup file by now.
if [ -n "$STARTUP_FILE" ]; then
  rm -f "$STARTUP_FILE"
  mt4_autotrading_on "$CONFIG_DIR/experts.ini" || say "$AUTOTRADING_HINT"
fi
case "$START_STATE" in
  dll-blocked) ping_setup waiting_login fail dll_blocked; printf 'Setup did not finish: %s\n' "$NO_DLL_HINT" >&2; exit 1 ;;
  running) ping_setup waiting_login ok ea_started; say "The connector is running in $APP_NAME. Return to the connect page: it shows Connected within a minute."
    # MT4 starts the EA before any login.
    if [ "$PLATFORM" = mt4 ] && [ -z "$(last_server "$DATA")" ]; then say "$(login_hint "$DATA")"; fi ;;
  *) ping_setup waiting_login ok ea_start_unconfirmed; say "$APP_NAME is starting. $(login_hint "$DATA") The connector then starts by itself and the connect page shows Connected." ;;
esac
