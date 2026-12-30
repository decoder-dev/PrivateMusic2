#!/usr/bin/env bash
# Package an unsigned .app into a sideload-compatible .ipa
#
# Uses Info-ZIP with Apple's unsigned IPA recipe:
#   zip -0 -y -r App.ipa Payload
# This keeps explicit Payload/ directory entries and Unix file-type bits
# that Python zipfile omits and that many on-device signers require.
#
# Usage:
#   package_unsigned_ipa.sh [--strip-watch] <path-to-app> <output-ipa>
set -euo pipefail

strip_watch=0
if [[ "${1:-}" == "--strip-watch" ]]; then
  strip_watch=1
  shift
fi

if [[ $# -ne 2 ]]; then
  echo "usage: $0 [--strip-watch] <path-to-app> <output-ipa>" >&2
  exit 2
fi

app_path="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
mkdir -p "$(dirname "$2")"
output_path="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"

if [[ ! -d "$app_path" || "$app_path" != *.app ]]; then
  echo "invalid .app path: $app_path" >&2
  exit 3
fi

if ! command -v zip >/dev/null 2>&1; then
  echo "zip (Info-ZIP) is required to package IPA" >&2
  exit 4
fi

work_dir="$(mktemp -d)"
# Stage the archive beside its destination so a failed validation cannot
# replace an existing valid output, and the final rename is on one filesystem.
stage_dir=""
cleanup() {
  rm -rf "$work_dir"
  if [[ -n "$stage_dir" ]]; then rm -rf "$stage_dir"; fi
}
trap cleanup EXIT
stage_dir="$(mktemp -d "$(dirname "$output_path")/.privatemusic-ipa.XXXXXXXX")"
staged_path="$stage_dir/package.ipa"

mkdir -p "$work_dir/Payload"
# Avoid AppleDouble / resource-fork sidecars that break third-party unzippers.
export COPYFILE_DISABLE=1
if command -v ditto >/dev/null 2>&1; then
  ditto "$app_path" "$work_dir/Payload/$(basename "$app_path")"
else
  cp -a "$app_path" "$work_dir/Payload/$(basename "$app_path")"
fi

if [[ "$strip_watch" -eq 1 ]]; then
  rm -rf "$work_dir/Payload/"*.app/PlugIns/PrivateMusicWatch.app
  rm -rf "$work_dir/Payload/"*.app/Watch
fi

find "$work_dir/Payload" -name '.DS_Store' -delete 2>/dev/null || true
find "$work_dir/Payload" -name '._*' -delete 2>/dev/null || true

(
  cd "$work_dir"
  # Apple unsigned IPA recipe (see .ipa on Wikipedia):
  # store compression, preserve symlinks, recurse Payload/.
  # Info-ZIP writes Payload/ directory entries + S_IFREG/S_IFDIR attrs.
  zip -0 -y -q -r "$staged_path" Payload
)

unzip -t "$staged_path" >/dev/null

python3 - "$staged_path" "$strip_watch" <<'PY'
import plistlib
import stat
import sys
import zipfile

path = sys.argv[1]
strip_watch = sys.argv[2] == "1"

with zipfile.ZipFile(path) as archive:
    if archive.testzip() is not None:
        raise SystemExit("IPA contains a corrupted ZIP entry")
    names = archive.namelist()
    if not names:
        raise SystemExit("IPA is empty")
    if "Payload/" not in names:
        raise SystemExit(
            "IPA is missing explicit Payload/ directory entry "
            "(required by many sideload unzippers)"
        )
    if not all(name.startswith("Payload/") for name in names):
        raise SystemExit("IPA contains files outside Payload")
    junk = [
        name
        for name in names
        if name.startswith("__MACOSX")
        or "/__MACOSX/" in name
        or name.rsplit("/", 1)[-1].startswith("._")
    ]
    if junk:
        raise SystemExit(
            "IPA contains AppleDouble/junk entries: " + ", ".join(junk[:5])
        )
    app_dirs = [
        name
        for name in names
        if name.startswith("Payload/")
        and name.endswith(".app/")
        and name.count(".app/") == 1
        and name.count("/") == 2
    ]
    if len(app_dirs) != 1:
        raise SystemExit(
            "IPA must contain exactly one Payload/*.app/ directory entry, "
            f"found {app_dirs!r}"
        )
    def validate_app(prefix: str) -> None:
        plist_name = prefix + "Info.plist"
        if plist_name not in names:
            raise SystemExit(f"IPA is missing {plist_name}")
        try:
            plist = plistlib.loads(archive.read(plist_name))
        except (plistlib.InvalidFileException, ValueError, TypeError) as error:
            raise SystemExit(f"Invalid application Info.plist: {plist_name}: {error}") from error
        executable = plist.get("CFBundleExecutable") if isinstance(plist, dict) else None
        if (not isinstance(executable, str) or not executable or executable in {".", ".."}
                or "/" in executable or "\\" in executable):
            raise SystemExit(f"Invalid CFBundleExecutable in {plist_name}")
        executable_name = prefix + executable
        try:
            info = archive.getinfo(executable_name)
        except KeyError:
            raise SystemExit(f"IPA is missing executable {executable_name}") from None
        mode = (info.external_attr >> 16) & 0xFFFF
        if info.is_dir() or info.file_size == 0 or not stat.S_ISREG(mode) or not (mode & 0o111):
            raise SystemExit(f"Invalid application executable: {executable_name}")

    validate_app(app_dirs[0])
    if any("/Watch/" in name for name in names):
        raise SystemExit(
            "IPA contains legacy Watch/ content; watchOS requires PlugIns/"
        )

    has_watch_plugin = any(
        name.endswith("/PlugIns/PrivateMusicWatch.app/Info.plist")
        for name in names
    )
    if strip_watch:
        if has_watch_plugin:
            raise SystemExit("strip-watch IPA still contains the Watch app")
    else:
        watch_prefixes = {
            name.removesuffix("Info.plist")
            for name in names
            if name.endswith(
                "/PlugIns/PrivateMusicWatch.app/Info.plist"
            )
        }
        if len(watch_prefixes) != 1:
            raise SystemExit(
                "IPA is missing exactly one embedded PrivateMusicWatch app"
            )
        watch_prefix = next(iter(watch_prefixes))
        validate_app(watch_prefix)

    # Info-ZIP sets S_IFREG (0o100000) on files; reject broken attrs.
    bad_attrs = []
    for info in archive.infolist():
        if info.filename.endswith("/"):
            continue
        mode = (info.external_attr >> 16) & 0xFFFF
        if mode and (mode & 0o170000) == 0:
            bad_attrs.append(info.filename)
    if bad_attrs:
        raise SystemExit(
            "IPA file entries missing Unix file-type bits: "
            + ", ".join(bad_attrs[:5])
        )
PY

mv -f "$staged_path" "$output_path"
echo "Created $output_path"
