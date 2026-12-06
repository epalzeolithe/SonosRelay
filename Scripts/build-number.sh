#!/bin/sh
# Numéro de build : entier qui augmente de 1 quand le code source a changé depuis le build précédent.
# Le compteur est conservé dans .build-number (empreinte des sources, numéro, date du build) et écrit dans le
# Info.plist du produit :
#   CFBundleVersion = numéro de build
#   SonosRelayBuildDate = date (ISO 8601, UTC) du build qui a produit ce numéro
set -e

state="${PROJECT_DIR}/.build-number"
plist="${TARGET_BUILD_DIR}/${INFOPLIST_PATH}"

hash=$(cd "$PROJECT_DIR" && find SonosRelay project.yml Scripts \
    -type f ! -name .DS_Store ! -name '*.xcuserstate' ! -path '*/xcuserdata/*' -print0 \
    | LC_ALL=C sort -z | xargs -0 shasum | shasum | cut -d' ' -f1)

last_hash=""
number=0
stamp=""
if [ -f "$state" ]; then
    read -r last_hash number stamp < "$state" || true
fi

if [ "$hash" != "$last_hash" ] || [ -z "$stamp" ]; then
    [ "$hash" != "$last_hash" ] && number=$((number + 1))
    stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    echo "$hash $number $stamp" > "$state"
fi

/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $number" "$plist"
/usr/libexec/PlistBuddy -c "Set :SonosRelayBuildDate $stamp" "$plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :SonosRelayBuildDate string $stamp" "$plist"

# Date du bundle mise à jour : sinon LaunchServices et le Dock gardent en cache l'ancienne icône.
touch "${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
