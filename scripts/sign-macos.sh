#!/usr/bin/env bash
# Code signing and notarization for vzctl release artefacts.
#
#   scripts/sign-macos.sh binaries        sign release CLI/daemon binaries
#   scripts/sign-macos.sh vendor          sign daemon/Vendor bundles (caddy, dex, qemu-img + dylibs)
#   scripts/sign-macos.sh app [APP]       sign vzctl.app (default: native release bundle)
#   scripts/sign-macos.sh verify [APP]    verify signatures + entitlement policy
#   scripts/sign-macos.sh notarize FILE…  notarytool submit --wait + stapler staple
#   scripts/sign-macos.sh mode            print developer-id|adhoc
#
# Developer ID mode is active when APPLE_SIGNING_IDENTITY is set (e.g.
# "Developer ID Application: Name (TEAMID)"); binaries then get the hardened
# runtime and a secure timestamp. Without it everything is signed ad hoc and a
# loud warning is printed: such artefacts are NOT distributable.
#
# Local mode is active when VZCTL_LOCAL_SIGNING_IDENTITY is set, as `make
# install` does: "auto" picks a certificate from the keychain, a name or SHA-1
# picks that one, "-" signs ad hoc. macOS ties privacy grants, such as access to
# removable volumes, to the signature; an ad-hoc one changes with every build.
# APPLE_SIGNING_IDENTITY wins over local mode.
#
# Notarization needs either APPLE_API_KEY + APPLE_API_ISSUER + APPLE_API_KEY_PATH
# (App Store Connect API key) or APPLE_ID + APPLE_PASSWORD (app-specific) +
# APPLE_TEAM_ID. Without credentials notarize is skipped with a warning.
#
# Entitlement policy: vz-helper, vz-supervisor and vz-net get exactly
# packaging/macos/vzctl.entitlements (com.apple.security.virtualization only);
# every other binary gets no entitlements. `verify` enforces this.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENTITLEMENTS="$ROOT/packaging/macos/vzctl.entitlements"
VIRT_BINARIES="vz-helper vz-supervisor vz-net"
PLAIN_DAEMON_BINARIES="vz-edge vz-dns-bind"
RUST_BINARIES="vzctl vzctl-mcp vzctl-oidc-simple"
APP_DEFAULT="$ROOT/apps/vzctl-macos/.build/vzctl.app"
IDENTITY="${APPLE_SIGNING_IDENTITY:-}"
LOCAL_IDENTITY="${VZCTL_LOCAL_SIGNING_IDENTITY:-}"
[ -z "$IDENTITY" ] || LOCAL_IDENTITY=""

warn() {
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    printf '::warning title=%s::%s\n' "${2:-vzctl signing}" "$1"
  fi
  printf 'sign-macos: WARNING: %s\n' "$1" >&2
}

die() {
  printf 'sign-macos: %s\n' "$*" >&2
  exit 1
}

mode() {
  if [ -n "$IDENTITY" ]; then echo developer-id; else echo adhoc; fi
}

adhoc_warning() {
  [ -z "$LOCAL_IDENTITY" ] || return 0
  if [ -z "${GITHUB_ACTIONS:-}" ] && [ -z "${VZCTL_RELEASE:-}" ]; then
    echo "sign-macos: signing ad hoc (local build; set APPLE_SIGNING_IDENTITY for Developer ID)" >&2
    return 0
  fi
  warn "APPLE_SIGNING_IDENTITY is not set: artefacts are signed AD HOC, without hardened runtime or notarization. Gatekeeper will block them on other Macs; do not publish them as a trusted release." "UNSIGNED (ad-hoc) build"
}

# SHA-1 of the Developer ID certificate, else of a development certificate. The
# lowest SHA-1 keeps the choice stable when several fit.
keychain_identity() {
  local identities kind found
  identities="$(security find-identity -v -p codesigning 2>/dev/null)" || return 0
  for kind in "Developer ID Application" "Apple Development"; do
    found="$(sed -nE "s/^ *[0-9]+\) ([0-9A-F]{40}) \"$kind: .*/\1/p" <<<"$identities" | sort | head -n 1)"
    [ -z "$found" ] || { printf '%s\n' "$found"; return 0; }
  done
}

# Turns LOCAL_IDENTITY into one that works. A trial run finds a locked keychain
# or a refused key once, instead of failing half way through the binaries.
resolve_local_identity() {
  local trial
  [ "$LOCAL_IDENTITY" != auto ] || LOCAL_IDENTITY="$(keychain_identity)"
  case "$LOCAL_IDENTITY" in ""|-) LOCAL_IDENTITY=-; return 0 ;; esac
  trial="$(mktemp)"
  cp /usr/bin/true "$trial"
  if ! codesign --force --timestamp=none --sign "$LOCAL_IDENTITY" "$trial" 2>/dev/null; then
    echo "sign-macos: cannot use certificate $LOCAL_IDENTITY; signing ad hoc" >&2
    LOCAL_IDENTITY=-
  fi
  rm -f "$trial"
}

report_local_identity() {
  if [ "$LOCAL_IDENTITY" = - ]; then
    echo "sign-macos: signing ad hoc; macOS asks again for access to removable volumes after every install" >&2
  else
    echo "sign-macos: signing with certificate $LOCAL_IDENTITY (VZCTL_LOCAL_SIGNING_IDENTITY picks another)" >&2
  fi
}

sign() {
  local path=$1
  shift
  [ -e "$path" ] || die "missing $path"
  if [ -n "$IDENTITY" ]; then
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$@" "$path"
  else
    codesign --force --timestamp=none --sign "${LOCAL_IDENTITY:--}" "$@" "$path"
  fi
}

release_binaries() {
  local name target=${CARGO_TARGET_DIR:-target}
  [[ $target == /* ]] || target="$ROOT/$target"
  for name in $RUST_BINARIES; do printf '%s\n' "$target/release/$name"; done
  for name in $VIRT_BINARIES $PLAIN_DAEMON_BINARIES; do printf '%s\n' "$ROOT/daemon/.build/release/$name"; done
}

vendor_binaries() {
  local lib
  printf '%s\n' "$ROOT/daemon/Vendor/caddy/caddy" "$ROOT/daemon/Vendor/dex/dex"
  for lib in "$ROOT"/daemon/Vendor/qemu-img/lib/*.dylib; do
    [ -f "$lib" ] && printf '%s\n' "$lib"
  done
  printf '%s\n' "$ROOT/daemon/Vendor/qemu-img/qemu-img"
}

wants_virtualization() {
  case " $VIRT_BINARIES " in
    *" $(basename "$1") "*) return 0 ;;
    *) return 1 ;;
  esac
}

cmd_binaries() {
  [ -n "$IDENTITY" ] || adhoc_warning
  local path
  while IFS= read -r path; do
    if wants_virtualization "$path"; then
      sign "$path" --entitlements "$ENTITLEMENTS"
    else
      sign "$path"
    fi
  done < <(release_binaries)
}

cmd_vendor() {
  [ -n "$IDENTITY" ] || adhoc_warning
  local path
  while IFS= read -r path; do
    sign "$path"
  done < <(vendor_binaries)
}

cmd_app() {
  local app=${1:-$APP_DEFAULT}
  [ -d "$app" ] || die "missing app bundle $app"
  [ -n "$IDENTITY" ] || adhoc_warning
  local sparkle="$app/Contents/Frameworks/Sparkle.framework" service
  if [ -d "$sparkle" ]; then
    for service in "$sparkle"/Versions/Current/XPCServices/*.xpc; do
      sign "$service" --preserve-metadata=entitlements
    done
    sign "$sparkle/Versions/Current/Autoupdate" --preserve-metadata=entitlements
    sign "$sparkle/Versions/Current/Updater.app" --preserve-metadata=entitlements
    sign "$sparkle/Versions/Current"
  fi
  sign "$app"
  codesign --verify --deep --strict "$app"
}

entitlement_keys() {
  codesign -d --entitlements - --xml "$1" 2>/dev/null | python3 -I -c '
import plistlib, sys
data = sys.stdin.buffer.read()
print(" ".join(sorted(plistlib.loads(data)))) if data.strip() else print("")
'
}

check_signature() {
  local path=$1 details
  codesign --verify --strict "$path" || die "invalid signature: $path"
  if [ -n "$IDENTITY" ]; then
    details="$(codesign -d --verbose=2 "$path" 2>&1)"
    case "$details" in
      *"Authority=Developer ID Application"*) ;;
      *) die "$path is not signed with a Developer ID Application identity" ;;
    esac
    case "$details" in
      *"(runtime)"*) ;;
      *) die "$path lacks the hardened runtime" ;;
    esac
    case "$details" in
      *"Timestamp="*) ;;
      *) die "$path lacks a secure timestamp" ;;
    esac
  fi
}

cmd_verify() {
  local path keys
  while IFS= read -r path; do
    check_signature "$path"
    keys="$(entitlement_keys "$path")"
    if wants_virtualization "$path"; then
      [ "$keys" = "com.apple.security.virtualization" ] \
        || die "$path entitlements must be exactly com.apple.security.virtualization (got: ${keys:-none})"
    else
      [ -z "$keys" ] || die "$path must not carry entitlements (got: $keys)"
    fi
  done < <(release_binaries; vendor_binaries)
  local app=${1:-$APP_DEFAULT}
  if [ "$#" -gt 0 ] || [ -d "$app" ]; then
    codesign --verify --deep --strict "$app" || die "invalid app signature: $app"
    [ -z "$IDENTITY" ] || check_signature "$app"
  fi
  echo "sign-macos: verified ($(mode))"
}

notary_args() {
  if [ -n "${APPLE_API_KEY:-}" ] && [ -n "${APPLE_API_ISSUER:-}" ] && [ -n "${APPLE_API_KEY_PATH:-}" ]; then
    printf '%s\n' --key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY" --issuer "$APPLE_API_ISSUER"
  elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_PASSWORD:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ]; then
    printf '%s\n' --apple-id "$APPLE_ID" --password "$APPLE_PASSWORD" --team-id "$APPLE_TEAM_ID"
  else
    return 1
  fi
}

cmd_notarize() {
  [ "$#" -gt 0 ] || die "notarize needs at least one file"
  # A release may run without credentials. Report success only after every
  # submission and stapler validation below has actually succeeded.
  if [ -z "$IDENTITY" ]; then
    warn "notarization skipped: ad-hoc signed artefacts cannot be notarized" "NOT notarized"
    [ -z "${GITHUB_OUTPUT:-}" ] || echo "notarized=false" >> "$GITHUB_OUTPUT"
    return 0
  fi
  local args=()
  local line
  if ! notary_output="$(notary_args)"; then
    warn "notarization skipped: no notary credentials (APPLE_API_KEY/APPLE_API_ISSUER/APPLE_API_KEY_PATH or APPLE_ID/APPLE_PASSWORD/APPLE_TEAM_ID)" "NOT notarized"
    [ -z "${GITHUB_OUTPUT:-}" ] || echo "notarized=false" >> "$GITHUB_OUTPUT"
    return 0
  fi
  while IFS= read -r line; do args+=("$line"); done <<<"$notary_output"
  local file submit tmp
  for file in "$@"; do
    [ -e "$file" ] || die "missing $file"
    submit="$file"
    tmp=""
    if [ -d "$file" ]; then
      tmp="$(mktemp -d)"
      submit="$tmp/$(basename "$file").zip"
      ditto -c -k --keepParent "$file" "$submit"
    fi
    echo "sign-macos: notarizing $(basename "$file")"
    xcrun notarytool submit "$submit" "${args[@]}" --wait --timeout 30m
    [ -z "$tmp" ] || rm -rf "$tmp"
    case "$file" in
      *.tar.gz|*.zip) ;;
      *) xcrun stapler staple "$file"; xcrun stapler validate "$file" ;;
    esac
  done
  [ -z "${GITHUB_OUTPUT:-}" ] || echo "notarized=true" >> "$GITHUB_OUTPUT"
}

command=${1:-}
[ -n "$command" ] || die "usage: sign-macos.sh binaries|vendor|app|verify|notarize|mode"
shift
case "$command" in
  binaries|vendor|app)
    [ -z "$LOCAL_IDENTITY" ] || { resolve_local_identity; report_local_identity; } ;;
esac
case "$command" in
  binaries) cmd_binaries ;;
  vendor) cmd_vendor ;;
  app) cmd_app "$@" ;;
  verify) cmd_verify "$@" ;;
  notarize) cmd_notarize "$@" ;;
  mode) mode ;;
  *) die "unknown command $command" ;;
esac
