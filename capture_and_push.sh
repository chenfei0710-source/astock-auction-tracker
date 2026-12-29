#!/bin/bash
# 集合竞价捕获 + 推送脚本
# 用法: capture_and_push.sh [auction|close|watchdog]
# 由 launchd 在北京时间 9:25(auction)、9:30(watchdog)、15:15(close) 调用

MODE="${1:-auction}"
REPO="/Users/admin/.assistant/astock-auction"
LOG="$REPO/logs/push_${MODE}.log"
PYTHON="/usr/bin/python3"
# 显式 CST 时区，避免 NTP 未同步或系统时区漂移导致时间窗判断错位
export TZ=Asia/Shanghai

cd "$REPO" || exit 1

echo "[$(date '+%Y-%m-%d %H:%M:%S')] 开始 $MODE 捕获" >> "$LOG"

# ── rebase 自愈：检测到卡住的 rebase 自动清理 ─────────────────────────────────
# 2026-12-29 修复：12/25 watchdog push 失败后 pull --rebase 卡住，rebase-merge 目录
# 残留导致后续 4 个交易日所有 push 全部失败（fatal: already a rebase-merge directory）。
# 脚本之前只打印"需手动解决冲突"就 exit，不会自愈。
# 现在在脚本最前面检测，发现卡住的 rebase 立即 abort，保证本次运行不被阻塞。
if [ -d "$REPO/.git/rebase-merge" ] || [ -d "$REPO/.git/rebase-apply" ]; then
  echo "[$(date '+%H:%M:%S')] ⚠️ 检测到卡住的 rebase，自动 abort 清理" >> "$LOG"
  git rebase --abort 2>> "$LOG"
  # abort 后工作区可能有残留的 unstaged changes，强制 checkout 清理
  git checkout -- . 2>> "$LOG"
  echo "[$(date '+%H:%M:%S')] ✓ rebase 已清理，工作区已重置" >> "$LOG"
fi

# ── 时间窗口保护：集合竞价主路只在 9:25-9:29 窗口内有效 ─────────────────────
# 注意：date '+%H'/%M 在 macOS 上返回带前导零（如 "09"），bash 算术会当八进制报错。
# 用 $((10#...)) 强制十进制解析，避免前导零问题。
#
# 2026-10-20 修复：原逻辑 9:30 后直接 exit 0，但 Python 内的备路降级
# 循环需要等到 9:30+ 才能从东方财富拿到 09:30 首点。放宽到 9:35
# (575)，给 Python 备路循环留 5 分钟空间。
#
# 2026-10-28 修复：watchdog 模式不受 9:20-9:35 时间窗限制（语义就是 9:30 之后才触发，
# 时间窗判断由 Python 内部 watchdog_auction() 负责）
if [ "$MODE" = "auction" ]; then
  HOUR=$((10#$(date '+%H')))
  MINUTE=$((10#$(date '+%M')))
  TOTAL_MINUTES=$((HOUR * 60 + MINUTE))
  if [ "$TOTAL_MINUTES" -lt 560 ]; then
    echo "[$(date '+%H:%M:%S')] ⚠️ 早于 9:20，跳过集合竞价捕获" >> "$LOG"
    exit 0
  fi
  if [ "$TOTAL_MINUTES" -gt 575 ]; then
    echo "[$(date '+%H:%M:%S')] ⚠️ 已过 9:35，跳过集合竞价捕获" >> "$LOG"
    exit 0
  fi
fi

# ── 时间窗口保护：close 模式只在 14:50-15:30 窗口内有效 ───────────────────────
# 2026-11-04 修复：配合 close-capture.plist 的 RunAtLoad=true，避免 Mac 从睡眠
# 唤醒时（比如早上 10 点）误触发收盘抓取，把盘中行情当收盘价写入。
# 14:50 起跑给睡眠延迟留 25 分钟余地，15:30 截止避免污染下一交易日。
if [ "$MODE" = "close" ]; then
  HOUR=$((10#$(date '+%H')))
  MINUTE=$((10#$(date '+%M')))
  TOTAL_MINUTES=$((HOUR * 60 + MINUTE))
  if [ "$TOTAL_MINUTES" -lt 890 ]; then
    echo "[$(date '+%H:%M:%S')] ⚠️ 早于 14:50，跳过收盘捕获（RunAtLoad 误触发保护）" >> "$LOG"
    exit 0
  fi
  if [ "$TOTAL_MINUTES" -gt 930 ]; then
    echo "[$(date '+%H:%M:%S')] ⚠️ 已过 15:30，跳过收盘捕获" >> "$LOG"
    exit 0
  fi
fi

# ── 拉取最新远程数据 ──────────────────────────────────────────────────────────
# 2026-12-29 修复：原逻辑用 git stash（stash 所有文件），如果工作区有非数据文件
# 的修改（如 .github/workflows/），stash pop 在 pull 后会产生冲突，触发 rebase 卡住。
# 改为只 stash auction_history.json 和 docs/index.html 两个数据文件，避免污染。
# watchdog 模式跳过 stash/pull：watchdog 触发时本地数据文件可能正被写入，
# 直接 add+commit+push 更安全。
if [ "$MODE" != "watchdog" ]; then
  git stash push --quiet -- auction_history.json docs/index.html 2>> "$LOG"
  git pull auction main --rebase --quiet 2>> "$LOG"
  # pull 失败（可能 rebase 冲突）时先 abort，再 pop 恢复数据
  if [ $? -ne 0 ] && [ -d "$REPO/.git/rebase-merge" ]; then
    echo "[$(date '+%H:%M:%S')] ⚠️ pull --rebase 失败，abort 后恢复 stash" >> "$LOG"
    git rebase --abort 2>> "$LOG"
  fi
  git stash pop --quiet 2>> "$LOG"
fi

# ── 执行数据捕获 ─────────────────────────────────────────────────────────────
if [ "$MODE" = "auction" ]; then
  $PYTHON "$REPO/auction_tracker.py" --capture-auction >> "$LOG" 2>&1
  EXIT_CODE=$?
elif [ "$MODE" = "watchdog" ]; then
  $PYTHON "$REPO/auction_tracker.py" --watchdog >> "$LOG" 2>&1
  EXIT_CODE=$?
else
  $PYTHON "$REPO/auction_tracker.py" --capture-close >> "$LOG" 2>&1
  EXIT_CODE=$?
fi

echo "[$(date '+%H:%M:%S')] 脚本退出码: $EXIT_CODE" >> "$LOG"

# ── 终极兜底：不管上面成功失败，确保今天有有效竞价数据 ───────────────────────
# capture_auction/watchdog/close 内部 main() 已经会调 ensure，但 shell 层再调一次
# 作为最终防线（尤其防 GA 写入的脏数据被 watchdog 误判为"已有"的情况）
$PYTHON "$REPO/auction_tracker.py" --ensure >> "$LOG" 2>&1
echo "[$(date '+%H:%M:%S')] ensure 校验完成" >> "$LOG"

# watchdog 模式特殊处理：如果 Python 返回 exit=1（无变更/数据已存在/补抓失败），
# 不走 push 流程。只有 exit=0（成功补抓并写入）才 push。
if [ "$MODE" = "watchdog" ] && [ "$EXIT_CODE" -ne 0 ]; then
  echo "[$(date '+%H:%M:%S')] watchdog 无变更或失败，跳过 push" >> "$LOG"
  exit 0
fi

# ── 只提交竞价相关文件，不受其他脏文件影响 ────────────────────────────────────
if git diff --quiet auction_history.json docs/index.html 2>/dev/null && \
   git diff --cached --quiet auction_history.json docs/index.html 2>/dev/null; then
  echo "[$(date '+%H:%M:%S')] 无变更，跳过 push" >> "$LOG"
  exit 0
fi

git add auction_history.json docs/index.html
git commit -m "auto: ${MODE} $(date '+%Y-%m-%d %H:%M') CST" --quiet

# ── 推送前再 stash + pull，确保不落后远端（watchdog 模式跳过，原因同上）──────
# 同样只 stash 数据文件，避免非数据文件修改导致 stash pop 冲突
if [ "$MODE" != "watchdog" ]; then
  git stash push --quiet -- auction_history.json docs/index.html 2>> "$LOG"
  git pull auction main --rebase --quiet 2>> "$LOG"
  if [ $? -ne 0 ] && [ -d "$REPO/.git/rebase-merge" ]; then
    echo "[$(date '+%H:%M:%S')] ⚠️ 推送前 pull --rebase 失败，abort 后恢复 stash" >> "$LOG"
    git rebase --abort 2>> "$LOG"
  fi
  git stash pop --quiet 2>> "$LOG"
fi

git push auction main --quiet >> "$LOG" 2>&1
PUSH_EXIT=$?

if [ $PUSH_EXIT -eq 0 ]; then
  echo "[$(date '+%H:%M:%S')] ✅ 推送成功" >> "$LOG"
else
  echo "[$(date '+%H:%M:%S')] ⚠️ 推送失败（exit=$PUSH_EXIT），远端可能有新 commit，尝试 pull --rebase 后重试" >> "$LOG"
  # 先 fetch 最新远端
  git fetch auction main 2>> "$LOG"
  # 如果远端和本地都有新 commit，尝试 rebase
  # 如果 rebase 产生冲突，自动 abort 后用 force-with-lease 兜底推送
  git pull auction main --rebase >> "$LOG" 2>&1
  REBASE_EXIT=$?
  if [ $REBASE_EXIT -ne 0 ]; then
    echo "[$(date '+%H:%M:%S')] ⚠️ pull --rebase 失败（exit=$REBASE_EXIT），自动 abort 后 force-with-lease 推送" >> "$LOG"
    git rebase --abort 2>> "$LOG"
    git checkout -- . 2>> "$LOG"
    # 用 force-with-lease 安全 force push（只在本地的 fetch 仍是远端最新时才推送）
    git push auction main --force-with-lease >> "$LOG" 2>&1
    if [ $? -eq 0 ]; then
      echo "[$(date '+%H:%M:%S')] ✅ force-with-lease 推送成功" >> "$LOG"
    else
      echo "[$(date '+%H:%M:%S')] ❌ force-with-lease 也失败，需手动排查" >> "$LOG"
      exit 1
    fi
  else
    git push auction main --quiet >> "$LOG" 2>&1
    if [ $? -eq 0 ]; then
      echo "[$(date '+%H:%M:%S')] ✅ pull --rebase 后推送成功" >> "$LOG"
    else
      echo "[$(date '+%H:%M:%S')] ❌ 重试推送仍失败，需手动排查" >> "$LOG"
      exit 1
    fi
  fi
fi
