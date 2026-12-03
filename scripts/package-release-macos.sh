#!/bin/bash
# Run one release stage for the selected primary UI and its transition packages.
set -euo pipefail
cd "$(dirname "$0")/.."

export PACKAGE_UI=${PACKAGE_UI:-native}
case "$PACKAGE_UI" in
    tauri) variants=(tauri) ;;
    native) variants=(native tauri-compat) ;;
    *) echo "Unsupported primary release UI: $PACKAGE_UI" >&2; exit 1 ;;
esac

check_package() {
    local pkg
    pkg=$(scripts/package-macos.sh --pkg-path)
    scripts/check-package-macos.sh "$pkg" "$@" | tee "dist/check-$PACKAGE_UI.log"
}

case "${1:-}" in
    build-apps)
        for variant in "${variants[@]}"; do
            export PACKAGE_UI="$variant"
            make package-ui
            app=$(scripts/package-macos.sh --app-path)
            scripts/sign-macos.sh verify "$app"
        done
        ;;
    notarize-apps)
        apps=()
        for variant in "${variants[@]}"; do
            app=$(PACKAGE_UI="$variant" scripts/package-macos.sh --app-path)
            apps+=("$app")
        done
        # A single result covers every submitted and stapled bundle.
        scripts/sign-macos.sh notarize "${apps[@]}"
        ;;
    package|build-packages)
        for variant in "${variants[@]}"; do
            export PACKAGE_UI="$variant"
            scripts/package-macos.sh
            if [[ $1 == package ]]; then check_package; fi
        done
        ;;
    assess)
        if [[ $# != 3 || ! $2 =~ ^(true|false)$ || ! $3 =~ ^(true|false)$ ]]; then
            echo "usage: $0 assess <apps-notarized: true|false> <packages-notarized: true|false>" >&2
            exit 2
        fi
        app_signing=$(scripts/sign-macos.sh mode)
        installer_signing=unsigned
        if [[ -n ${APPLE_INSTALLER_SIGNING_IDENTITY:-} ]]; then installer_signing=developer-id; fi
        gatekeeper="not assessed"
        if [[ $app_signing == developer-id && $installer_signing == developer-id && $2 == true && $3 == true ]]; then
            if [[ $(LC_ALL=C spctl --status) != "assessments enabled" ]]; then
                echo "Gatekeeper assessments must be enabled on the release runner" >&2
                exit 1
            fi
            set -- --gatekeeper
            gatekeeper=accepted
        else
            echo "Gatekeeper not assessed (app=$app_signing, installer=$installer_signing, notarized apps=$2 packages=$3)"
            set --
        fi
        for variant in "${variants[@]}"; do
            export PACKAGE_UI="$variant"
            check_package "$@"
        done
        echo "App signing: $app_signing. Installer signing: $installer_signing. Gatekeeper: $gatekeeper."
        if [[ -n ${GITHUB_OUTPUT:-} ]]; then
            printf 'app_signing=%s\ninstaller_signing=%s\ngatekeeper=%s\n' \
                "$app_signing" "$installer_signing" "$gatekeeper" >> "$GITHUB_OUTPUT"
        fi
        ;;
    *) echo "usage: $0 build-apps|notarize-apps|package|build-packages|assess" >&2; exit 2 ;;
esac
