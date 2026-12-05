#!/usr/bin/env bash
# 开服测试：解析并缓存 Paper 服务端，下载与 MC 版本匹配的 Rebar/Pylon，
# 放入本仓库构建产物后启动一次，判定插件能否正常启用。
# 用法: bash scripts/run-server.sh <mc版本> [start_timeout秒]
# 产物: server/console.log + result-<mcver>.json
set -euo pipefail
set -E
ulimit -c 0
trap 'rc=$?
  echo "::error::run-server.sh 第 ${LINENO} 行命令失败 (exit $rc)" >&2
  [ -f server/console.log ] && { echo "console.log 末尾 20 行:" >&2; tail -20 server/console.log | sed "s/^/  | /" >&2; }
' ERR

MCVER="${1// /}"
START_TIMEOUT="${2:-600}"
[ "$START_TIMEOUT" -gt 900 ] && START_TIMEOUT=900

# ---- 解析 Paper 最新 build（fill v3）----
BUILD_JSON=$(curl -sf "https://fill.papermc.io/v3/projects/paper/versions/$MCVER/builds/latest" || true)
SERVER_URL=$(echo "$BUILD_JSON" | jq -r '.downloads["server:default"].url // empty')
[ -n "$SERVER_URL" ] && [ "$SERVER_URL" != "null" ] || { echo "::error::找不到 Paper $MCVER 的服务端构建"; exit 1; }

mkdir -p .paper-cache server
find .paper-cache -type f -mtime +14 -delete 2>/dev/null || true
CACHE_JAR=".paper-cache/server-paper-$MCVER.jar"
if [ -s "$CACHE_JAR" ]; then
  cp "$CACHE_JAR" server/paper.jar
  echo "命中服务端缓存: $CACHE_JAR"
else
  echo "下载 Paper $MCVER"
  curl -sfL -o server/paper.jar "$SERVER_URL"
  cp server/paper.jar "$CACHE_JAR"
fi

# ---- 按版本后缀解析 Rebar/Pylon release（tag 形如 0.46.1-26.3）----
# 首选 curl 直连 api.github.com；受限环境（代理/鉴权）时退回 gh api
resolve_dep() {
  local repo="$1" artifact="$2" ver
  local tags
  tags=$(curl -sf "https://api.github.com/repos/pylonmc/$repo/tags?per_page=100" || \
    GH_TOKEN="${GH_TOKEN:-}" gh api "repos/pylonmc/$repo/tags?per_page=100")
  ver=$(echo "$tags" | jq -r --arg suf "-$MCVER" '[.[].name | select(test("^[0-9].*") and endswith($suf))] | first // empty')
  [ -n "$ver" ] || { echo "::error::仓库 $repo 没有以 $suf 结尾的版本 tag"; exit 1; }
  echo "$ver"
}

REBAR_VER=$(resolve_dep rebar rebar)
PYLON_VER=$(resolve_dep pylon pylon)
echo "Rebar $REBAR_VER / Pylon $PYLON_VER (MC $MCVER)"

mkdir -p server/plugins
curl -sfL -o server/plugins/rebar.jar "https://github.com/pylonmc/rebar/releases/download/$REBAR_VER/rebar-$REBAR_VER.jar"
curl -sfL -o server/plugins/pylon.jar "https://github.com/pylonmc/pylon/releases/download/$PYLON_VER/pylon-$PYLON_VER.jar"
ls build/libs/*.jar >/dev/null 2>&1 || { echo "::error::build/libs 下没有插件 jar，先跑构建"; exit 1; }
cp build/libs/*.jar server/plugins/

# Paper 26.x 要求 Java 25
if [ -n "${JAVA_HOME_25_X64:-}" ]; then
  export JAVA_HOME="$JAVA_HOME_25_X64"
  export PATH="$JAVA_HOME/bin:$PATH"
fi
echo "使用 Java: $(java -version 2>&1 | head -n 1)"

echo "eula=true" > server/eula.txt
cat > server/server.properties <<EOF
online-mode=false
sync-chunk-writes=false
spawn-protection=0
view-distance=4
level-type=flat
generate-structures=false
EOF

# 后台启动，轮询 Done 即成功；卡死服务端忽略 SIGTERM，限时 wait 后 SIGKILL 补刀
stop_server() {
  kill "$SERVER_PID" 2>/dev/null || true
  for _ in $(seq 1 15); do
    kill -0 "$SERVER_PID" 2>/dev/null || return 0
    sleep 1
  done
  kill -9 "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
}

cd server
java -Xmx4G -jar paper.jar nogui > console.log 2>&1 &
SERVER_PID=$!
echo "服务端已后台启动 (PID $SERVER_PID)，等待 Done（上限 ${START_TIMEOUT}s）"
DEADLINE=$(( $(date +%s) + START_TIMEOUT ))
while kill -0 "$SERVER_PID" 2>/dev/null; do
  if grep -q "Done (" console.log 2>/dev/null; then
    echo "检测到 Done，等 5s 收日志后停服"
    sleep 5
    stop_server
    break
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    echo "启动超时（${START_TIMEOUT}s），强制停服"
    stop_server
    break
  fi
  sleep 2
done
wait "$SERVER_PID" 2>/dev/null || true
cd ..

# ---- 判定：本插件 name=RebarCustomizer（gradle.properties），STARTUP 加载先于 Done ----
LOG=server/console.log
PLUGIN_NAME=RebarCustomizer
STATUS=success
ERROR=""
excerpt() { grep -iE -B2 -A25 "$1" "$LOG" 2>/dev/null | head -40 || true; }

if ! grep -q "Done (" "$LOG"; then
  STATUS=failure
  ERROR="服务端未能完成启动（未找到 Done 行）
$(tail -40 "$LOG")"
elif ! grep -q "Enabling $PLUGIN_NAME" "$LOG"; then
  STATUS=failure
  ERROR="日志中未出现 Enabling $PLUGIN_NAME（可能被拒载）
$(excerpt "Could not load|InvalidPluginException|Unsupported API version")"
elif grep -qiE "Error occurred while enabling $PLUGIN_NAME|while enabling $PLUGIN_NAME" "$LOG"; then
  STATUS=failure
  ERROR="插件启用时报错
$(excerpt "Error occurred while enabling $PLUGIN_NAME")"
else
  # Disabling 出现在 Done 之前 = 开服阶段即自禁/被禁
  DONE_LINE=$(grep -n "Done (" "$LOG" | head -n 1 | cut -d: -f1)
  DISABLE_LINE=$(grep -n "Disabling $PLUGIN_NAME" "$LOG" | head -n 1 | cut -d: -f1)
  if [ -n "$DISABLE_LINE" ] && [ "$DISABLE_LINE" -lt "$DONE_LINE" ]; then
    STATUS=failure
    ERROR="插件在开服阶段即被禁用（Disabling 出现在 Done 之前）"
  fi
fi

jq -n --arg mc "$MCVER" --arg rebar "$REBAR_VER" --arg pylon "$PYLON_VER" \
  --arg status "$STATUS" --arg error "$ERROR" --arg judged_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{mc_version:$mc, rebar:$rebar, pylon:$pylon, status:$status, error_excerpt:$error, judged_at:$judged_at}' \
  > "result-$MCVER.json"
echo "result-$MCVER.json 已写出"
echo "测试结果: $STATUS (MC $MCVER, Rebar $REBAR_VER, Pylon $PYLON_VER)"
[ "$STATUS" = "success" ]
