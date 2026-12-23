#!/usr/bin/env bash
# Build and install one canonical Mac app; never change existing study data on update.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/.." && pwd)"
snapshot="${1:-$root/deliverables/kpad-study-backup.m4se14/study.recovered.json}"
mac_home="${NGSL_MAC_HOME:-$HOME}"
data="$mac_home/Library/Containers/com.jonlimx.ngslGo/Data/Documents/ngsl_go"
destination="$mac_home/Applications/NGSL Go.app"
bundle="$root/app/build/macos/Build/Products/Release/ngsl_go.app"
lsregister='/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'
# A test SDK can supply these commands through PATH; production uses Apple's tools.
if command -v lsregister >/dev/null 2>&1; then lsregister="$(command -v lsregister)"; fi
staged=''
installed=false

identifier() {
  python3 - "$1/Contents/Info.plist" <<'PY'
import plistlib, sys
try:
    with open(sys.argv[1], 'rb') as f:
        print(plistlib.load(f).get('CFBundleIdentifier', ''))
except (OSError, ValueError):
    sys.exit(1)
PY
}

# Keep Xcode's real and logical build paths identical. Moving DerivedData or
# building through a symlink can invalidate precompiled module paths. An
# unlinked legacy directory is outside the active build path.
prepare_build_directory() {
  local visible="$root/app/build/macos" legacy="$root/app/build/macos.noindex"
  mkdir -p "$root/app/build"
  if [[ -L "$visible" ]]; then
    [[ "$(readlink "$visible")" == macos.noindex && ! -L "$legacy" ]] || {
      printf 'macOS 构建目录使用了其他软链接，已停止：%s\n' "$visible" >&2
      return 1
    }
    retire_build_apps
    rm "$visible"
    if [[ -d "$legacy" ]]; then
      mv "$legacy" "$visible"
    fi
    # Module caches contain absolute paths from the former directory.
    rm -rf "$visible/Build/Intermediates.noindex" \
      "$visible/SDKExplicitPrecompiledModules" "$visible/ModuleCache.noindex" \
      "$visible/SDKStatCaches.noindex" "$visible/CompilationCache.noindex"
  fi
  mkdir -p "$visible"
  touch "$visible/.metadata_never_index"
}

# Only unregister this bundle ID, keeping the installed path. Do not reset the
# Launch Services database or change other apps' file/URL associations.
retire_old_registrations() {
  [[ -x "$lsregister" ]] || return 0
  python3 - "$lsregister" "$destination" <<'PY'
import os, re, subprocess, sys
command, installed = sys.argv[1:]
result = subprocess.run([command, '-dump'], capture_output=True, text=True)
if result.returncode:
    sys.exit(0)
for block in re.split(r'^-{10,}\s*$', result.stdout, flags=re.M):
    if not re.search(r'^identifier:\s+com\.jonlimx\.ngslGo(?:\s|$)', block, re.M):
        continue
    match = re.search(r'^path:\s+(.+)$', block, re.M)
    if not match:
        continue
    path = match.group(1).strip()
    if os.path.realpath(path) != os.path.realpath(installed):
        subprocess.run([command, '-u', path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
PY
}

# Called on success AND failure: failed builds must not leave another .app for
# Spotlight to discover. Only delete verified NGSL bundles in our build tree.
retire_build_apps() {
  python3 - "$root/app/build" "$lsregister" <<'PY'
import os, plistlib, subprocess, sys
from pathlib import Path
build, command = Path(sys.argv[1]), sys.argv[2]
seen = set()
for parent in (build/'macos', build/'macos.noindex'):
    products = parent/'Build/Products'
    if not products.is_dir():
        continue
    for app in products.glob('*/*.app'):
        real = app.resolve()
        if app.is_symlink() or not real.is_relative_to(build.resolve()):
            continue
        if real in seen:
            continue
        seen.add(real)
        try:
            with (app/'Contents/Info.plist').open('rb') as f:
                if plistlib.load(f).get('CFBundleIdentifier') != 'com.jonlimx.ngslGo':
                    continue
        except (OSError, ValueError):
            continue
        # Include the former lexical path and the canonical .noindex path.
        if os.path.isfile(command) and os.access(command, os.X_OK):
            for path in {str(app), str(real), str(build/'macos/Build/Products'/app.parent.name/app.name)}:
                subprocess.run([command, '-u', path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        import shutil
        shutil.rmtree(app)
PY
}

refresh_installed_registration() {
  [[ -d "$destination" ]] || return 0
  [[ "$(identifier "$destination")" == com.jonlimx.ngslGo ]] || return 0
  if [[ -x "$lsregister" ]]; then
    "$lsregister" -gc >/dev/null 2>&1 || true
    "$lsregister" -f "$destination" >/dev/null 2>&1 || true
  fi
  # Refresh only our installed bundle, never rebuild all Spotlight indexes.
  if command -v mdimport >/dev/null 2>&1; then
    mdimport -i "$destination" >/dev/null 2>&1 || true
  fi
}

cleanup() {
  local status=$?
  trap - EXIT
  set +e
  if [[ -n "$staged" && -e "$staged/old" ]]; then
    if [[ ! -e "$destination" ]]; then
      mv "$staged/old" "$destination"
    elif [[ "$installed" == true ]]; then
      rm -rf "$staged/old"
    fi
  fi
  retire_old_registrations
  retire_build_apps
  refresh_installed_registration
  if [[ -n "$staged" ]]; then
    if [[ ! -e "$staged/old" ]]; then
      rm -rf "$staged"
      rm -f "$mac_home/Applications/.ngsl-install.noindex/.metadata_never_index"
      rmdir "$mac_home/Applications/.ngsl-install.noindex" 2>/dev/null || true
    else
      printf '旧应用已保留，恢复路径：%s\n' "$staged/old" >&2
    fi
  fi
  exit "$status"
}
trap cleanup EXIT

build_mac_app() {
  prepare_build_directory
  retire_old_registrations
  cd "$root/app"
  # Refresh SDK paths so no previous temporary Flutter SDK is referenced.
  flutter pub get || return 1
  flutter build macos --release --no-pub || return 1
  [[ "$(identifier "$bundle")" == com.jonlimx.ngslGo ]] || {
    printf '构建产物的应用标识不正确，已停止。\n' >&2; return 1;
  }
  codesign --verify "$bundle"
}

stage_new_app() {
  mkdir -p "$mac_home/Applications/.ngsl-install.noindex"
  staged="$(mktemp -d "$mac_home/Applications/.ngsl-install.noindex/update.XXXXXX")"
  touch "$mac_home/Applications/.ngsl-install.noindex/.metadata_never_index"
  ditto "$bundle" "$staged/new"
  codesign --verify "$staged/new"
}

if [[ "${1:-}" == --update ]]; then
  [[ "$(identifier "$destination")" == com.jonlimx.ngslGo ]] || {
    printf '安装位置不是 NGSL Go，已停止替换：%s\n' "$destination" >&2; exit 1;
  }
  build_mac_app
  stage_new_app
  mv "$destination" "$staged/old"
  if ! mv "$staged/new" "$destination"; then
    mv "$staged/old" "$destination"
    exit 1
  fi
  installed=true
  # Remove obsolete registrations before publishing just the canonical app.
  retire_old_registrations
  retire_build_apps
  refresh_installed_registration
  open "$destination"
  printf 'NGSL Go 已更新；已清理历史应用注册，仅保留正式安装入口。\n'
  exit 0
fi

# A first install must never overwrite existing records or require uninstalling.
[[ ! -e "$destination" ]] || { printf '应用已存在，请使用 --update。\n' >&2; exit 1; }
if [[ -e "$data/study.json" || -e "$data/study.json.bak" || -e "$data/study.json.pending" ]]; then
  printf 'Mac 上已有学习记录，已停止导入：%s\n' "$data" >&2
  exit 1
fi
python3 - "$snapshot" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    data = json.load(f)
if data.get('version') != 1 or not data.get('learners'):
    raise SystemExit('学习记录格式无效，已停止。')
for learner in data['learners']:
    if not isinstance(data['profiles'][learner['id']].get('progress'), dict):
        raise SystemExit('缺少词汇进度，已停止。')
PY
build_mac_app
stage_new_app
mkdir -p "$data"
# ln is atomic and refuses replacement if a running app created data meanwhile.
temporary="$(mktemp "$data/.study-import.XXXXXX")"
cp "$snapshot" "$temporary"
if ! ln "$temporary" "$data/study.json"; then
  rm -f "$temporary"
  exit 1
fi
rm -f "$temporary"
mv "$staged/new" "$destination"
installed=true
retire_old_registrations
retire_build_apps
refresh_installed_registration
open "$destination"
printf 'NGSL Go 已安装；仅注册正式安装入口。\n'
