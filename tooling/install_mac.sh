#!/usr/bin/env bash
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/.." && pwd)"
snapshot="${1:-$root/deliverables/kpad-study-backup.m4se14/study.recovered.json}"
data="$HOME/Library/Containers/com.jonlimx.ngslGo/Data/Documents/ngsl_go"
destination="$HOME/Applications/NGSL Go.app"

python3 - "$snapshot" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as file:
    data = json.load(file)
if data.get("version") != 1 or not data.get("learners"):
    raise SystemExit("学习记录格式无效，已停止。")
for learner in data["learners"]:
    profile = data["profiles"][learner["id"]]
    if not isinstance(profile.get("progress"), dict):
        raise SystemExit("缺少词汇进度，已停止。")
PY

cd "$root/app"
flutter build macos --release
bundle="$root/app/build/macos/Build/Products/Release/ngsl_go.app"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$bundle/Contents/Info.plist")" = com.jonlimx.ngslGo
if [[ -e "$destination" ]]; then
  printf '应用已存在，请退出并移走旧应用后再运行：%s\n' "$destination" >&2
  exit 1
fi
mkdir -p "$HOME/Applications" "$data"
if [[ -e "$data/study.json" || -e "$data/study.json.bak" || -e "$data/study.json.pending" ]]; then
  printf 'Mac 上已有学习记录，已停止导入：%s\n' "$data" >&2
  exit 1
fi
ditto "$bundle" "$destination"
# Copy the complete snapshot, including learner IDs and screening flags.
temporary="$(mktemp "$data/.study-import.XXXXXX")"
trap 'rm -f "$temporary"' EXIT
cp "$snapshot" "$temporary"
ln "$temporary" "$data/study.json"
open "$destination"
