#!/usr/bin/env bash
# 取り消しPRを作る（自動マージはしない。マージはオーナーだけ）
#   使い方: make_rollback.sh <対象コミット> <auto|manual>
#   auto  : 本番チェック失敗（公開直後）から呼ぶ。対象が main の先頭のときだけ作る（後から別の公開があれば作らない）
#   manual: Actions 画面から呼ぶ。main の履歴上の公開コミットなら、古いものでも作る
# 安全のための確認：
#   ・対象は main の「公開の単位」（first-parent の履歴）にあるコミットだけ。PRの途中のコミットは対象にしない
#   ・マージコミットは -m 1 で、そのPRの変更だけを取り消す
#   ・auto では、取り消し後のファイル内容が「対象の直前の main」と完全に一致することを確かめる（他の変更を巻き戻さない）
#   ・manual では、取り消しで変わるファイルが、対象で変わったファイルの範囲内であることを確かめる
#   ・同じ対象の取り消しブランチ・PRが既にあれば作らない（重複防止）。競合したら作らない
#   ・PRを作った直後に CI（site-checks.yml）を起動する（GITHUB_TOKEN の PR では自動で動かないため）
#   ・重複の判定は Actions（github-actions）が作ったPRだけを対象にする（第三者が似た題名のPRを作っても妨害されない）
# 終了コード: 0=PR作成 / 3=後に別の公開あり / 4=重複 / 5=競合 / 6=対象が不正 / 7=検証失敗
#             8=ワークフロー変更を含むため自動では作れない / 9=push 失敗（重複以外）
set -euo pipefail
IN="${1:?対象コミット}"; MODE="${2:?auto|manual}"
REMOTE="${ROLLBACK_REMOTE:-origin}"; BASE="${ROLLBACK_BASE:-main}"
say() { echo "$*"; [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$*" >> "$GITHUB_STEP_SUMMARY" || true; }
out() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "$1" >> "$GITHUB_OUTPUT" || true; }

git fetch -q "$REMOTE" "$BASE"
HEAD_MAIN=$(git rev-parse "$REMOTE/$BASE")
SHA=$(git rev-parse --verify -q "$IN^{commit}") || { say "対象コミット $IN が見つかりません"; out "result=invalid"; exit 6; }
SHORT=${SHA:0:7}
if ! git rev-list --first-parent "$HEAD_MAIN" | grep -x "$SHA" >/dev/null; then
  say "対象 $SHORT は main の公開履歴（first-parent）にありません。取り消しPRは作りません"; out "result=invalid"; exit 6
fi
if [ "$MODE" = auto ] && [ "$SHA" != "$HEAD_MAIN" ]; then
  say "対象 $SHORT の後に別の公開（main の先頭 ${HEAD_MAIN:0:7}）があるため、自動では取り消しPRを作りません。オーナーが判断してください"; out "result=newer"; exit 3
fi
BR="rollback/$SHORT"   # 名前を固定し、同時に2つ作られないようにする（2つ目の push は拒否される）
if git ls-remote --exit-code --heads "$REMOTE" "$BR" >/dev/null 2>&1; then
  say "対象 $SHORT の取り消しブランチ $BR が既にあります（重複のため作りません。作り直す場合はオーナーがブランチを削除してから実行）"; out "result=duplicate"; exit 4
fi
if [ -n "${GH_TOKEN:-}" ] && [ "$(gh pr list --state open --author app/github-actions --search "$SHORT in:title" --json number --jq length 2>/dev/null || echo 0)" != "0" ]; then
  say "対象 $SHORT の取り消しPRが既に開いています（重複のため作りません）"; out "result=duplicate"; exit 4
fi

NPAR=$(( $(git rev-list --parents -n 1 "$SHA" | wc -w) - 1 ))
git checkout -q -B "$BR" "$HEAD_MAIN"   # ローカルの作業ブランチ（残っていても main から作り直す。リモートには影響しない）
if [ "$NPAR" -gt 1 ]; then REV=(git revert --no-edit -m 1 "$SHA"); KIND="マージコミット（-m 1：そのPRの変更だけを取り消し）"; else REV=(git revert --no-edit "$SHA"); KIND="通常のコミット"; fi
if ! "${REV[@]}" >/dev/null 2>&1; then
  git revert --abort >/dev/null 2>&1 || true
  say "対象 $SHORT の取り消しで競合が起きたため、取り消しPRは作りません。オーナーが判断してください"; out "result=conflict"; exit 5
fi
TARGET_FILES=$(git diff --name-only "$SHA^1" "$SHA" | sort)
REVERT_FILES=$(git diff --name-only HEAD^ HEAD | sort)
if [ "$MODE" = auto ] && [ "$(git rev-parse 'HEAD^{tree}')" != "$(git rev-parse "$SHA^1^{tree}")" ]; then
  say "検証失敗：取り消し後の内容が、対象の直前の main と一致しません。取り消しPRは作りません"; out "result=verify_failed"; exit 7
fi
if [ -n "$(comm -13 <(echo "$TARGET_FILES") <(echo "$REVERT_FILES"))" ]; then
  say "検証失敗：取り消しで、対象が変更していないファイルまで変わります。取り消しPRは作りません"; out "result=verify_failed"; exit 7
fi
if echo "$REVERT_FILES" | grep -q '^\.github/workflows/'; then
  # Actions の権限（GITHUB_TOKEN）ではワークフローファイルの変更を push できないため、自動では作れない
  say "対象 $SHORT はワークフロー（.github/workflows）の変更を含むため、自動では取り消しPRを作れません。オーナーが手作業で取り消してください（例：ローカルで git revert $( [ "$NPAR" -gt 1 ] && echo '-m 1 ')$SHORT を作り、PRにする）"; out "result=workflow_change"; exit 8
fi
say "取り消し対象：$SHORT（$KIND）／ 取り消すファイル $(echo "$REVERT_FILES" | grep -c .)件"
out "result=ready"; out "branch=$BR"; out "sha=$SHA"
if [ "${ROLLBACK_DRY_RUN:-0}" = 1 ]; then say "（検証用の実行のため、push・PR作成はしません）"; exit 0; fi

if ! PUSH_ERR=$(git push -q "$REMOTE" "$BR" 2>&1); then   # 強制 push はしない。同時実行で先に作られていれば拒否される
  if git ls-remote --exit-code --heads "$REMOTE" "$BR" >/dev/null 2>&1; then
    say "取り消しブランチ $BR は別の実行が先に作成しました（重複のため作りません）"; out "result=duplicate"; exit 4
  fi
  say "取り消しブランチ $BR の push に失敗しました（重複ではありません）：$(printf '%s' "$PUSH_ERR" | tail -2 | tr '\n' ' ')"; out "result=push_failed"; exit 9
fi
if [ -n "${GH_TOKEN:-}" ] && [ "$(gh pr list --state all --author app/github-actions --head "$BR" --json number --jq length 2>/dev/null || echo 0)" != "0" ]; then
  say "取り消しブランチ $BR のPRが既にあります（重複のため作りません）"; out "result=duplicate"; exit 4
fi
REPO_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)}"
PRNUM=$(git log -1 --format=%s "$SHA" | sed -n 's/^Merge pull request #\([0-9]*\).*/\1/p')
BODY=$(printf '%s\n\n- 取り消し対象：%s（%s）%s\n- 取り消すファイル：\n%s\n\nこのPRは自動ではマージされません。\n1. PR画面の「Approve and run workflows」を押して CI（サイトの自動テスト）を実行してください（自動で作られたPRでは、この承認をしないと必須チェックが満たされません。先に自動起動した CI の結果は参考です）。\n2. マージの直前に、このPRを作った後に別の公開がないことを確認してください：%s/compare/%s...%s を開き、表示されるコミットが0件なら別の公開はありません。1件以上あれば、マージせずに内容を確認して判断してください。\n3. CI の合格を確認し、問題の原因がこの変更であればオーナーがマージしてください（マージすると本番が元に戻ります）。' \
  "${ROLLBACK_REASON:-取り消しPRです。}" "$SHA" "$KIND" "${PRNUM:+／元のPR #$PRNUM}" "$(echo "$REVERT_FILES" | sed 's/^/  - /')" "$REPO_URL" "${HEAD_MAIN:0:7}" "$BASE")
gh pr create --base "$BASE" --head "$BR" --title "【取り消し】$SHORT の変更を元に戻す${ROLLBACK_TITLE_SUFFIX:-}" --body "$BODY"
# GITHUB_TOKEN で作ったPRでは CI が自動で動かないため、手動実行の形で起動する（workflow_dispatch は必ず実行される）
gh workflow run site-checks.yml --ref "$BR" || say "CIの起動に失敗しました。PR画面の「Approve and run workflows」、または Actions の「サイトの自動テスト」→ Run workflow（ブランチ $BR）で実行してください"
exit 0
