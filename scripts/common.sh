#!/usr/bin/env bash
# 由派工脚本加载。主路由提供范围和验收命令，子 agent 只交付工作区差异。
die() { echo "KICK_ERROR $2" >&2; exit "$1"; }
positive() { [[ "$1" =~ ^[1-9][0-9]*$ ]] || die 2 "需要正整数: $1"; }

absolute() {
  local path="$1"
  if command -v cygpath >/dev/null; then path="$(cygpath -au -- "$path")" || return 1; fi
  realpath -m -- "$path"
}

# 不接受落在工作区内的日志目录或结果文件，包括经过符号链接的路径。
external() {
  local path work
  path="$(absolute "$1")" || return 1
  work="$(absolute "$WORK")" || return 1
  case "${path,,}/" in "${work,,}/"*) return 1 ;; esac
  printf '%s\n' "$path"
}

choose_model() {
  local value="$1" lookup="$2"
  if [ -z "$value" ] && declare -F "$lookup" >/dev/null; then
    value="$("$lookup")" || return 1
    [[ "$value" =~ [^[:space:]] && "$value" != *$'\n'* ]] || return 1
  fi
  printf '%s' "$value"
}

idle_git() {
  local marker
  for marker in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD REBASE_HEAD BISECT_LOG rebase-merge rebase-apply sequencer index.lock; do
    [ ! -e "$gitdir/$marker" ] || die 16 "存在未完成的 Git 操作: $marker"
  done
}

start_task() {
  WORK="$(cd "$1" && pwd -P)" || die 2 "进不去工作目录"
  PROMPT_FILE="$(absolute "$2")" && [ -s "$PROMPT_FILE" ] || die 2 "缺少派工单"
  local parent file scope common status
  parent="$(external "${LOOP_WORK_DIR:-${TMPDIR:-/tmp}}")" || die 2 "日志目录必须在工作区外"
  mkdir -p -- "$parent" && RUN="$(mktemp -d "$parent/multi-agent.XXXXXXXX")" || die 2 "建不了日志目录"
  echo "KICK_LOG=$RUN"
  if [ -n "${VERIFY_CMDS:-}" ]; then
    [ -n "${VERIFY_TASK:-}" ] || die 2 "使用 VERIFY_CMDS 时需同时指定 VERIFY_TASK"
    VERIFY_CMDS="$(external "$VERIFY_CMDS")" && [ -s "$VERIFY_CMDS" ] || die 2 "需要工作区外的验收命令文件"
    cp -- "$VERIFY_CMDS" "$RUN/commands.txt" || die 2 "无法保存验收命令"
    VERIFY_CMDS="$RUN/commands.txt"
  fi
  if [ -n "${VERIFY_TASK:-}" ]; then
    VERIFY_TASK="$(external "$VERIFY_TASK")" && [ -s "$VERIFY_TASK" ] || die 2 "需要工作区外的验证单"
    cp -- "$VERIFY_TASK" "$RUN/verify.md" || die 2 "无法保存验证单"
    VERIFY_TASK="$RUN/verify.md"
  fi
  scope="$(external "${IMPL_SCOPE_FILE:-}")" && [ -f "$scope" ] || die 2 "需要工作区外的 IMPL_SCOPE_FILE"
  cd "$WORK" || die 2 "进不去工作目录"
  [ -z "${GIT_INDEX_FILE:-}${GIT_DIR:-}${GIT_WORK_TREE:-}" ] || die 2 "不要覆盖 Git 工作目录或索引"
  gitdir="$(git rev-parse --absolute-git-dir)" && common="$(git rev-parse --git-common-dir)" || die 2 "找不到 Git 仓库"
  [[ -f .git && ! "$gitdir" -ef "$common" && -z "$(git rev-parse --show-prefix)" ]] || die 2 "请使用专用 linked worktree 根目录"
  idle_git
  task_lock="$gitdir/multi-agent.lock"
  mkdir -- "$task_lock" || die 16 "工作树正在派工或存在未释放的任务锁"
  trap 'rmdir -- "$task_lock"' EXIT
  trap 'exit 130' INT TERM HUP
  BASE="$(git rev-parse --verify HEAD)" && BRANCH="$(git symbolic-ref -q HEAD)" || die 2 "需要专用分支和基线提交"
  status="$(git status --porcelain --untracked-files=all --ignore-submodules=none)" && [ -z "$status" ] || die 2 "工作区已有改动"
  SCOPE=()
  while IFS= read -r file || [ -n "$file" ]; do
    file="${file%$'\r'}"
    case "/${file,,}/" in
      *//*|*/./*|*/../*|*/.git/*|*/local.env/*|*\\*|*:*|*\**|*\?*|*\[*|*$'\t'*) die 2 "范围必须是精确的仓库相对文件名: $file" ;;
    esac
    [ ! -d "$file" ] && [ ! -L "$file" ] && [ "$(realpath -m -- "$file")" = "$WORK/$file" ] || die 2 "范围不接受目录或链接: $file"
    SCOPE+=("$file")
  done < "$scope" || die 2 "读取范围失败"
  [ "${#SCOPE[@]}" -gt 0 ] || die 2 "文件清单为空"
  if [ -n "${LOOP_TEST_CMD:-}" ]; then
    [[ "$LOOP_TEST_CMD" =~ ^[[:space:]]*[^[:space:]#] ]] || die 2 "需要有效验收命令"
  fi
  [[ "${AUTO_COMMIT:=1}" =~ ^[01]$ ]] || die 2 "AUTO_COMMIT 只能为 0 或 1"
  if [[ "$AUTO_COMMIT" = 1 && -n "${LOOP_TEST_CMD:-}" ]]; then
    [[ "${IMPL_COMMIT_MSG:-}" =~ [^[:space:]] ]] || die 2 "主路由需指定 IMPL_COMMIT_MSG"
  fi
}

# 关闭重命名检测才能同时检查删除端和新增端。用 NUL 分隔，文件名按字面值比对。
check_changes() {
  local name allowed
  idle_git
  [ "$(git rev-parse HEAD)" = "$BASE" ] && [ "$(git symbolic-ref -q HEAD)" = "$BRANCH" ] &&
    git diff --quiet --cached "$BASE" -- || die 16 "分支、基线或暂存区已变化"
  git diff --name-only -z --no-renames --ignore-submodules=none "$BASE" -- > "$RUN/files" &&
    git ls-files --others --exclude-standard -z >> "$RUN/files" || die 16 "不能读取差异"
  CHANGED=()
  while IFS= read -r -d '' name; do
    for allowed in "${SCOPE[@]}"; do
      if [[ "$name" = "$allowed" && ! -d "$name" && ! -L "$name" ]]; then
        CHANGED+=("$name")
        continue 2
      fi
    done
    die 16 "出现范围外改动或特殊路径: $name"
  done < "$RUN/files"
}

require_ready() {
  local last
  [ -f "$1" ] && [ ! -L "$1" ] || die 15 "缺少本轮回执"
  last="$(awk '{sub(/\r$/, "")} NF {s=$0} END {print s}' "$1" | tr -d '\r' | sed 's/^[[:space:]`*]*//;s/[[:space:]`*]*$//')" || die 15 "读取回执失败"
  case "${last,,}" in
    ready) ;;
    blocked) echo "KICK_BLOCKED 回执=$1"; exit 15 ;;
    *) die 15 "回执末行必须为 ready 才能验收: $1" ;;
  esac
}

# 在独立索引里冻结候选提交。测试、验收或钩子拒绝时不动用户的暂存区。
snapshot() {
  check_changes
  [ "${#CHANGED[@]}" -gt 0 ] || die 10 "没有改动"
  INDEX="$RUN/index-$round"
  GIT_INDEX_FILE="$INDEX" git read-tree "$BASE" &&
    GIT_INDEX_FILE="$INDEX" git --literal-pathspecs add -- "${CHANGED[@]}" &&
    TREE="$(GIT_INDEX_FILE="$INDEX" git write-tree)" || die 11 "无法生成候选提交"
  git diff --check "$BASE" "$TREE" -- || die 16 "候选差异检查失败"
  git diff --stat "$BASE" "$TREE" --
}

still_current() {
  check_changes
  local extra
  GIT_INDEX_FILE="$INDEX" git diff --quiet --ignore-submodules=none -- &&
    extra="$(GIT_INDEX_FILE="$INDEX" git ls-files --others --exclude-standard)" && [ -z "$extra" ] &&
    [ "$(GIT_INDEX_FILE="$INDEX" git write-tree)" = "$TREE" ] || die 16 "验收内容发生变化，保留现场"
}

run_checks() {
  local phase cmd rc
  FEEDBACK="$RUN/feedback-$round.txt"
  for phase in build test; do
    if [ "$phase" = build ]; then cmd="${LOOP_BUILD_CMD:-}"; else cmd="$LOOP_TEST_CMD"; fi
    [ -n "$cmd" ] || continue
    rc=0
    timeout "$TIMEOUT" bash -e -o pipefail -c "$cmd" < /dev/null > "$RUN/$phase-$round.log" 2>&1 || rc=$?
    still_current
    [ "$rc" -ne 124 ] || die 124 "$phase 超时"
    if [ "$rc" -ne 0 ]; then
      { echo "$phase 退出码 $rc"; tail -120 "$RUN/$phase-$round.log"; } > "$FEEDBACK" || die 2 "无法写入反馈"
      return 1
    fi
  done
  return 0
}

# 提交时仍让 Git 调用原有钩子。在 commit-msg 结束时再比对一次树，
# 防止格式化钩子把未经测试的内容加进提交。只为本条命令追加检查。
guarded_commit() {
  local original hook
  original="$(git rev-parse --path-format=absolute --git-path hooks)" || return 1
  mkdir "$RUN/hooks" || return 1
  for hook in "$original"/* "$original/commit-msg"; do
    [[ "$hook" = *.sample || -e "$RUN/hooks/${hook##*/}" ]] && continue
    [[ -f "$hook" && -x "$hook" || "$hook" = "$original/commit-msg" ]] || continue
    hook="${hook##*/}"
    cat > "$RUN/hooks/$hook" <<'HOOK' || return 1
#!/usr/bin/env bash
set -eu
name="${0##*/}"
if [ -x "$ORIGINAL_HOOKS/$name" ]; then
  "$ORIGINAL_HOOKS/$name" "$@"
fi
if [ "$name" = commit-msg ]; then
  [ "$(git write-tree)" = "$EXPECTED_TREE" ] && [ "$(git rev-parse HEAD)" = "$EXPECTED_HEAD" ] &&
    git diff --quiet --ignore-submodules=none -- &&
    extra="$(git ls-files --others --exclude-standard)" && [ -z "$extra" ] ||
    { echo '提交钩子改变了候选内容或基线，请重新验收' >&2; exit 1; }
fi
HOOK
    # noexec 挂载上 chmod 可能成功，但 Git 会跳过不可执行的钩子。
    chmod +x "$RUN/hooks/$hook" && [ -x "$RUN/hooks/$hook" ] || return 1
  done
  GIT_INDEX_FILE="$INDEX" ORIGINAL_HOOKS="$original" EXPECTED_TREE="$TREE" EXPECTED_HEAD="$BASE" \
    git -c core.hooksPath="$RUN/hooks" commit ${IMPL_AUTHOR:+--author="$IMPL_AUTHOR"} -m "$IMPL_COMMIT_MSG"
}

accept_task() {
  local fp new
  if [ -n "${VERIFY_TASK:-}" ]; then
    fp="$(bash "$HERE/fingerprint.sh" "$WORK")" || die 16 "读取指纹失败"
    VERIFY_CMDS="${VERIFY_CMDS:-}" VERIFY_SHA="$BASE" VERIFY_TRACKED="$(sed -n 's/^tracked=//p' <<< "$fp")" \
      VERIFY_UNTRACKED="$(sed -n 's/^untracked=//p' <<< "$fp")" \
      bash "$HERE/kick-verify.sh" "$WORK" "$VERIFY_TASK" "$RUN/evidence" || exit "$?"
  fi
  still_current
  if [ "$AUTO_COMMIT" = 0 ]; then echo "KICK_READY 轮数=$round 未提交"; return 0; fi
  guarded_commit ||
    die 11 "提交失败，请检查钩子与日志"
  new="$(git rev-parse HEAD)" || die 11 "请核对提交状态"
  # 仅在真实索引仍指向原基线时，同步本次提交的路径。不覆盖工作区文件。
  [ "$(git rev-parse HEAD^)" = "$BASE" ] && [ "$(git rev-parse 'HEAD^{tree}')" = "$TREE" ] &&
    [ "$(git symbolic-ref -q HEAD)" = "$BRANCH" ] && git diff --quiet --cached "$BASE" -- &&
    git --literal-pathspecs restore --staged --source="$new" -- "${CHANGED[@]}" ||
    die 11 "已经提交 $new，提交或索引有变化，请人工核对，勿重复提交"
  echo "KICK_DONE 轮数=$round 提交=$new"
}
