#!/usr/bin/env bash
# Builds the optional tweaks into $GITHUB_WORKSPACE/<out>.deb.
#
# Enabled tweaks come in as arguments (their short names from the table below).
# Dependencies (YTVideoOverlay, YouGroupSettings) are added automatically.
#
# Every .deb is cached in $DEB_CACHE under a key made of the tweak's commit,
# its make flags, the fork's patches for it (.github/patches/<name>) and a base hash (Theos cache key, YouTubeHeader, PSHeader and
# the dependency tweaks' commits), so an unchanged tweak is not rebuilt.
set -euo pipefail

: "${THEOS:?}" "${GITHUB_WORKSPACE:?}" "${DEB_CACHE:?}" "${THEOS_CACHE_KEY:?}"
WS="$GITHUB_WORKSPACE"
PATCHES="$(cd "$(dirname "$0")/../patches" 2>/dev/null && pwd || echo /nonexistent)"
mkdir -p "$DEB_CACHE"

# name | repo (or local:<dir> under .github/extras) | pinned commit (empty = HEAD) | subdir | extra make args | needs | out
TABLE='
ygs|PoomSmart/YouGroupSettings||.|||ygs
ytvo|PoomSmart/YTVideoOverlay||.||ygs|ytvo
youpip|PoomSmart/YouPiP||.||ytvo|youpip
ytuhd|Tonwalter888/YTUHD||.||ytvo|ytuhd
yq|PoomSmart/YouQuality||.||ytvo|yq
ryd|PoomSmart/Return-YouTube-Dislikes||.||ygs|ryd
ytabc|PoomSmart/YTABConfig||.|||ytabc
demc|therealFoxster/DontEatMyContent||.|ADDITIONAL_CFLAGS=-fcommon|ygs|demc
yts|aricloverEXTRA/YouTimeStamp||.||ytvo|yts
youspeed|PoomSmart/YouSpeed|cff3dab5ce50009f443db83bbedc84b1e364fbf0|.||ytvo|youspeed
ygc|PoomSmart/YouGetCaption||.||ytvo|ygc
ytweaks|fosterbarnes/YTweaks||.|TARGET=iphone:clang:16.5:17.0 ADDITIONAL_CFLAGS=-Wno-deprecated-declarations||ytweaks
ytlcm|Mark02-2012/YTLowContrastMode||.|ARCHS=arm64 TARGET=iphone:clang:16.5:17.0 ADDITIONAL_CFLAGS=-Wno-deprecated-declarations||ytlcm
yrecap|local:YouRecap||.|||yrecap
ytpcompat|local:YTPlusCompat||.|||ytpcompat
yfpi|mrdrvt99/YouFixPlaybackIssues|1c36dfadea14c6ba6078ecf89ee87a7f7175876e|YouFixPlaybackIssues|||yfpi
ytkace|itzzace/ytkace|2e97fd5ed774b6a0f9ec1e32decc7b5fcb28bec4|.|THEOS_PACKAGE_SCHEME=rootless||ytkace
'
# YouSpeed and YTKACE are pinned because .github/patches/<name> applies on top of that commit.
# YouFixPlaybackIssues has no license; it is pinned to a commit that was read in full.
# YTweaks and YTLowContrastMode use @available, which needs compiler-rt that the
# Linux toolchain lacks; an iOS 17 minimum lets the compiler fold those checks.

field() { awk -F'|' -v n="$1" -v f="$2" '$1==n {print $f}' <<<"$TABLE"; }
known() { [ -n "$(field "$1" 1)" ]; }

# Resolve the set of tweaks to build, dependencies first.
declare -A want=()
order=()
add() {
  local n=$1 d
  known "$n" || { echo "::error::Unknown tweak: $n"; exit 1; }
  [ -n "${want[$n]:-}" ] && return
  for d in $(field "$n" 6 | tr ',' ' '); do add "$d"; done
  want[$n]=1
  order+=("$n")
}
for n in "$@"; do add "$n"; done
if [ ${#order[@]} -eq 0 ]; then
  echo "No tweaks to build"
  exit 0
fi
echo "Tweaks: ${order[*]}"

# Clone sources (cheap, shallow) so dependents always find ../YTVideoOverlay etc.
for n in "${order[@]}"; do
  repo=$(field "$n" 2); pin=$(field "$n" 3); dir=${repo#*/}; dir=${dir#local:}
  rm -rf "${WS:?}/${dir:?}"
  if [[ "$repo" == local:* ]]; then
    cp -R "$(dirname "$0")/../extras/$dir" "$WS/$dir"
  elif [ -n "$pin" ]; then
    git init -q "$WS/$dir"
    git -C "$WS/$dir" fetch -q --depth=1 "https://github.com/$repo.git" "$pin"
    git -C "$WS/$dir" checkout -q FETCH_HEAD
  else
    git clone -q --depth=1 "https://github.com/$repo.git" "$WS/$dir"
  fi
  # Fork changes to upstream tweaks live in .github/patches/<name>/*.patch.
  for p in "$PATCHES/$n"/*.patch; do
    [ -e "$p" ] || continue
    echo "Patching $n: $(basename "$p")"
    git -C "$WS/$dir" apply --whitespace=nowarn "$p"
  done
done

rev() {
  if [ -d "$1/.git" ]; then git -C "$1" rev-parse HEAD
  elif [ -d "$1" ]; then (cd "$1" && find . -type f -not -path './.theos/*' -not -path './packages/*' | LC_ALL=C sort | xargs sha256sum | sha256sum | cut -d' ' -f1)
  else echo none; fi
}
base=$(printf '%s\n' "v1" "$THEOS_CACHE_KEY" \
  "$(rev "$THEOS/include/YouTubeHeader")" "$(rev "$THEOS/include/PSHeader")" \
  "$( [ -n "${want[ytvo]:-}" ] && rev "$WS/YTVideoOverlay" )" \
  "$( [ -n "${want[ygs]:-}" ] && rev "$WS/YouGroupSettings" )" | sha256sum | cut -c1-16)

built=0
used=()
for n in "${order[@]}"; do
  repo=$(field "$n" 2); dir=${repo#*/}; dir=${dir#local:}; sub=$(field "$n" 4); args=$(field "$n" 5); out=$(field "$n" 7)
  patches=$({ cat "$PATCHES/$n"/*.patch 2>/dev/null || true; } | sha256sum | cut -c1-8)
  key="$n-$(rev "$WS/$dir" | cut -c1-12)-$(printf '%s' "$args" | sha256sum | cut -c1-8)-$patches-$base.deb"
  used+=("$key")
  if [ -f "$DEB_CACHE/$key" ]; then
    echo "::group::$n (cached)"; echo "$key"; echo "::endgroup::"
  else
    echo "::group::Build $n"
    # shellcheck disable=SC2086
    (cd "$WS/$dir/$sub" && make clean package DEBUG=0 FINALPACKAGE=1 $args)
    mv "$WS/$dir/$sub"/packages/*.deb "$DEB_CACHE/$key"
    built=$((built + 1))
    echo "::endgroup::"
  fi
  cp "$DEB_CACHE/$key" "$WS/$out.deb"
done

# Keep only what this run used, so the cache does not grow forever.
for f in "$DEB_CACHE"/*.deb; do
  [ -e "$f" ] || continue
  keep=0
  for k in "${used[@]}"; do [ "$(basename "$f")" = "$k" ] && keep=1; done
  [ $keep -eq 1 ] || rm -f "$f"
done

echo "Built $built, reused $(( ${#order[@]} - built ))"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "built=$built" >> "$GITHUB_OUTPUT"
fi
