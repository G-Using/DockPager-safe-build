#!/bin/sh
# 从 rootless 产物重打一个「roothide 原生」deb：
#   - 架构 iphoneos-arm64e
#   - 路径直接是 /Library/...（不带 /var/jb 前缀）
#   - 不带 rootless-compat 依赖
# 这样 Sileo 装进去就是原生的，不会生成 .roothidepatch，也不需要「转换」。
set -eu
cd "$(dirname "$0")/.."

STAGE=.theos/_/var/jb
if [ ! -d "$STAGE" ]; then
    printf '找不到 %s，请先 make package THEOS_PACKAGE_SCHEME=rootless\n' "$STAGE" >&2
    exit 1
fi

THEOS_BIN="${THEOS:-$HOME/theos}/bin"
DM_PL="$THEOS_BIN/dm.pl"
[ -f "$DM_PL" ] || { printf '找不到 dm.pl: %s\n' "$DM_PL" >&2; exit 1; }

PKG=$(sed -n 's/^Package:[[:space:]]*//p' control | head -n 1 | tr -d ' \r')
VERSION=$(sed -n 's/^Version:[[:space:]]*//p' control | head -n 1 | tr -d ' \r')
OUT="packages/${PKG}_${VERSION}_iphoneos-arm64e.deb"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/DEBIAN"
cp -a "$STAGE"/. "$WORK"/

# control：换架构、去掉 rootless 专用依赖，其余字段原样保留（Description 的缩进续行也要留）。
awk '
    /^Pre-Depends:/ { next }
    /^Architecture:/ { print "Architecture: iphoneos-arm64e"; next }
    { print }
' control > "$WORK/DEBIAN/control"

# Installed-Size 按实际内容重算（单位 KB），免得包管理器显示的体积不对。
SIZE=$(du -sk "$STAGE" | cut -f1)
awk -v size="$SIZE" '
    /^Installed-Size:/ { print "Installed-Size: " size; next }
    { print }
' "$WORK/DEBIAN/control" > "$WORK/control.new"
mv "$WORK/control.new" "$WORK/DEBIAN/control"

mkdir -p packages
rm -f "$OUT"
# 用 Theos 自带的 dm.pl（本机没有 dpkg-deb）。属主会写成 root:wheel。
#
# 1.7.59：压缩从 gzip 改成 lzma。
# 同一份内容：gzip -9 约 356KB，lzma -9 约 205KB（Sileo 里看到的包体积小 40%）。
# rootless 包本来就是 lzma（Theos 默认 -Zlzma），只有这个手工重打的 roothide 包
# 之前写死了 gzip，同一版两个包体积差 150KB 就是这么来的。
perl "$DM_PL" -b -Zlzma -z9 "$WORK" "$OUT" >/dev/null

printf 'roothide 包: %s\n' "$OUT"
sed -n 's/^\(Package\|Version\|Architecture\|Pre-Depends\|Depends\):/  \1:/p' "$WORK/DEBIAN/control" 2>/dev/null || true
grep -E '^(Package|Version|Architecture|Depends|Pre-Depends):' "$WORK/DEBIAN/control" | sed 's/^/  /'

# 自检：包里不能出现 var/jb（出现就说明还是 rootless 布局，装上去照样要转换）。
if ar p "$OUT" data.tar.lzma | tar -tf - --lzma > "$WORK/.listing" 2>/dev/null; then
    BAD=$(grep -c 'var/jb' "$WORK/.listing" || true)
    printf '  文件数: %s，含 var/jb 的路径: %s\n' "$(wc -l < "$WORK/.listing" | tr -d ' ')" "$BAD"
    if [ "$BAD" != "0" ]; then
        printf '  ✗ 布局不对，仍带 /var/jb，roothide 会当成 rootless 包去转换\n' >&2
        exit 1
    fi
    grep -E 'MobileSubstrate/DynamicLibraries|PreferenceBundles/[^/]+/$' "$WORK/.listing" | sed 's/^/    /'
fi
