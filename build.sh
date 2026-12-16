#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$#" -eq 0 ]; then
    # 默认同时出 rootless 与 roothide（arm64e、免转换）两个包。
    set -- rootless roothide
elif [ "$#" -eq 1 ] && [ "$1" = all ]; then
    set -- rootful rootless roothide
fi

# Validate every scheme before starting a build.
for scheme in "$@"; do
    case "$scheme" in
        rootful|rootless|roothide) ;;
        *) printf 'Unknown scheme: %s\n' "$scheme" >&2; exit 2 ;;
    esac
done

: "${THEOS:?Set THEOS to a compatible Theos toolchain first}"

# 每次出包把 patch 位 +1（1.0.0 -> 1.0.1 -> 1.0.2），保证新包一定比旧包版本高，
# 覆盖安装不会因为版本号相同被判成「无需升级」。多 scheme 只递增一次，共用同一版本。
# 只做编译验证时用 NO_BUMP=1 跳过递增，避免浪费版本号。
previous_version=""
restore_version() {
    [ -n "$previous_version" ] || return 0
    sed "s/^Version:.*/Version: ${previous_version}/" control > control.version.tmp
    mv control.version.tmp control
    printf 'Build failed, control version restored to %s\n' "$previous_version" >&2
}
trap restore_version EXIT

if [ "${NO_BUMP:-0}" = "1" ]; then
    printf 'Version bump skipped (NO_BUMP=1)\n'
else
    current="$(sed -n 's/^Version:[[:space:]]*//p' control | head -n 1 | tr -d ' \r')"
    major="$(printf '%s' "$current" | cut -d. -f1)"
    minor="$(printf '%s' "$current" | cut -d. -f2)"
    patch="$(printf '%s' "$current" | cut -d. -f3)"
    [ -n "$major" ] || major=1
    case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
    case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
    next="${major}.${minor}.$((patch + 1))"
    sed "s/^Version:.*/Version: ${next}/" control > control.version.tmp
    mv control.version.tmp control
    previous_version="$current"
    printf 'Version: %s -> %s\n' "$current" "$next"
fi

# 诊断报告里的「插件版本」改成真版本号。
# 以前 Diagnose.m 里写死 1.7.46，用户贴报告时版本对不上，排查先卡在这一步。
# 这里每次编译前按 control 的 Version 生成一个头文件，NO_BUMP 与自动递增都跟得上。
version_now="$(sed -n 's/^Version:[[:space:]]*//p' control | head -n 1 | tr -d ' \r')"
printf '#define GP_DOCKPAGER_VERSION @"%s"\n' "${version_now:-unknown}" > Sources/GUsingDockPagerVersion.h

need_roothide=0
for scheme in "$@"; do
    case "$scheme" in
        roothide) need_roothide=1; continue ;;
    esac
    package_scheme="$scheme"
    if [ "$scheme" = rootful ]; then package_scheme=""; fi
    printf '\nBuilding %s\n' "$scheme"
    make clean THEOS_PACKAGE_SCHEME="$package_scheme"
    make package THEOS_PACKAGE_SCHEME="$package_scheme"
done

# roothide 原生包：从同一份 .theos 产物重打，路径去掉 /var/jb、架构 iphoneos-arm64e。
# 这样装上就是原生 roothide 包，不会生成 .roothidepatch，也不需要「转换」。
if [ "$need_roothide" = 1 ]; then
    printf '\nPackaging roothide (arm64e)\n'
    sh tools/make-roothide.sh
fi

previous_version=""
printf '\nDone. Package version: %s\n' \
    "$(sed -n 's/^Version:[[:space:]]*//p' control | head -n 1 | tr -d ' \r')"
