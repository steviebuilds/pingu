#!/usr/bin/env bash
# Tests tools/leak-guard.sh and the pre-commit hook in throwaway git repositories. Every "bad" string is assembled at run time
# from fake parts, so this file itself holds nothing the guard would flag. Touches only a temp dir.
# Usage: scripts/test-leak-guard.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$(cd "$HERE/.." && pwd -P)"
GUARD="$ENGINE/tools/leak-guard.sh"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; fails=$((fails + 1)); }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi; }
contains() { if printf '%s\n' "$2" | grep -qF -- "$3"; then pass "$1"; else fail "$1 (missing: $3)" "$2"; fi; }
lacks() { if printf '%s\n' "$2" | grep -qF -- "$3"; then fail "$1 (found: $3)" "$2"; else pass "$1"; fi; }

at='@'; slash='/'; plus='+'
BAD_EMAIL="bobby.tables${at}realcorp.org"
BAD_PATH="${slash}ho""me/bobby/work"
BAD_MAC_PATH="${slash}Us""ers/bobby/work"
BAD_TS="pingu-box.tail1234.ts"".net"
BAD_IP="100.""64.0.7"
BAD_PHONE="${plus}44 7700 900123"
BAD_PHONE_E164="${plus}14155550123"
BAD_TEAM="DEVELOPMENT_""TEAM = QWERT12345;"
BAD_KEY="-----BEGIN ""PRIVATE KEY-----"
BAD_DENY="zzcustomer""zz"

repo() {
  local d="$ROOT/$1"
  mkdir -p "$d/tools"
  git -C "$d" init -q -b main
  git -C "$d" config user.email "alex${at}example.com"
  git -C "$d" config user.name Alex
  git -C "$d" config commit.gpgsign false
  printf "tools/\n" >> "$d/.git/info/exclude"
  cp "$ENGINE/tools/leak-guard.sh" "$d/tools/"
  printf '# empty\n' > "$d/tools/leak-allowlist.txt"
  printf '%s\n' "$d"
}
guard() { (cd "$1" && shift && env -u PINGU_LEAK_DENYLIST -u LEAK_DENYLIST PINGU_DATA_DIR="$ROOT/no-data" "$@" 2>&1); }
run_all() { local d="$1"; shift; guard "$d" env "$@" tools/leak-guard.sh --all; }

echo "== clean tree =="
R="$(repo clean)"; cp "$ENGINE/tools/leak-allowlist.txt" "$R/tools/leak-allowlist.txt"
printf 'Mail alex%sexample.com or alex%sexample.org, noreply 1234+alex%susers.noreply.github.com\n' "$at" "$at" "$at" > "$R/ok.md"
printf 'clone git%sgithub.com:example/pingu.git into %s/alex/pingu and %s/alex/x\n' "$at" "${slash}ho""me" "${slash}Us""ers" > "$R/paths.md"
printf 'icon%s2x.png then a+b%sx.example and Date.now() %s86400000 and 100.63.0.1 and v1.2.3+45\n' "$at" "$at" "$plus" > "$R/misc.md"
printf 'DEVELOPMENT_TEAM = $(TEAM)\nPINGU_APNS_TEAM_ID=\n' > "$R/xcconfig.md"
git -C "$R" add -A && git -C "$R" commit -qm init
out=$(run_all "$R"); code=$?
same "example data passes with exit 0" "0" "$code"
lacks "a clean run prints no findings" "$out" "leak-guard: 1"

echo "== each rule =="
R="$(repo rules)"
printf 'contact %s now\n' "$BAD_EMAIL" > "$R/email.md"
printf 'cd %s\n' "$BAD_PATH" > "$R/path.md"
printf 'cd %s\n' "$BAD_MAC_PATH" > "$R/macpath.md"
printf 'host %s\n' "$BAD_TS" > "$R/ts.md"
printf 'node %s up\n' "$BAD_IP" > "$R/ip.md"
printf 'call %s today\n' "$BAD_PHONE" > "$R/phone.md"
printf 'call %s today\n' "$BAD_PHONE_E164" > "$R/phone2.md"
printf 'x\n%s\n' "$BAD_TEAM" > "$R/team.xcconfig"
printf 'x\n%s\nabc\n' "$BAD_KEY" > "$R/key.pem"
git -C "$R" add -A && git -C "$R" commit -qm init
out=$(run_all "$R"); code=$?
same "findings exit 1" "1" "$code"
contains "email" "$out" "email.md:1: email (bob***)"
contains "unix path" "$out" "path.md:1: path (${slash}ho***)"
contains "mac path" "$out" "macpath.md:1: path (${slash}Us***)"
contains "tailscale name" "$out" "ts.md:1: tsnet (pin***)"
contains "tailscale ip" "$out" "ip.md:1: ip (100***)"
contains "phone with spaces" "$out" "phone.md:1: phone (${plus}44***)"
contains "phone in E.164" "$out" "phone2.md:1: phone (${plus}14***)"
contains "team id" "$out" "team.xcconfig:2: team (QWE***)"
contains "private key" "$out" "key.pem:2: key (---***)"
lacks "the matched text is masked" "$out" "realcorp"
lacks "the whole key line is not printed" "$out" "PRIVATE KEY"
contains "the count is reported" "$out" "9 finding(s)"

echo "== allowlist =="
printf '%s\n' "# fakes" "$BAD_EMAIL" "docs/*.md :: ${BAD_PATH}" > "$ROOT/allow.txt"
R="$(repo allow)"; mkdir -p "$R/docs"
printf 'contact %s now\n' "$BAD_EMAIL" > "$R/email.md"
printf 'cd %s\n' "$BAD_PATH" > "$R/docs/path.md"
printf 'cd %s\n' "$BAD_PATH" > "$R/other.md"
git -C "$R" add -A && git -C "$R" commit -qm init
out=$(run_all "$R" PINGU_LEAK_ALLOWLIST="$ROOT/allow.txt")
lacks "an allowed literal passes" "$out" "email.md"
lacks "a scoped literal passes in its scope" "$out" "docs/path.md"
contains "a scoped literal still fails elsewhere" "$out" "other.md:1: path"

echo "== binary files and staged mode =="
R="$(repo staged)"; printf "base\n" > "$R/base.md"
git -C "$R" add -A && git -C "$R" commit -qm init
printf 'x\0%s\n' "$BAD_EMAIL" > "$R/blob.bin"
printf 'fake image\n' > "$R/shot.PNG"
printf 'fine\n' > "$R/fine.md"
git -C "$R" add -A
out=$(guard "$R" tools/leak-guard.sh --staged); code=$?
same "a binary file is skipped" "0" "$code"
contains "a staged image is listed for a check by eye" "$out" "check it by eye for personal data: shot.PNG"
printf 'mail %s\n' "$BAD_EMAIL" > "$R/fine.md"
git -C "$R" add fine.md
printf 'clean again\n' > "$R/fine.md"
out=$(guard "$R" tools/leak-guard.sh --staged); code=$?
same "staged mode reads the index, not the working tree (bad staged, clean on disk)" "1" "$code"
contains "and names the file" "$out" "fine.md:1: email"
printf 'clean\n' > "$R/fine.md"; git -C "$R" add fine.md
printf 'mail %s\n' "$BAD_EMAIL" > "$R/fine.md"
out=$(guard "$R" tools/leak-guard.sh --staged); code=$?
same "clean staged, bad on disk passes" "0" "$code"

echo "== paths mode =="
R="$(repo paths)"
mkdir -p "$R/sub/node_modules"
printf 'mail %s\n' "$BAD_EMAIL" > "$R/sub/a.md"
printf 'mail %s\n' "$BAD_EMAIL" > "$R/sub/node_modules/b.md"
out=$(guard "$R" tools/leak-guard.sh sub)
contains "a folder is searched" "$out" "sub/a.md:1: email"
lacks "node_modules is pruned" "$out" "node_modules"
out=$(guard "$R" tools/leak-guard.sh nope.md); code=$?
same "a missing path is a usage error" "2" "$code"
out=$(guard "$R" tools/leak-guard.sh); code=$?
same "no arguments is a usage error" "2" "$code"

echo "== private denylist =="
R="$(repo deny)"
printf 'We sold to %s Ltd\n' "$BAD_DENY" | tr '[:lower:]' '[:upper:]' > "$R/notes.md"
printf 'nothing here\n' > "$R/fine.md"
git -C "$R" add -A && git -C "$R" commit -qm init
printf '# list\n%s\n' "${BAD_DENY%zz}[a-z]*" > "$ROOT/deny.txt"
out=$(run_all "$R" PINGU_LEAK_DENYLIST="$ROOT/deny.txt"); code=$?
same "a denylist hit fails, case-insensitively" "1" "$code"
contains "it prints only the rule name" "$out" "notes.md:1: denylist"
lacks "the pattern is never printed" "$out" "zzcustomer"
lacks "the matched text is never printed" "$out" "ZZCUSTOMER"
out=$(run_all "$R" LEAK_DENYLIST="$(printf '# secret list\n%s\n' "$BAD_DENY")"); code=$?
same "LEAK_DENYLIST content works (CI secret)" "1" "$code"
mkdir -p "$ROOT/data1"; printf '%s\n' "$BAD_DENY" > "$ROOT/data1/leak-denylist.txt"
out=$(cd "$R" && env -u PINGU_LEAK_DENYLIST -u LEAK_DENYLIST PINGU_DATA_DIR="$ROOT/data1" tools/leak-guard.sh --all 2>&1); code=$?
same "DATA/leak-denylist.txt is found through PINGU_DATA_DIR" "1" "$code"
out=$(run_all "$R"); code=$?
same "no denylist: the run passes" "0" "$code"
contains "and says there is none" "$out" "no private denylist configured"
printf '%s\n' '(unclosed' > "$ROOT/bad-deny.txt"
out=$(run_all "$R" PINGU_LEAK_DENYLIST="$ROOT/bad-deny.txt"); code=$?
same "an unreadable pattern is an error (exit 2)" "2" "$code"
lacks "and is not printed" "$out" "unclosed"
printf '%s\n' "x" "$BAD_DENY" > "$ROOT/deny2.txt"
printf 'LICENSE copyright %s Ltd\n' "$BAD_DENY" > "$R/LICENSE"
printf 'LICENSE :: LICENSE copyright %s Ltd\n' "$BAD_DENY" > "$ROOT/allow2.txt"
git -C "$R" add -A && git -C "$R" commit -qm more
out=$(run_all "$R" PINGU_LEAK_DENYLIST="$ROOT/deny2.txt" PINGU_LEAK_ALLOWLIST="$ROOT/allow2.txt")
lacks "an allowlisted line is exempt from the denylist" "$out" "LICENSE:"
contains "other lines still fail" "$out" "notes.md:1: denylist"

echo "== pre-commit hook =="
R="$(repo hook)"
mkdir -p "$R/.githooks"
cp "$ENGINE/.githooks/pre-commit" "$R/.githooks/pre-commit"
git -C "$R" config core.hooksPath .githooks
printf 'hello\n' > "$R/fine.md"
git -C "$R" add -A
out=$(cd "$R" && env -u PINGU_LEAK_DENYLIST PINGU_DATA_DIR="$ROOT/no-data" git commit -qm ok 2>&1); code=$?
same "a clean commit goes through" "0" "$code"
printf 'mail %s\n' "$BAD_EMAIL" > "$R/leak.md"
git -C "$R" add leak.md
out=$(cd "$R" && env -u PINGU_LEAK_DENYLIST PINGU_DATA_DIR="$ROOT/no-data" git commit -qm bad 2>&1); code=$?
same "a commit with a leak is stopped" "1" "$code"
contains "the hook names the finding" "$out" "leak.md:1: email"
contains "and the guard" "$out" "the leak guard stopped this commit"

echo
if [ "$fails" -eq 0 ]; then echo "all leak-guard tests passed"; else echo "$fails leak-guard test(s) failed"; exit 1; fi
