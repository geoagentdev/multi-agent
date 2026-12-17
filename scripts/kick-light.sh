#!/usr/bin/env bash
# kick-light.sh <专用 worktree> <提示词文件> [秒=1200]
# 轻量任务只有一轮。没有验收命令时只交接给主路由。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
. "$HERE/common.sh" || exit 2
[ -f "$ROOT/local.env" ] && . "$ROOT/local.env" || die 2 "请先配置 local.env"
declare -F light_run >/dev/null || die 2 "请定义 light_run"
LIMIT="${3:-1200}"
MAX="${LIGHT_DAILY_MAX:-8}"
TIMEOUT="${KICK_TIMEOUT:-3600}"
positive "$MAX"
positive "$LIMIT"
positive "$TIMEOUT"
LEDGER="$(absolute "${LIGHT_LEDGER:-$ROOT/light-ledger.tsv}")" || die 2 "账本路径无效"
PAUSE="$(absolute "${LIGHT_PAUSE_FILE:-$ROOT/light-paused-on}")" || die 2 "暂停标记路径无效"
if [[ -n "${LOOP_TEST_CMD:-}" && ! "$LOOP_TEST_CMD" =~ [^[:space:]] ]]; then die 2 "验收命令为空"; fi
start_task "${1:?缺少工作目录}" "${2:?缺少派工单}"
external "$LEDGER" >/dev/null && external "$PAUSE" >/dev/null || die 2 "账本和暂停标记应在工作区外"
[ "$(wc -c < "$PROMPT_FILE")" -le 12000 ] || die 2 "轻量提示词不能超过 12KB"
if [ "${LIGHT_USE_STRONG:-}" = 1 ]; then
  [ -n "${LIGHT_STRONG_MODEL:-}" ] || die 2 "请先指定 LIGHT_STRONG_MODEL"
  LIGHT_MODEL="$LIGHT_STRONG_MODEL"
fi
LIGHT_MODEL="$(choose_model "${LIGHT_MODEL:-}" light_latest_model)" || die 2 "型号查询失败，请检查配置"
export LIGHT_MODEL

# 同一账本串行调用，避免两个进程同时花掉最后一次额度。异常中断不强拆他人的锁。
mkdir -- "$LEDGER.lock" 2>/dev/null || die 14 "账本忙或不可写: $LEDGER.lock"
trap 'rmdir -- "$LEDGER.lock"; rmdir -- "$task_lock"' EXIT
TODAY="$(date +%F)"
if [ -f "$PAUSE" ] && [ "$(cat "$PAUSE")" = "$TODAY" ]; then
  echo "LIGHT_CAP 今天已暂停"; exit 14
fi
[ -f "$LEDGER" ] || printf '日期\t时间\t工作目录\t提示词\t退出码\t秒\t工具调用\t回答条数\t会话\n' > "$LEDGER" || die 2 "不能创建账本"
USED="$(awk -F'\t' -v d="$TODAY" '$1==d {n++} END {print n+0}' "$LEDGER")" || die 2 "不能读取账本"
if [ "$USED" -ge "$MAX" ]; then echo "LIGHT_CAP 今天已调用 $USED 次，上限 $MAX"; exit 14; fi

STREAM="$RUN/light.out"
ERR="$RUN/light.err"
RECEIPT="$RUN/light-receipt.txt"
START=$(date +%s)
echo "LIGHT_START 今天第 $((USED + 1))/$MAX 次 模型=${LIGHT_MODEL:-默认} 上限=${LIMIT}s"
timeout "$LIMIT" bash "$HERE/adapter.sh" light_run "$PROMPT_FILE" < /dev/null > "$STREAM" 2> "$ERR"
CODE=$?
SECS=$(( $(date +%s) - START ))
TOOLS=0
if declare -F light_tool_count >/dev/null; then TOOLS="$(light_tool_count "$STREAM" 2>/dev/null)" || TOOLS=0; fi
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t\t\n' "$TODAY" "$(date +%T)" "$WORK" "$(basename "$PROMPT_FILE")" \
  "$CODE" "$SECS" "${TOOLS:-0}" >> "$LEDGER" || die 2 "记账失败，请核对额度"
if grep -qiE "provider.auth_error|usage limit|rate limit|too many requests|quota exceeded|subscription does not have access|HTTP 429|status 429" "$ERR"; then
  echo "$TODAY" > "$PAUSE" || die 13 "无法写入暂停标记"
  echo "LIGHT_QUOTA 额度或权限报错，今天暂停"
  exit 13
fi
rmdir -- "$LEDGER.lock" || die 2 "释放账本锁失败"
trap 'rmdir -- "$task_lock"' EXIT
[ "$CODE" -eq 0 ] || die "$CODE" "轻量子 agent 异常结束，见 $ERR"
if declare -F light_receipt >/dev/null; then
  light_receipt "$STREAM" "$RECEIPT" || die 15 "提取回执失败"
else
  cp "$STREAM" "$RECEIPT" || die 15 "保存回执失败"
fi
require_ready "$RECEIPT"
if [ -n "${LOOP_TEST_CMD:-}" ]; then
  round=1
  snapshot
  run_checks || die 12 "轻量任务验收未通过，交主路由处理"
  accept_task || exit "$?"
else
  check_changes
  echo "LIGHT_HANDOFF 未配置验收命令，未验收、未提交"
fi
echo "LIGHT_DONE ${SECS}s 工具调用 ${TOOLS:-0} 次 回执 $RECEIPT"
