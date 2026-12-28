#!/bin/bash
set -euo pipefail

# 非 root 可使用的 8080 埠
export VLESS_PORT="${VLESS_PORT:-8080}"

# 工作目錄為當前使用者的家目錄
export FILE_PATH="$HOME"
cd "$FILE_PATH"

UUID_FILE="${FILE_PATH}/uuid.txt"
if [ -f "$UUID_FILE" ] && [ -s "$UUID_FILE" ]; then
  UUID=$(tr -d '[:space:]' < "$UUID_FILE")
  echo -e "\e[1;33m[UUID] 復用固定 UUID: $UUID\e[0m"
else
  UUID=$(cat /proc/sys/kernel/random/uuid)
  echo "$UUID" > "$UUID_FILE"
  chmod 600 "$UUID_FILE"
  echo -e "\e[1;32m[UUID] 首次生成並永久保存: $UUID\e[0m"
fi

ARCH=$(uname -m)
BASE_URL=""
CF_ARCH=""

if [[ "$ARCH" == "arm"* ]] || [[ "$ARCH" == "aarch64" ]]; then
  BASE_URL="https://arm64.ssss.nyc.mn"
  CF_ARCH="arm64"
elif [[ "$ARCH" == "amd64"* ]] || [[ "$ARCH" == "x86_64" ]]; then
  BASE_URL="https://amd64.ssss.nyc.mn"
  CF_ARCH="amd64"
elif [[ "$ARCH" == "s390x" ]]; then
  BASE_URL="https://s390x.ssss.nyc.mn"
  CF_ARCH="s390x"
else
  echo "不支持的架構: $ARCH"
  exit 1
fi

download_file() {
  local URL=$1
  local FILENAME=$2
  if command -v curl >/dev/null 2>&1; then
    curl -fL -sS -o "$FILENAME" "$URL" && echo -e "\e[1;32m下載 $FILENAME (curl)\e[0m"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$FILENAME" "$URL" && echo -e "\e[1;32m下載 $FILENAME (wget)\e[0m"
  else
    echo -e "\e[1;31m未找到 curl 或 wget\e[0m"
    exit 1
  fi

  if [ ! -s "$FILENAME" ]; then
    echo -e "\e[1;31m[錯誤] 下載的檔案 $FILENAME 為空，請檢查網路或下載來源\e[0m"
    rm -f "$FILENAME"
    exit 1
  fi
}

SINGBOX_BIN="${FILE_PATH}/sing-box"
if [ ! -s "$SINGBOX_BIN" ]; then
  download_file "${BASE_URL}/sb" "$SINGBOX_BIN"
  chmod +x "$SINGBOX_BIN"
fi

CF_BIN="${FILE_PATH}/cloudflared"
if [ ! -s "$CF_BIN" ]; then
  download_file "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" "$CF_BIN"
  chmod +x "$CF_BIN"
fi

# VLESS + WebSocket 設定
cat > "${FILE_PATH}/config.json" <<EOF
{
  "log": {
    "level": "warn"
  },
  "inbounds": [
    {
      "type": "vless",
      "listen": "::",
      "listen_port": ${VLESS_PORT},
      "users": [
        {
          "uuid": "${UUID}"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "/"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct"
    }
  ]
}
EOF

# 清理結束時的背景程序
SINGBOX_PID=""
CF_PID=""
cleanup() {
  echo -e "\n\e[1;33m[系統] 正在停止背景程序...\e[0m"
  [ -n "$CF_PID" ] && kill "$CF_PID" 2>/dev/null || true
  [ -n "$SINGBOX_PID" ] && kill "$SINGBOX_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# 啟動 sing-box
"$SINGBOX_BIN" run -c "${FILE_PATH}/config.json" > "${FILE_PATH}/singbox.log" 2>&1 &
SINGBOX_PID=$!
sleep 1
if ! kill -0 "$SINGBOX_PID" 2>/dev/null; then
  echo -e "\e[1;31m[錯誤] sing-box 啟動失敗，請查看日誌:\e[0m"
  cat "${FILE_PATH}/singbox.log"
  exit 1
fi
echo "[SING-BOX] 啟動完成 PID=$SINGBOX_PID"

# 啟動 Cloudflare Argo Tunnel
echo "[Cloudflared] 正在啟動 Cloudflare Argo Tunnel..."
nohup "$CF_BIN" tunnel --url "http://127.0.0.1:${VLESS_PORT}" --no-autoupdate > "${FILE_PATH}/argo.log" 2>&1 &
CF_PID=$!

ARGO_DOMAIN=""
for i in {1..30}; do
  sleep 2
  if ! kill -0 "$CF_PID" 2>/dev/null; then
    echo -e "\e[1;31m[錯誤] cloudflared 異常退出，請查看日誌:\e[0m"
    cat "${FILE_PATH}/argo.log"
    exit 1
  fi
  ARGO_DOMAIN=$(grep -oE '[a-zA-Z0-9-]+\.trycloudflare\.com' "${FILE_PATH}/argo.log" | tail -n 1 || true)
  if [ -n "$ARGO_DOMAIN" ]; then
    echo -e "\e[1;32m[Cloudflared] 成功獲取 Argo 域名: ${ARGO_DOMAIN}\e[0m"
    break
  fi
done

if [ -z "$ARGO_DOMAIN" ]; then
  echo -e "\e[1;31m[Cloudflared] 未能取得 Argo 域名，argo.log 最後 20 行:\e[0m"
  tail -n 20 "${FILE_PATH}/argo.log" || true
  exit 1
fi

# 安全解析 ISP 名稱並清理特殊字元
ISP="CF"
META_JSON=$(curl -fsS --max-time 3 "https://speed.cloudflare.com/meta" || true)
if [ -n "$META_JSON" ]; then
  if command -v python3 >/dev/null 2>&1; then
    ISP=$(printf '%s' "$META_JSON" | python3 -c '
import json, re, sys
try:
    data = json.load(sys.stdin)
    cc = str(data.get("country", "")).strip()
    org = str(data.get("asOrganization", "")).strip()
    raw = f"{cc}-{org}" if cc and org else (org or cc or "CF")
    print(re.sub(r"[^A-Za-z0-9._-]+", "_", raw).strip("_") or "CF")
except Exception:
    print("CF")
')
  elif command -v jq >/dev/null 2>&1; then
    ISP=$(printf '%s' "$META_JSON" | jq -r '[.country, .asOrganization] | map(select(. != null and . != "")) | join("-")' 2>/dev/null | sed -E 's/[^A-Za-z0-9._-]+/_/g; s/^_+|_+$//g' || echo "CF")
  fi
fi
[ -z "$ISP" ] && ISP="CF"

# 寫入節點與訂閱
echo "vless://${UUID}@${ARGO_DOMAIN}:443?type=ws&path=%2F&security=tls&host=${ARGO_DOMAIN}&sni=${ARGO_DOMAIN}#Argo-VLESS-${ISP}" > "${FILE_PATH}/list.txt"
base64 < "${FILE_PATH}/list.txt" | tr -d '\n' > "${FILE_PATH}/sub.txt"

echo -e "\n--- 節點連結 ---"
cat "${FILE_PATH}/list.txt"
echo -e "\n\e[1;32m${FILE_PATH}/sub.txt 已儲存\e[0m"

# 持續運行
wait "$SINGBOX_PID"
