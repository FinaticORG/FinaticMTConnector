#!/bin/bash
# One-step connector setup for MetaTrader on macOS and Linux (Wine).
# It finds the MetaTrader data folder, closes MetaTrader, installs the verified EA, attaches it to a
# chart with your connector settings and DLL imports allowed for this EA only (so no WebRequest
# allow-list is needed), switches Algo Trading on, and starts MetaTrader again.
#
# Normally started by the downloaded setup file, which sets:
#   CONNECTOR_SETUP        base64 of {"platform","ingest_url","connector_id","connector_secret","secret_version"}
#   CONNECTOR_RELEASE_TAG  release to install, for example v1.0.7
#   CONNECTOR_ASSET_BASE   https URL of that release's assets (checksums.sha256, MT4/MT5 EA)
#   CONNECTOR_SETUP_FILE   the downloaded setup file; deleted after success (it holds the secret)
# Options: --data-dir DIR (pick the terminal data folder), --no-restart, --yes (no questions).
# Bash 3.2 compatible (macOS). Never prints the connector secret.
set -euo pipefail
umask 077

DATA_DIR_OVERRIDE=""
RESTART=1
ASSUME_YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --data-dir) DATA_DIR_OVERRIDE="${2:-}"; shift 2 ;;
    --no-restart) RESTART=0; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

say() { printf '%s\n' "$*"; }
BOM="$(printf '\357\273\277')"           # UTF-8 byte order mark
crlf() { awk '{printf "%s\r\n", $0}'; }   # portable (BSD sed has no \r)
fail() { printf 'Setup stopped: %s\n' "$*" >&2; exit 1; }

# ---- 1. Settings -----------------------------------------------------------------------------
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
printf '%s' "$INGEST_URL" | grep -Eq '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/[A-Za-z0-9._~/%-]*$' || fail "invalid ingest URL in the settings."
printf '%s' "$CONNECTOR_ID" | grep -Eq '^[A-Za-z0-9-]{8,64}$' || fail "invalid connector id in the settings."
{ [ ${#CONNECTOR_SECRET} -le 256 ] && printf '%s' "$CONNECTOR_SECRET" | grep -Eq '^[A-Za-z0-9_=+/.-]{16,}$'; } || fail "invalid connector secret in the settings."
printf '%s' "$SECRET_VERSION" | grep -Eq '^[0-9]{1,6}$' || fail "invalid secret version in the settings."
TAG="${CONNECTOR_RELEASE_TAG:-}"
printf '%s' "$TAG" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || fail "invalid release tag."
ASSET_BASE="${CONNECTOR_ASSET_BASE:-}"
printf '%s' "$ASSET_BASE" | grep -Eq '^https?://[^[:space:]]+$' || fail "invalid download address."
case "$ASSET_BASE" in http://127.0.0.1*|http://localhost*|https://*) ;; *) fail "downloads must use https." ;; esac

if [ "$PLATFORM" = mt5 ]; then
  EA_NAME=MT5ConnectorEA; EA_FILE=MT5ConnectorEA.ex5; MQL=MQL5; EXE=terminal64.exe; APP_NAME="MetaTrader 5"
else
  EA_NAME=MT4ConnectorEA; EA_FILE=MT4ConnectorEA.ex4; MQL=MQL4; EXE=terminal.exe; APP_NAME="MetaTrader 4"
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
             "$root"/drive_c/"Program Files"/*/ "$root"/drive_c/"Program Files (x86)"/*/; do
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

PREFIX=""; DATA=""
if [ -n "$DATA_DIR_OVERRIDE" ]; then
  DATA="${DATA_DIR_OVERRIDE%/}"
  [ -d "$DATA/$MQL/Experts" ] || fail "$DATA is not a $APP_NAME data folder (no $MQL/Experts)."
  PREFIX="$(printf '%s' "$DATA" | sed -n 's#^\(.*\)/drive_c/.*#\1#p')"
else
  best=-1; count=0
  while IFS="$(printf '\t')" read -r root d; do
    count=$((count + 1))
    t="$(activity "$d")"
    if [ "$t" -gt "$best" ]; then best="$t"; PREFIX="$root"; DATA="$d"; fi
  done <<EOF
$(list_data_dirs)
EOF
  [ -n "$DATA" ] || fail "no $APP_NAME found. Install $APP_NAME, start it once and log in to your account, then run this again."
  [ "$count" -gt 1 ] && say "Found $count $APP_NAME data folders; using the one used most recently."
fi
say "$APP_NAME data folder: $DATA"

# Installation folder (for restart): portable installs are their own data folder; otherwise origin.txt names it.
INSTALL_DIR=""; PORTABLE=0
if [ -f "$DATA/$EXE" ]; then
  INSTALL_DIR="$DATA"; PORTABLE=1
elif [ -f "$DATA/origin.txt" ] && [ -n "$PREFIX" ]; then
  win="$(iconv -f UTF-16LE -t UTF-8 "$DATA/origin.txt" 2>/dev/null | tr -d '\r\n' | sed "s/^$BOM//")"
  [ -n "$win" ] || win="$(tr -d '\r\n' < "$DATA/origin.txt")"
  unix="$PREFIX/drive_c/$(printf '%s' "${win#?:\\}" | tr '\\' '/')"
  [ -f "$unix/$EXE" ] && INSTALL_DIR="$unix"
fi

# ---- 3. Close MetaTrader --------------------------------------------------------------------
# The terminal rewrites its chart profile when it exits, so the chart must be written while it is closed.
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
if running; then
  say "Closing $APP_NAME so the connector can be attached..."
  ask_close() {
    if [ "$(uname -s)" = Darwin ]; then
      osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    elif [ -n "$PREFIX" ] && command -v wine >/dev/null 2>&1; then
      WINEPREFIX="$PREFIX" WINEDEBUG=-all wine taskkill /IM "$EXE" >/dev/null 2>&1 || true
    fi
  }
  # A terminal that is still loading (login, symbol sync) can ignore the first request: repeat it.
  i=0; while running && [ $i -lt 45 ]; do
    [ $((i % 10)) -eq 0 ] && ask_close
    sleep 1; i=$((i + 1))
  done
  if running; then
    if [ "$ASSUME_YES" = 1 ] || [ ! -t 0 ]; then fail "close $APP_NAME (File > Exit), then run this again."; fi
    printf 'Please close %s (File > Exit), then press Enter. ' "$APP_NAME"; read -r _
    i=0; while running && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done
    running && fail "$APP_NAME is still running. Close it, then run this again."
  fi
fi

# ---- 4. Download and verify the EA ------------------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/connector-setup.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fetch() { curl -fsSL --proto '=https,http' --retry 2 --max-time 120 -o "$2" "$ASSET_BASE/$1" || fail "download failed ($1). Check your internet connection and try again."; }
fetch checksums.sha256 "$WORK/checksums.sha256"
fetch "$EA_FILE" "$WORK/$EA_FILE"
expected="$(sed -n "s/^\([0-9a-f]\{64\}\)  $EA_FILE\$/\1/p" "$WORK/checksums.sha256")"
[ "$(printf '%s\n' "$expected" | grep -c .)" = 1 ] || fail "the release checksum list has no single entry for the EA."
actual="$( (sha256sum "$WORK/$EA_FILE" 2>/dev/null || shasum -a 256 "$WORK/$EA_FILE") | cut -d' ' -f1)"
[ "$actual" = "$expected" ] || fail "the downloaded EA failed its checksum. Nothing was changed."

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

# ---- 5. Attach it to a chart with the settings ------------------------------------------------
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
CONFIG_DIR="$(pick_dir "$DATA/config" "$DATA/Config")"
if [ "$PLATFORM" = mt5 ]; then
  PROFILE="$( [ -f "$CONFIG_DIR/common.ini" ] && ini_get "$CONFIG_DIR/common.ini" Charts ProfileLast || true)"
  [ -n "$PROFILE" ] || PROFILE=Default
  PROFILE_DIR="$(ci_child "$(ci_child "$(pick_dir "$DATA/MQL5/Profiles" "$DATA/MQL5/profiles")" Charts)" "$PROFILE")"
else
  PROFILES="$(pick_dir "$DATA/profiles" "$DATA/Profiles")"
  PROFILE="$( [ -f "$PROFILES/lastprofile.ini" ] && head -n1 "$PROFILES/lastprofile.ini" | tr -d '\r\n' || true)"
  [ -n "$PROFILE" ] || PROFILE=default
  PROFILE_DIR="$(ci_child "$PROFILES" "$PROFILE")"
fi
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
  # flags 279: live trading and DLL imports allowed for this EA.
  EXPERT_BLOCK="<expert>
name=$EA_NAME
flags=279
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
  if [ "$PLATFORM" = mt5 ]; then
    printf '<chart>\nid=%s\nsymbol=EURUSD\nperiod_type=0\nperiod_size=1\n%s\n\n<window>\nheight=100.000000\nobjects=0\n\n<indicator>\nname=Main\npath=\napply=1\nshow_data=1\nscale_inherit=0\nscale_line=0\nscale_line_percent=50\nscale_line_value=0.000000\nscale_fix_min=0\nscale_fix_min_val=0.000000\nscale_fix_max=0\nscale_fix_max_val=0.000000\nexpertmode=0\nfixed_height=-1\n</indicator>\n</window>\n</chart>\n' "$CHART_ID" "$EXPERT_BLOCK" | to_mt "$CHART"
  else
    printf '<chart>\nid=%s\nsymbol=EURUSD\nperiod=60\n<window>\nheight=100\n</window>\n%s\n</chart>\n' "$CHART_ID" "$EXPERT_BLOCK" | to_mt "$CHART"
  fi
fi
chmod 600 "$CHART"
say "Attached the connector to a chart in profile \"$PROFILE\" with your settings."

# Algo Trading on (the toolbar button). DLL imports stay off terminal-wide; only this EA has them.
if [ "$PLATFORM" = mt5 ]; then
  if [ -f "$CONFIG_DIR/common.ini" ]; then ini_set "$CONFIG_DIR/common.ini" Experts Enabled 1; fi
else
  mkdir -p "$CONFIG_DIR"; ini_set "$CONFIG_DIR/experts.ini" Experts Enabled 1
fi

# ---- 6. Start MetaTrader and confirm the connector started -------------------------------------
LOG_DIR="$(pick_dir "$DATA/$MQL/Logs" "$DATA/$MQL/logs")"
STARTED_AT="$(date +%s)"
started=0
if [ "$RESTART" = 1 ]; then
  if [ "$(uname -s)" = Darwin ] && open -Ra "$APP_NAME" >/dev/null 2>&1; then
    open -a "$APP_NAME" && started=1
  elif [ -n "$INSTALL_DIR" ] && [ -n "$PREFIX" ] && command -v wine >/dev/null 2>&1; then
    args=""; [ "$PORTABLE" = 1 ] && args="/portable"
    # Detached, and holding none of this script's output streams.
    (cd "$INSTALL_DIR" && WINEPREFIX="$PREFIX" WINEDEBUG=-all exec nohup wine "$EXE" $args) </dev/null >/dev/null 2>&1 &
    started=1
  fi
fi
[ -n "${CONNECTOR_SETUP_FILE:-}" ] && [ -f "$CONNECTOR_SETUP_FILE" ] && rm -f -- "$CONNECTOR_SETUP_FILE"
if [ "$started" = 0 ]; then
  say "Done. Start $APP_NAME: the connector starts by itself and the connect page shows Connected."
  exit 0
fi
say "Starting $APP_NAME..."
i=0
while [ $i -lt 120 ]; do
  sleep 2; i=$((i + 2))
  log="$(ls -t "$LOG_DIR"/*.log 2>/dev/null | head -n1 || true)"
  [ -n "$log" ] || continue
  [ "$(stat -c %Y "$log" 2>/dev/null || stat -f %m "$log")" -ge "$STARTED_AT" ] || continue
  line="$(from_mt "$log" 2>/dev/null | grep -a "Connector v" | tail -n1 || true)"
  case "$line" in
    *transport=direct*) say "The connector is running in $APP_NAME. Return to the connect page: it shows Connected within a minute."; exit 0 ;;
    *transport=webrequest*) say "The connector is running, but DLL imports are blocked for it. In $APP_NAME open the EA's settings (Common tab), tick \"Allow DLL imports\", and click OK."; exit 0 ;;
  esac
done
say "$APP_NAME is starting. If you are asked to log in, log in to your account; the connector then starts by itself and the connect page shows Connected."
