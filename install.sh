#!/bin/bash
set -euo pipefail

REPO="MSreeGaneshNaik/convmog"
BRANCH="${CONVMOG_BRANCH:-main}"
APP="/Applications/Convmog.app"

if [ -t 1 ]; then
  B=$'\033[1m'; D=$'\033[2m'; O=$'\033[38;5;208m'; G=$'\033[38;5;77m'; R=$'\033[38;5;203m'; N=$'\033[0m'; CLR=$'\033[K'
else
  B=""; D=""; O=""; G=""; R=""; N=""; CLR=""
fi
STEP=0
TOTAL=9
step() { STEP=$((STEP + 1)); printf '\n%s[%s/%s]%s %s%s%s\n' "$O" "$STEP" "$TOTAL" "$N" "$B" "$*" "$N"; }
why()  { printf '      %s%s%s\n' "$D" "$*" "$N"; }
ok()   { printf '      %s✓%s %s\n' "$G" "$N" "$*"; }
die()  { printf '\n%s✗ %s%s\n\n' "$R" "$*" "$N" >&2; exit 1; }
rep()  { local s="" n="$2"; while [ "$n" -gt 0 ]; do s="${s}${1}"; n=$((n - 1)); done; printf '%s' "$s"; }

bar() {
  local expect="$1"; shift
  if [ ! -t 1 ]; then "$@"; return; fi
  local log pid start=$SECONDS i=0 t fill
  local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  log="$TMP/step.log"
  "$@" >"$log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    t=$((SECONDS - start))
    fill=$((t * 24 / expect)); [ "$fill" -gt 23 ] && fill=23
    printf '\r      %s%s %s%s%s%s %s%ss%s%s' "$O" "${frames[$((i % 10))]}" "$(rep ▰ "$fill")" "$D" "$(rep ▱ $((24 - fill)))" "$N" "$D" "$t" "$N" "$CLR"
    i=$((i + 1)); sleep 0.1
  done
  t=$((SECONDS - start))
  if wait "$pid"; then
    printf '\r      %s✓ %s%s %sdone in %ss%s%s\n' "$G" "$(rep ▰ 24)" "$N" "$D" "$t" "$N" "$CLR"
  else
    printf '\r%s' "$CLR"; cat "$log" >&2; return 1
  fi
}

banner() {
  printf '\n'
  printf '    %s██▄▄ ██▄▄  ▄▄██ ▄▄██%s\n' "$O" "$N"
  printf '    %s████▄████▄▄████▄████%s\n' "$O" "$N"
  printf '    %s████████████████████%s    %sC O N V M O G%s\n' "$O" "$N" "$B" "$N"
  printf '    %s▀████▀████████▀████▀%s\n' "$O" "$N"
  printf '    %s ▀▀██ ▀▀████▀▀ ██▀▀ %s\n' "$O" "$N"
  printf '    %s ▄▄██ ▄▄████▄▄ ██▄▄ %s    %sHold ⇧ while dragging any file%s\n' "$O" "$N" "$N" "$N"
  printf '    %s▄████▄████████▄████▄%s    %sConverted beside the original,%s\n' "$O" "$N" "$D" "$N"
  printf '    %s████████████████████%s    %smade on your Mac, never uploaded.%s\n' "$O" "$N" "$D" "$N"
  printf '    %s████▀████▀▀████▀████%s\n' "$O" "$N"
  printf '    %s██▀▀ ██▀▀  ▀▀██ ▀▀██%s\n' "$O" "$N"
  printf '\n'
}
card() {
  local LC_ALL=en_US.UTF-8 title="$1" line blank
  shift
  blank="    ${D}│$(rep ' ' 46)│${N}"
  printf '\n    %s╭%s╮%s\n%s\n' "$D" "$(rep ─ 46)" "$N" "$blank"
  printf '    %s│%s  %s✓%s %s%s%s%s%s│%s\n%s\n' "$D" "$N" "$G" "$N" "$B" "$title" "$N" "$(rep ' ' $((42 - ${#title})))" "$D" "$N" "$blank"
  for line in "$@"; do printf '    %s│%s  %s%s%s│%s\n' "$D" "$N" "$line" "$(rep ' ' $((44 - ${#line})))" "$D" "$N"; done
  printf '%s\n    %s╰%s╯%s\n\n' "$blank" "$D" "$(rep ─ 46)" "$N"
}

main() {
  banner

  step "Checking this Mac"
  [ "$(uname -s)" = "Darwin" ] || die "Convmog is a Mac app — run this on macOS."
  version="$(SYSTEM_VERSION_COMPAT=0 sw_vers -productVersion)"
  [ "${version%%.*}" -ge 13 ] || die "Convmog needs macOS 13 Ventura or later (this Mac has ${version})."
  [ -w /Applications ] || die "This account can't add apps to /Applications. Run this from an admin account."
  ok "macOS ${version} on $(uname -m). Convmog needs macOS 13 or later."

  step "Looking for the latest version on GitHub"
  why "So a Mac that already has Convmog only rebuilds when something changed."
  latest="$(curl -fsSL --connect-timeout 5 --max-time 15 "https://github.com/${REPO}.git/info/refs?service=git-upload-pack" 2>/dev/null \
    | grep -ao "[0-9a-f]\{40\} refs/heads/${BRANCH}\$" | cut -d' ' -f1 || true)"
  [[ "$latest" =~ ^[0-9a-f]{40}$ ]] || latest=""
  installed="$(plutil -extract ConvmogCommit raw -o - "${APP}/Contents/Info.plist" 2>/dev/null || true)"
  have="$(plutil -extract CFBundleShortVersionString raw -o - "${APP}/Contents/Info.plist" 2>/dev/null || true)"
  newest=""
  [ -n "$latest" ] && newest="$(curl -fsSL --max-time 10 "https://raw.githubusercontent.com/${REPO}/${latest}/Resources/Info.plist" 2>/dev/null \
    | grep -A1 CFBundleShortVersionString | sed -n 's:.*<string>\(.*\)</string>.*:\1:p' || true)"
  newest="${newest:-${latest:0:7}}"
  had_app=0
  [ -d "$APP" ] && had_app=1

  if [ -z "$latest" ]; then
    why "GitHub didn't answer (offline or busy), so this does a full install of the newest code."
  elif [ "$had_app" = 0 ]; then
    ok "The latest is Convmog ${newest}. It isn't installed yet, so it will be downloaded and built."
  elif [ "$installed" = "$latest" ] && [ "${CONVMOG_FORCE:-0}" != "1" ]; then
    ok "You already have Convmog ${have}, the latest."
    if ! pgrep -x Convmog >/dev/null; then
      why "It wasn't running, so it's opening now."
      open "$APP"
    fi
    card "Convmog ${have} is up to date" "Nothing to download or rebuild."
    exit 0
  elif [ "$installed" = "$latest" ]; then
    ok "You already have Convmog ${have}, but CONVMOG_FORCE=1 asks for a rebuild anyway."
  elif [ "$have" = "$newest" ]; then
    ok "You have Convmog ${have}, and a newer build of it is on GitHub, so it will be updated."
  else
    ok "You have ${have:+Convmog }${have:-an older Convmog}, the latest is ${newest}, so it will be updated."
  fi

  step "Checking for Apple's Swift compiler"
  why "Convmog is built from its source on your Mac, so no prebuilt app is downloaded."
  if ! xcrun --find swiftc >/dev/null 2>&1; then
    why "It needs Apple's free Command Line Tools, which aren't installed. Opening Apple's installer…"
    xcode-select --install >/dev/null 2>&1 || true
    die "Finish the install in the window that just opened, then paste the same command again."
  fi
  swift_version="$(xcrun swiftc --version 2>&1 | grep -o 'Apple Swift version [0-9.]*' | head -1 || true)"
  [ -n "$swift_version" ] || swift_version="Apple Swift"
  ok "Found ${swift_version}"

  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  tag=""
  [ -n "$latest" ] && tag=" of Convmog ${newest}"

  step "Downloading the source${tag}"
  why "From github.com/${REPO}, into a temporary folder that is deleted when this finishes."
  url="https://codeload.github.com/${REPO}/tar.gz/${latest:-refs/heads/${BRANCH}}"
  bar 3 bash -c 'set -o pipefail; curl -fsSL "$1" | tar -xz -C "$2"' _ "$url" "$TMP" \
    || die "Couldn't download from GitHub. Check your connection and try again."

  cd "$TMP"/convmog-*
  CONVMOG_STEP="$STEP" CONVMOG_TOTAL="$TOTAL" CONVMOG_COMMIT="$latest" ./build.sh --install

  now="$(plutil -extract CFBundleShortVersionString raw -o - "${APP}/Contents/Info.plist" 2>/dev/null || true)"
  if [ "$had_app" = 1 ]; then
    card "Convmog ${now} is updated" "Your settings and login item are kept." "Run this line again any time to update."
  else
    card "Convmog ${now} is ready" "Drag any file, hold ⇧, drop on a format." "Menu bar petal mark → Open at Login" \
      "keeps it running. Run this line again" "any time to update."
  fi
}

main "$@"
