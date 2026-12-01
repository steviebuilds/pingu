#!/usr/bin/env bash
# Fails when files hold something that must never reach the public engine: an email address outside the example domains,
# a /home/<user> or /Users/<user> path, a *.ts.net name, a Tailscale IP (100.64.0.0/10), an international phone number,
# an Apple team ID in a DEVELOPMENT_TEAM/TeamID setting, a private key, or a hit from your private denylist.
#   leak-guard.sh --staged         what is staged (the index, not the working tree); the pre-commit hook runs this
#   leak-guard.sh --all            every tracked file of the current repository; CI runs this
#   leak-guard.sh <path>...        the given files, and the files under the given folders
# Prints "file:line: rule (abc***)" per finding, the match masked to its first three characters, and exits 1. A denylist hit
# prints only "file:line: denylist". Exit 0 when clean, 2 on a usage error or an unusable denylist.
# Private denylist: one case-insensitive extended regular expression per line (# starts a comment), read from the file named
# by PINGU_LEAK_DENYLIST, else DATA/leak-denylist.txt, plus any lines in the environment variable LEAK_DENYLIST (a CI secret).
# Allowed literal strings are listed in tools/leak-allowlist.txt, one per line, optionally scoped as "path-glob :: literal": a
# finding is ignored when its text sits inside an allowed string that appears on the same line. Binary files are skipped;
# staged images are listed for a check by eye.
set -uo pipefail

SELF="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SELF")"
ALLOWLIST="${PINGU_LEAK_ALLOWLIST:-$TOOLS_DIR/leak-allowlist.txt}"
ALLOWLIST_REL="tools/leak-allowlist.txt"

usage() { sed -n '2,14p' "$SELF" | sed 's/^# \{0,1\}//'; }

mode=""
paths=()
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
    --staged) mode=staged ;;
    --all) mode=all ;;
    --) ;;
    -*) echo "leak-guard: unknown option $arg" >&2; usage >&2; exit 2 ;;
    *) paths+=("$arg") ;;
  esac
done
if [ -n "$mode" ] && [ "${#paths[@]}" -gt 0 ]; then echo "leak-guard: give a mode or paths, not both" >&2; exit 2; fi
if [ -z "$mode" ]; then
  [ "${#paths[@]}" -gt 0 ] || { usage >&2; exit 2; }
  mode=paths
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FILES="$TMP/files"
RESULTS="$TMP/results"
: > "$FILES"; : > "$RESULTS"

case "$mode" in
  staged|all)
    ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "leak-guard: not inside a git repository" >&2; exit 2; }
    ;;
  paths) ROOT="$PWD" ;;
esac

case "$mode" in
  staged)
    git -C "$ROOT" diff --cached --name-only --diff-filter=ACMR -z > "$TMP/staged" || exit 2
    mkdir -p "$TMP/tree"
    if [ -s "$TMP/staged" ]; then
      git -C "$ROOT" checkout-index -z --stdin --prefix="$TMP/tree/" < "$TMP/staged" || exit 2
    fi
    while IFS= read -r -d '' f; do
      case "$(printf '%s' "$f" | tr '[:upper:]' '[:lower:]')" in
        *.png|*.jpg|*.jpeg|*.gif|*.webp|*.heic|*.tif|*.tiff|*.bmp|*.ico|*.svg) echo "leak-guard: image staged, check it by eye for personal data: $f" >&2 ;;
      esac
      [ "$f" = "$ALLOWLIST_REL" ] && continue
      [ -f "$TMP/tree/$f" ] && [ ! -L "$TMP/tree/$f" ] && printf '%s\0' "$f" >> "$FILES"
    done < "$TMP/staged"
    SCAN_DIR="$TMP/tree"
    ;;
  all)
    while IFS= read -r -d '' f; do
      [ "$f" = "$ALLOWLIST_REL" ] && continue
      [ -f "$ROOT/$f" ] && [ ! -L "$ROOT/$f" ] && printf '%s\0' "$f" >> "$FILES"
    done < <(git -C "$ROOT" ls-files -z)
    SCAN_DIR="$ROOT"
    ;;
  paths)
    for p in "${paths[@]}"; do
      if [ -d "$p" ]; then
        find "$p" \( -name .git -o -name node_modules \) -prune -o -type f ! -type l -print0 >> "$FILES"
      elif [ -f "$p" ] && [ ! -L "$p" ]; then
        printf '%s\0' "$p" >> "$FILES"
      else
        echo "leak-guard: no such file or folder: $p" >&2; exit 2
      fi
    done
    SCAN_DIR="$ROOT"
    ;;
esac

ALLOWED=()
ALLOWED_SCOPE=()
if [ -f "$ALLOWLIST" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      *' :: '*) ALLOWED_SCOPE+=("${line%% :: *}"); ALLOWED+=("${line#* :: }") ;;
      *) ALLOWED_SCOPE+=(""); ALLOWED+=("$line") ;;
    esac
  done < "$ALLOWLIST"
fi

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

allowed_by_list() {
  [ "${#ALLOWED[@]}" -gt 0 ] || return 1
  local hit text lit scope i
  hit="$(lower "$1")"
  text="$(sed -n "${3}p" "$SCAN_DIR/$2" 2>/dev/null | tr '[:upper:]' '[:lower:]')"
  for i in "${!ALLOWED[@]}"; do
    scope="${ALLOWED_SCOPE[$i]}"
    if [ -n "$scope" ]; then
      # shellcheck disable=SC2254
      case "$2" in $scope) ;; *) continue ;; esac
    fi
    lit="$(lower "${ALLOWED[$i]}")"
    case "$text" in *"$lit"*) ;; *) continue ;; esac
    case "$lit" in *"$hit"*) return 0 ;; esac
  done
  return 1
}

record() { printf '%s:%s: %s\n' "$1" "$2" "$3" >> "$RESULTS"; }

mask() { printf '%s***' "$(printf '%s' "$1" | cut -c1-3)"; }

normalise_hit() {
  case "$1" in
    email) printf '%s' "$2" ;;
    phone) printf '%s' "$2" | sed -E 's/^[^+]+//' ;;
    ip) printf '%s' "$2" | sed -E 's/^[^0-9]+//; s/[^0-9]+$//' ;;
    team) printf '%s' "$2" | sed -E 's/[^A-Z0-9]+$//; s/^.*[^A-Z0-9]//' ;;
    *) printf '%s' "$2" ;;
  esac
}

hit_ok() {
  local rule="$1" hit="$2" domain digits
  case "$rule" in
    email)
      domain="$(lower "${hit#*@}")"
      case "$domain" in
        example.com|example.org|example.net|*.example.com|*.example.org|*.example.net|users.noreply.github.com) return 0 ;;
        *.test|*.invalid|*.localhost|*.example) return 0 ;;
        *.png|*.jpg|*.jpeg|*.gif|*.webp|*.svg|*.heic|*.pdf) return 0 ;;
      esac
      ;;
    phone)
      digits="$(printf '%s' "$hit" | tr -cd '0-9')"
      [ "${#digits}" -ge 8 ] && [ "${#digits}" -le 15 ] || return 0
      case "$hit" in *[' .()-']*) ;; *) [ "${#digits}" -ge 10 ] || return 0 ;; esac
      ;;
  esac
  return 1
}

scan_rule() {
  local rule="$1" re="$2" f rest line text
  while IFS= read -r -d '' f && IFS= read -r rest; do
    line="${rest%%:*}"; text="${rest#*:}"
    text="$(normalise_hit "$rule" "$text")"
    [ -n "$text" ] || continue
    if hit_ok "$rule" "$text"; then continue; fi
    if allowed_by_list "$text" "$f" "$line"; then continue; fi
    record "$f" "$line" "$rule ($(mask "$text"))"
  done < <(cd "$SCAN_DIR" && xargs -0 grep -HnoIE --null -e "$re" -- < "$FILES" 2>/dev/null)
}

if [ -s "$FILES" ]; then
  scan_rule email '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'
  scan_rule path '(/home|/Users)/[A-Za-z0-9][A-Za-z0-9._-]*'
  scan_rule tsnet '[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.ts\.net'
  scan_rule ip '(^|[^0-9.])100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}([^0-9]|$)'
  scan_rule phone '(^|[^A-Za-z0-9_.+/-])\+[1-9][0-9]{0,2}([ .()-]*[0-9]){7,12}'
  scan_rule team '(DEVELOPMENT_TEAM|TeamID|teamID|teamId|TEAM_ID)[A-Za-z_]*["'"'"' ]*[=:][ "'"'"']*[A-Z0-9]{10}([^A-Za-z0-9]|$)'
  scan_rule key '-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----'
fi

DENYLIST="$TMP/denylist"
: > "$DENYLIST"
add_denylist_lines() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    printf '%s\n' "$line" >> "$DENYLIST"
  done
}
denylist_file="${PINGU_LEAK_DENYLIST:-}"
if [ -z "$denylist_file" ]; then
  data_dir="${PINGU_DATA_DIR:-${PINGU_CREW_DIR:-$HOME/.pingu}}"
  [ -f "$data_dir/leak-denylist.txt" ] && denylist_file="$data_dir/leak-denylist.txt"
fi
if [ -n "$denylist_file" ]; then
  [ -f "$denylist_file" ] || { echo "leak-guard: denylist file not found: $denylist_file" >&2; exit 2; }
  add_denylist_lines < "$denylist_file"
fi
if [ -n "${LEAK_DENYLIST:-}" ]; then
  add_denylist_lines <<< "$LEAK_DENYLIST"
fi

if [ -s "$DENYLIST" ]; then
  grep -E -i -f "$DENYLIST" /dev/null 2>/dev/null
  if [ "$?" -eq 2 ]; then echo "leak-guard: the private denylist has a pattern grep cannot read (not printed); fix it" >&2; exit 2; fi
  if [ -s "$FILES" ]; then
    while IFS= read -r -d '' f && IFS= read -r rest; do
      line="${rest%%:*}"; text="${rest#*:}"
      if allowed_by_list "$text" "$f" "$line"; then continue; fi
      record "$f" "$line" "denylist"
    done < <(cd "$SCAN_DIR" && xargs -0 grep -HnoiIE --null -f "$DENYLIST" -- < "$FILES" 2>/dev/null)
  fi
elif [ "$mode" = all ]; then
  echo "leak-guard: note: no private denylist configured (PINGU_LEAK_DENYLIST, DATA/leak-denylist.txt or LEAK_DENYLIST)" >&2
fi

if [ -s "$RESULTS" ]; then
  sort -t: -k1,1 -k2,2n -u "$RESULTS"
  echo "leak-guard: $(sort -u "$RESULTS" | wc -l | tr -d ' ') finding(s). Remove the data or, for a deliberate fake, add the exact string to tools/leak-allowlist.txt." >&2
  exit 1
fi
exit 0
