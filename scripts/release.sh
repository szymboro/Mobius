#!/usr/bin/env bash
# Publishes the version in Resources/Info.plist: builds the .ipa, uploads it to a GitHub release and
# adds it to apps.json, the source SideStore and AltStore read updates from.
#
#   scripts/release.sh "What's new"     (--dry-run first: only builds and updates apps.json)
set -euo pipefail
cd "$(dirname "$0")/.."

dry=
if [[ ${1:-} == --dry-run ]]; then dry=1; shift; fi
notes=${1:?"usage: scripts/release.sh [--dry-run] \"What's new\""}
repo=szymboro/Mobius
version=$(python3 -c 'import plistlib; print(plistlib.load(open("Resources/Info.plist", "rb"))["CFBundleShortVersionString"])')
tag=v$version

if [[ -z $dry ]]; then
    [[ $(git branch --show-current) == main ]] || { echo "Not on main." >&2; exit 1; }
    [[ -z $(git status --porcelain) ]] || { echo "Commit your changes first." >&2; exit 1; }
    git fetch -q origin main
    [[ $(git rev-parse HEAD) == $(git rev-parse origin/main) ]] || { echo "Push (or pull) main first." >&2; exit 1; }
    if gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
        echo "$tag is already released; raise the version in Resources/Info.plist." >&2; exit 1
    fi
fi

xtool dev build --ipa
mkdir -p xtool/release
ipa=xtool/release/Mobius.ipa

NOTES=$notes REPO=$repo python3 - xtool/Mobius.ipa "$ipa" <<'PY'
import datetime, json, os, pathlib, plistlib, sys, zipfile

source, target = sys.argv[1:]
# The binary holds this computer's paths (with the user name); same length, so offsets stay valid.
home = os.path.expanduser("~").encode()
neutral = b"/" + b"x" * (len(home) - 1)
info = None
with zipfile.ZipFile(source) as old, zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as new:
    for item in old.infolist():
        data = old.read(item).replace(home, neutral)
        if item.filename.count("/") == 2 and item.filename.endswith(".app/Info.plist"):
            info = plistlib.loads(data)
        new.writestr(item, data)

repo, version = os.environ["REPO"], info["CFBundleShortVersionString"]
path = pathlib.Path("apps.json")
feed = json.loads(path.read_text())
app = feed["apps"][0]
assert app["bundleIdentifier"] == info["CFBundleIdentifier"]
# Stores refuse an app that asks for permissions its source doesn't list.
app["appPermissions"]["privacy"] = {k: v for k, v in info.items() if k.endswith("UsageDescription")}
app["versions"] = [{
    "version": version,
    "date": datetime.date.today().isoformat(),
    "localizedDescription": os.environ["NOTES"],
    "downloadURL": f"https://github.com/{repo}/releases/download/v{version}/Mobius.ipa",
    "size": os.path.getsize(target),
    "minOSVersion": info["MinimumOSVersion"],
}] + [v for v in app["versions"] if v["version"] != version]
path.write_text(json.dumps(feed, indent=2, ensure_ascii=False) + "\n")
PY

if [[ -n $dry ]]; then echo "Dry run: $ipa and apps.json are ready, nothing was published."; exit; fi

# The file first, so the source never points to a missing download.
gh release create "$tag" "$ipa" -R "$repo" --target "$(git rev-parse HEAD)" --title "Mobius $version" --notes "$notes"
git add apps.json
git commit -q -m "Release $version in the SideStore source"
git push -q origin main
echo "Released $version."
