#!/bin/bash
# Leaves /Applications/Pingu.app as the only registered Pingu app on this Mac, and removes the
# build output that registered the rest. Run it on the build Mac (deploy-apps.sh does, after every
# deploy), and at the end of any test build you made.
# Usage: Tools/tidy-builds.sh [--mine] [--refresh-notifications]
#   (default)                unregister every other Pingu*.app from LaunchServices; delete other
#                            checkouts' build output, but keep this checkout's build/ (build cache)
#   --mine                   also delete this checkout's build/ (use when a test build is finished)
#   --refresh-notifications  restart usernoted if anything was unregistered, so it drops its icon cache
# Deletes build output only (DerivedData-style folders, /tmp build folders), never a source tree,
# never anything under ~/Library, and nothing a running process still uses. Safe to repeat; missing
# folders are fine. The iOS placeholder under ~/Library/Daemon Containers is left registered.
set -uo pipefail
proj="$(cd "$(dirname "$0")/.." && pwd -P)"
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
mine=0 refresh=0
for a in "$@"; do
  case "$a" in
    --mine) mine=1 ;;
    --refresh-notifications) refresh=1 ;;
    *) echo "usage: tidy-builds.sh [--mine] [--refresh-notifications]" >&2; exit 2 ;;
  esac
done
[ "$(uname)" = Darwin ] && [ -x "$LSR" ] || { echo "tidy-builds: not a Mac, nothing to do"; exit 0; }

# Build output is only deleted under the places test builds go, never under ~/Library.
under_build_places() {
  case "$1" in
    "$HOME"/Library/*) return 1 ;;
    /private/tmp/*|/tmp/*|"$HOME"/pingu-build/*|"$HOME"/Documents/dev/pingu*/*|"$HOME"/Developer/pingu*/*) return 0 ;;
  esac
  return 1
}

registered() {
  "$LSR" -dump | awk '/^path:/ { sub(/^path:[ \t]+/, ""); sub(/ \(0x[0-9a-f]+\)$/, ""); print }' \
    | grep -E '/Pingu[^/]*\.app$' | grep -vxF /Applications/Pingu.app \
    | grep -v '/Library/Daemon Containers/' | sort -u
}

unregistered=0 removed=0 roots=()
while IFS= read -r app; do
  [ -n "$app" ] || continue
  "$LSR" -u "$app" >/dev/null 2>&1 && unregistered=$((unregistered + 1))
  # .../<derivedDataPath>/Build/Products/<config>/Pingu.app -> <derivedDataPath>
  case "$app" in */Build/Products/*) roots+=("${app%%/Build/Products/*}") ;; esac
done < <(registered)

# Folders to consider: the derivedDataPaths the registered apps came from, plus the usual places.
shopt -s nullglob
roots+=(/private/tmp/pingu-*/build "$HOME"/pingu-build/*/build/DerivedData* "$HOME"/Documents/dev/pingu*/build/DerivedData*)
# The path goes in through the environment: a grep or awk given it as an argument would match itself in ps.
in_use() { ps -axo command= | D="$1/" awk 'index($0, ENVIRON["D"]) { f = 1 } END { exit !f }'; }
while IFS= read -r d; do
  [ -d "$d" ] || continue
  case "$d" in "$proj/build"|"$proj/build/"*) [ "$mine" = 1 ] || continue ;; esac
  under_build_places "$d" || continue
  [ -e "$d/.git" ] || [ -e "$d/Sources" ] || [ -e "$d/project.yml" ] && continue   # a source tree, not build output
  if in_use "$d"; then echo "tidy-builds: $d is in use, left alone"; continue; fi
  rm -rf -- "$d" && removed=$((removed + 1))
done < <(printf '%s\n' ${roots[@]+"${roots[@]}"} | sort -u)

"$LSR" -f /Applications/Pingu.app >/dev/null 2>&1 || true
if [ "$refresh" = 1 ] && [ "$unregistered" -gt 0 ]; then killall usernoted 2>/dev/null || true; fi
echo "tidy-builds: unregistered $unregistered, removed $removed build folder(s); registered now:"
"$LSR" -dump | awk '/^path:/ { sub(/^path:[ \t]+/, ""); sub(/ \(0x[0-9a-f]+\)$/, ""); print }' | grep -E '/Pingu[^/]*\.app$' | sort -u | sed 's/^/  /'
