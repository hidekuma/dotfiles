#!/usr/bin/env bash
# Claude Code 전역 훅: ~/.claude/settings.json(= dotfiles claude/settings.json) 을 PC 간 git 으로 맞춘다.
# Claude Code 가 /plugin·/model 때 이 파일에 직접 써서 커밋 안 된 변경이 쌓이고, pull 때 버려지던 문제를 막는다.
#
#   settings-sync.sh start  # SessionStart: 로컬 변경 커밋 → pull --rebase → push → 빠진 플러그인 백그라운드 설치
#   settings-sync.sh stop   # Stop: settings.json 이 바뀌었을 때만 커밋 → pull --rebase → push
#
# 원칙: settings.json 외 파일은 커밋하지 않는다. 충돌 나면 훅이 시작한 rebase 만 되돌리고 경고만 남긴다
# (파일에 충돌 표시가 남으면 Claude Code 가 설정을 못 읽는다). 사람이 진행 중인 git 작업이 있으면 아무것도 안 한다.
set -uo pipefail

MODE="${1:-stop}"
SETTINGS="$HOME/.claude/settings.json"
[ -L "$SETTINGS" ] || exit 0
SRC="$(cd "$(dirname "$(readlink "$SETTINGS")")" 2>/dev/null && pwd -P)/$(basename "$(readlink "$SETTINGS")")"
REPO="$(git -C "$(dirname "$SRC")" rev-parse --show-toplevel 2>/dev/null)" || exit 0
REL="${SRC#"$REPO"/}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
LOCK="${TMPDIR:-/tmp}/claude-settings-sync.lock"

export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=8"
g() { git -C "$REPO" "$@"; }

note() { # Claude Code 화면에 한 줄 경고
  if command -v jq >/dev/null 2>&1; then jq -cn --arg m "$1" '{systemMessage:$m}'; else printf '%s\n' "$1"; fi
  exit 0
}

op_in_progress() {
  local p path
  for p in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG sequencer; do
    path="$(g rev-parse --git-path "$p" 2>/dev/null)" || continue
    case "$path" in /*) ;; *) path="$REPO/$path" ;; esac
    [ -e "$path" ] && return 0
  done
  return 1
}

dirty() { [ -n "$(g status --porcelain -- "$REL" 2>/dev/null)" ]; }

# 비밀값처럼 보이는 env 가 있으면 커밋하지 않는다(토큰은 settings.json 에 두지 않는다).
has_secret() {
  command -v jq >/dev/null 2>&1 || return 1
  jq -e '(.env // {}) | keys[] | select(test("TOKEN|SECRET|PASSWORD|API_KEY|PRIVATE"; "i"))' "$SRC" >/dev/null 2>&1
}

# 설치 안 된 enabled 플러그인이 있으면 setup.sh --plugins 를 백그라운드로(세션 시작을 막지 않게).
restore_plugins() {
  command -v jq >/dev/null 2>&1 || return 0
  local installed="$HOME/.claude/plugins/installed_plugins.json" missing
  missing="$(jq -r '.enabledPlugins // {} | to_entries[] | select(.value) | .key' "$SRC" 2>/dev/null |
    while IFS= read -r p; do jq -e --arg p "$p" '.plugins[$p]' "$installed" >/dev/null 2>&1 || echo "$p"; done)"
  [ -z "$missing" ] && return 0
  [ -x "$SCRIPT_DIR/../setup.sh" ] || return 0
  if mkdir "$LOCK.plugins" 2>/dev/null; then
    ( "$SCRIPT_DIR/../setup.sh" --plugins >"${TMPDIR:-/tmp}/claude-settings-sync-plugins.log" 2>&1; rmdir "$LOCK.plugins" ) </dev/null >/dev/null 2>&1 &
  fi
  echo "플러그인 $(echo "$missing" | wc -l | tr -d ' ')개 설치 중(백그라운드) — 끝나면 Claude Code 재시작: $(echo "$missing" | tr '\n' ' ')"
}

[ "$MODE" = stop ] && ! dirty && [ -z "$(g rev-list '@{u}..HEAD' -- "$REL" 2>/dev/null)" ] && exit 0
op_in_progress && note "⚠️ dotfiles 에 진행 중인 git 작업이 있어 settings.json 동기화를 건너뜀 ($REPO)"
mkdir "$LOCK" 2>/dev/null || exit 0
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

if dirty; then
  has_secret && note "⚠️ settings.json env 에 비밀값처럼 보이는 키가 있어 자동 커밋 안 함 — 확인 필요 ($SRC)"
  g commit -q -m "claude: settings.json 동기화 ($(id -un)@$(hostname -s))" -- "$REL" >/dev/null 2>&1 ||
    note "⚠️ dotfiles settings.json 자동 커밋 실패 ($REPO)"
fi

g rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1 || exit 0
if ! g pull -q --rebase --autostash >/dev/null 2>&1; then
  op_in_progress && g rebase --abort >/dev/null 2>&1
  note "⚠️ dotfiles pull 충돌/실패 — 로컬 커밋은 남김. \`git -C $REPO pull --rebase\` 로 settings.json 수동 병합 필요"
fi
if [ -n "$(g rev-list '@{u}..HEAD' 2>/dev/null)" ]; then
  # 사람이 만든 미push 커밋(다른 파일)이 섞여 있으면 대신 push 하지 않는다.
  [ "$(g diff --name-only '@{u}..HEAD' 2>/dev/null)" = "$REL" ] ||
    note "ℹ️ dotfiles 에 settings.json 외 미push 커밋이 있어 자동 push 를 건너뜀 ($REPO)"
  g push -q >/dev/null 2>&1 || note "⚠️ dotfiles push 실패(네트워크/인증) — 로컬 커밋만 남음 ($REPO)"
fi

if [ "$MODE" = start ]; then
  msg="$(restore_plugins)"
  [ -n "$msg" ] && note "🔌 $msg"
fi
exit 0
