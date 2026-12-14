#!/usr/bin/env bash
# 手动同步上游（与 .github/workflows/sync-upstream.yml 共用同一套逻辑）
#
# 用法：在仓库任意位置执行
#     bash scripts/sync-upstream.sh            # 同步并推送；CF Git 集成会自动构建部署
#     bash scripts/sync-upstream.sh --check    # 只校验生产变量，不改动任何东西
#
# 做的事：
#   1. 只 fetch 上游 maillab/cloud-mail（对上游永远只读）
#   2. 用 git merge --squash -X ours 把上游内容并入工作区，冲突一律保留 fork 版本
#   3. 保护 mail-worker/wrangler.toml（D1/KV 占位 + admin/domain）与 .github/workflows
#   4. 用 git reset --soft upstream/main 把历史重建成「上游 + 1 条提交」
#   5. force-with-lease 推送到自己的 fork
set -euo pipefail

UPSTREAM_URL="https://github.com/maillab/cloud-mail.git"
BRANCH="main"

# 提交身份：本机没配 user.name / user.email 时用这组兜底，否则 git commit 会直接失败
SYNC_NAME="${GIT_AUTHOR_NAME:-cloud-mail-sync}"
SYNC_EMAIL="${GIT_AUTHOR_EMAIL:-sync@localhost}"

# 生产值。CF Git 集成直接读 wrangler.toml 部署，这里的值写错会真的上线：
# 2026-12-09 就是因为文件里留着模板值 root@skymail.ink，导致管理员邮箱对不上
# env.admin，所有管理接口返回 403。
EXPECTED_ADMIN="admin@rhying.dpdns.org"
EXPECTED_DOMAIN="rhying.dpdns.org"

check_prod_config() {
  local file="mail-worker/wrangler.toml"
  local admin domain_block

  admin=$(sed -n 's/^[[:space:]]*admin[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -n1)
  if [ "$admin" != "$EXPECTED_ADMIN" ]; then
    {
      echo "错误：$file 的 admin 是「${admin:-<缺失>}」，应为「$EXPECTED_ADMIN」"
      echo "      这个值决定管理员身份；写错后管理员所有接口返回 403。"
      echo "      修复：把 admin 改回 $EXPECTED_ADMIN 再重跑本脚本。"
    } >&2
    exit 1
  fi

  domain_block=$(awk '/^[[:space:]]*domain[[:space:]]*=/{flag=1} flag{print} flag&&/\]/{exit}' "$file")
  if ! printf '%s' "$domain_block" | grep -q "\"$EXPECTED_DOMAIN\""; then
    {
      echo "错误：$file 的 domain 列表不含「$EXPECTED_DOMAIN」"
      echo "      实际内容：${domain_block:-<缺失>}"
      echo "      修复：把 domain 改成 [\"$EXPECTED_DOMAIN\"] 再重跑本脚本。"
    } >&2
    exit 1
  fi

  if ! grep -q 'D1_DATABASE_ID' "$file" || ! grep -q 'KV_NAMESPACE_ID' "$file"; then
    {
      echo "错误：$file 丢失 D1/KV 占位（\${D1_DATABASE_ID} / \${KV_NAMESPACE_ID}）"
      echo "      CF 构建时 cf-deploy.sh 靠这两个占位替换真实 ID，丢了绑定会出错。"
    } >&2
    exit 1
  fi
}

git_commit() {
  git -c user.name="$SYNC_NAME" -c user.email="$SYNC_EMAIL" commit "$@"
}

if ! repo_root=$(git rev-parse --show-toplevel 2>/dev/null); then
  echo "错误：当前目录不在 git 仓库内，请先 cd 到仓库根目录（如 ~/code/cloud-mail）再运行" >&2
  exit 1
fi
cd "$repo_root"

if [ "${1:-}" = "--check" ]; then
  check_prod_config
  echo "配置检查通过：admin=$EXPECTED_ADMIN，domain 含 $EXPECTED_DOMAIN，D1/KV 占位在"
  exit 0
fi

current_branch=$(git rev-parse --abbrev-ref HEAD)
if [ "$current_branch" != "$BRANCH" ]; then
  echo "错误：当前在分支「$current_branch」，同步只允许在 $BRANCH 上执行" >&2
  exit 1
fi

# 同步前先验一次：如果起点就是坏的，先停下来修，别把坏配置推上线
check_prod_config

git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM_URL"
git fetch upstream main --no-tags
git fetch origin main --no-tags

if git merge-base --is-ancestor upstream/main HEAD; then
  echo "已包含上游全部提交（$(git rev-parse --short upstream/main)），无需同步。"
  exit 0
fi

BEFORE=$(git rev-parse HEAD)
echo "发现上游新提交 $(git rev-parse --short upstream/main)，开始同步..."

# 上游对 wrangler.toml 的改动会被回滚，但先打印出来：如果上游新增了绑定（比如新 KV），
# 静默回滚会让新功能缺绑定，只有看到 diff 才能判断要不要手工补。
if ! git diff --quiet "$BEFORE" upstream/main -- mail-worker/wrangler.toml; then
  echo "上游改动了 wrangler.toml，Diff 如下（稍后会回滚到 fork 版本，请确认没有新增绑定）："
  git diff --unified=2 "$BEFORE" upstream/main -- mail-worker/wrangler.toml | sed -n '1,80p'
fi

# 合并内容（不产生 merge commit，冲突保留本地）
git merge --squash -X ours upstream/main </dev/null || true

# 护栏 1：wrangler.toml 是 fork 的关键定制，上游一改就回滚，避免绑定占位或生产变量被覆盖
if git diff --quiet "$BEFORE" -- mail-worker/wrangler.toml; then
  :
else
  echo "回滚 wrangler.toml 到 fork 版本（保护 D1/KV 占位与 admin/domain）"
  git checkout "$BEFORE" -- mail-worker/wrangler.toml
fi

# 护栏 2：不接收上游对 workflow 的改动。GitHub 用 token 推送 workflow 文件会被拒绝（GH006），
# 保持与推送前一致即可绕过；顺带也防止上游改掉本仓库的同步任务。
if git diff --quiet "$BEFORE" -- .github/workflows; then
  :
else
  echo "回滚 .github/workflows 到 fork 版本（token 推送 workflow 改动会被 GitHub 拒绝）"
  git checkout "$BEFORE" -- .github/workflows
fi

# 推送前最后一道闸
check_prod_config

git add -A

# 历史马上要被重写，先在本地留一个标签，出问题可以一键推回去
BACKUP_TAG="pre-sync-$(date -u +%Y%m%dT%H%M%S)"
git tag -f "$BACKUP_TAG" "$BEFORE" >/dev/null
echo "已备份旧历史：$BACKUP_TAG（本地标签）"
echo "  回滚命令：git push --force-with-lease origin $BACKUP_TAG:main"

# 重建历史：HEAD 直接挂到 upstream/main，索引保留合并后内容 → 非上游提交始终只有一条
git reset --soft upstream/main
git_commit --allow-empty \
  -m "chore(sync): 同步上游 $(git rev-parse --short upstream/main) 并保留 fork 定制" \
  -m "冲突一律保留 fork 版本；wrangler.toml 的 D1/KV 占位与 admin/domain 受保护。"

git push --force-with-lease origin main
echo "同步完成：$(git log --oneline -1)"
echo "已推送，CF Git 集成会自动构建部署，无需去 Dashboard 手动更新。"
