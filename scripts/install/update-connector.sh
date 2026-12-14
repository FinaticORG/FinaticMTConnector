#!/usr/bin/env bash
# MetaTrader connector update (macOS and Linux). Run in Terminal:
#   bash ~/Downloads/update-connector.sh
# It holds no connector secret and no account data. It keeps your settings and your open positions.
set -eu
# The release build writes its own tag here. A checkout (tests) names the release in CONNECTOR_RELEASE_TAG instead.
TAG='__CONNECTOR_RELEASE_TAG__'
case "$TAG" in __*) TAG="${CONNECTOR_RELEASE_TAG:-}" ;; esac
if ! printf '%s' "$TAG" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'; then
  echo "Update failed: this file does not name a release." >&2
  exit 1
fi
# Release files come from the release itself. Only a loopback address may replace that (tests).
REPO="$(printf '\106\151\156\141\164\151\143\117\122\107\057\106\151\156\141\164\151\143\115\124\103\157\156\156\145\143\164\157\162')"
BASE="https://github.com/$REPO/releases/download/$TAG"
if printf '%s' "${CONNECTOR_ASSET_BASE:-}" | grep -Eq '^http://(127\.0\.0\.1|localhost)(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'; then
  BASE="$CONNECTOR_ASSET_BASE"
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/connector-update.XXXXXX")"
trap 'rm -rf "$work"' EXIT
for name in checksums.sha256 setup-connector.sh; do
  curl -fsSL --proto '=https,http' --retry 2 "$BASE/$name" -o "$work/$name"
done
expected="$(tr -d '\r' < "$work/checksums.sha256" | awk '$2 == "setup-connector.sh" { print $1 }')"
if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "$work/setup-connector.sh" | awk '{ print $1 }')"
else
  actual="$(shasum -a 256 "$work/setup-connector.sh" | awk '{ print $1 }')"
fi
if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
  echo "Update failed: the downloaded update does not match the release checksums." >&2
  exit 1
fi
CONNECTOR_RELEASE_TAG="$TAG" CONNECTOR_ASSET_BASE="$BASE" bash "$work/setup-connector.sh" --update "$@"
