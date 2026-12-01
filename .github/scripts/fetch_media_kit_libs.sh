#!/usr/bin/env bash
# 预取 media_kit 的 libmpv 预编译 jar 到 Gradle 期望的位置。
#
# 为什么需要：media_kit_libs_android_video 在 **Gradle 配置期** 里直接
# `new URL(...).openStream()` 下载 4 个 jar（arm64-v8a / armeabi-v7a / x86_64 /
# x86），没有重试也没有镜像回退。GitHub 的 release-assets 偶尔会回 618 /
# 5xx，一次失败整条 CI 就红（2026-12-01 那次就是这样，与代码无关）。
#
# 这个脚本按包内 build.gradle 里的清单（url + md5 + 目标路径）自己下载，
# 带重试与镜像回退，并做 MD5 校验；Gradle 看到文件已存在且校验通过就不会再联网。
#
# 用法（先 flutter pub get，让包落到 PUB_CACHE）：
#   bash .github/scripts/fetch_media_kit_libs.sh
# 可选环境变量：
#   PUB_CACHE        自定义 pub 缓存目录
#   MEDIA_KIT_MIRRORS 追加/覆盖镜像前缀（空格分隔，会加在原地址前面）
set -uo pipefail

PUB="${PUB_CACHE:-$HOME/.pub-cache}"
PKG="$(ls -d "$PUB"/hosted/pub.dev/media_kit_libs_android_video-* 2>/dev/null | sort -V | tail -1)"
if [ -z "${PKG:-}" ]; then
  echo "❌ 没找到 media_kit_libs_android_video（PUB_CACHE=$PUB），请先 flutter pub get" >&2
  exit 1
fi
GRADLE_FILE="$PKG/android/build.gradle"
if [ ! -f "$GRADLE_FILE" ]; then
  echo "❌ 缺少 $GRADLE_FILE" >&2
  exit 1
fi

# GitHub 前端代理（前缀式），逐个尝试；空串代表直连原地址
MIRRORS=( "" "https://ghfast.top/" "https://ghproxy.net/" "https://gh-proxy.com/" )
if [ -n "${MEDIA_KIT_MIRRORS:-}" ]; then
  # shellcheck disable=SC2206
  MIRRORS=( "" $MEDIA_KIT_MIRRORS )
fi

echo "==> media_kit 预编译库：$(basename "$PKG")"

ENTRIES="$(
  grep -oE '"url": "[^"]+", "md5": "[0-9a-f]{32}", "destination": file\("\$buildDir/[^"]+"\)' "$GRADLE_FILE" 2>/dev/null \
  | sed -E 's#.*"url": "([^"]+)".*"md5": "([^"]+)".*\$buildDir/([^"]+)".*#\1|\2|\3#'
)"
if [ -z "$ENTRIES" ]; then
  echo "⚠️  build.gradle 里没解析到下载清单，跳过（新版本可能改了写法）"
  exit 0
fi

# macOS 自带的是 md5，Linux 是 md5sum
md5_of() {
  if command -v md5sum >/dev/null 2>&1; then
    md5sum "$1" 2>/dev/null | awk '{print $1}'
  else
    md5 -q "$1" 2>/dev/null
  fi
}

fail=0
while IFS='|' read -r url md5 rel; do
  [ -n "${url:-}" ] || continue
  [ -n "${url:-}" ] || continue
  dest="$PKG/android/build/$rel"
  name="$(basename "$dest")"

  if [ -f "$dest" ] && [ "$(md5_of "$dest")" = "$md5" ]; then
    echo "    ✓ $name 已就绪"
    continue
  fi

  mkdir -p "$(dirname "$dest")"
  tmp="$dest.part.$$"
  ok=0
  for m in "${MIRRORS[@]}"; do
    echo "    ↓ $name ← ${m:-直连}${url}"
    rm -f "$tmp"
    if curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors \
            --connect-timeout 15 --max-time 900 \
            -o "$tmp" "${m}${url}"; then
      if [ "$(md5_of "$tmp")" = "$md5" ]; then
        mv -f "$tmp" "$dest"
        ok=1
        break
      fi
      echo "      MD5 不符，换下一个源"
    fi
  done
  rm -f "$tmp"
  if [ "$ok" != "1" ]; then
    echo "    ✗ $name 所有源都失败（期望 md5=$md5）" >&2
    fail=1
  fi
done <<<"$ENTRIES"

if [ "$fail" != "0" ]; then
  echo "❌ media_kit 预编译库没取全，Gradle 配置期会再联网并可能再次 618。" >&2
  echo "   可手动放好这 4 个 jar 后重跑，或稍后重试；目标目录：$PKG/android/build" >&2
  exit 1
fi
echo "✅ media_kit 预编译库已就绪，Gradle 不会再联网下载"
