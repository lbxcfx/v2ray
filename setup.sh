#!/usr/bin/env bash
# =============================================================
# V2Ray 一键部署脚本
# 原理与 toutyrater.github.io《V2Ray 配置指南》一致：
#   VMess + WebSocket 传输，服务端 core 为 v2fly/v2ray-core
# 可选 DOMAIN 环境变量走 "WS + TLS + Web"（TLS 交给 Caddy/Nginx 终结，
# 与教程推荐做法相同）
#
# 用法：
#   bash setup.sh                       # 纯 VMess+WS，监听 12345
#   PORT=443 bash setup.sh              # 换端口
#   DOMAIN=www.example.com bash setup.sh  # 生成 127.0.0.1 回环监听，
#                                        # 由 Caddy/Nginx 在前面做 HTTPS+WebSocket 反代
#   DOMAIN=xx bash setup.sh --with-nginx    # 再自动配好 nginx 反代+伪网站+certbot 证书
#   DOMAIN=xx bash setup.sh --with-service  # 再自动安装并启动 systemd 常驻服务
#   两个开关可叠加；需要 sudo（apt/systemctl）
#
# 环境变量（全部可选）：
#   DOMAIN        域名；给了就走 WS+TLS+Web，V2Ray 只监听 127.0.0.1
#   PORT          服务端监听端口，默认 12345
#   WSPATH        WebSocket 路径，默认 /ray
#   WEBROOT       伪网站根目录，默认 /srv/www（--with-nginx 时生效）
#   SERVICE_USER  systemd 运行用户，默认当前用户（建议专设 v2ray 用户）
#   FORCE=1       跳过「必须是 Debian/Ubuntu 系」的预检，后果自负
#
# 平台限制：包管理写死 apt-get、nginx 写死 sites-available/ 结构，
#           即只支持 Debian 11+ / Ubuntu 20.04+；Alpine 与 RHEL 系请手动部署
# =============================================================
set -euo pipefail

BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WITH_NGINX=0; WITH_SERVICE=0
for a in "$@"; do
  case "$a" in
    --with-nginx)   WITH_NGINX=1 ;;
    --with-service) WITH_SERVICE=1 ;;
    *) echo "!! 未知参数: $a"; exit 1 ;;
  esac
done
[ "$WITH_NGINX" = 1 ] && [ -z "${DOMAIN:-}" ] && { echo "!! --with-nginx 需要设置 DOMAIN"; exit 1; }
DOMAIN="${DOMAIN:-}"
PORT="${PORT:-12345}"
WSPATH="${WSPATH:-/ray}"
LISTEN="0.0.0.0"

# 重跑时保留已有 UUID，避免把老客户端配置冲掉
if [ -f "$BASE/config.json" ] && grep -q '"id"' "$BASE/config.json" 2>/dev/null; then
  UUID="$(grep -o '"id": *"[0-9a-fA-F-]*"' "$BASE/config.json" | head -1 | grep -o '[0-9a-fA-F-]\{36\}')"
  echo "==> 检测到已有配置，沿用 UUID: ${UUID:-<读取失败，将重新生成>}"
fi
if [ -z "${UUID:-}" ]; then
  UUID="$(cat /proc/sys/kernel/random/uuid)"
fi

echo "==> 安装目录: $BASE"
echo "==> UUID:     $UUID"
echo "==> 端口:     $PORT   WebSocket 路径: $WSPATH"
[ -n "$DOMAIN" ] && { LISTEN="127.0.0.1"; echo "==> 模式:     WS + TLS + Web（TLS 由 $DOMAIN 前面的 Web 服务器终结，V2Ray 只监听回环）"; }
SERVICE_USER="${SERVICE_USER:-$(id -un)}"

# ---------- 0. 依赖与发行版预检 ----------
# 放在下载 25MB 二进制之前：宁可在第 0 步失败，也不要下完包、写完 config
# 之后才卡在缺工具上，留下一堆半成品
need_sudo=0
if [ "$WITH_NGINX" = 1 ] || [ "$WITH_SERVICE" = 1 ]; then
  need_sudo=1
fi

os_like=""
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  os_like="$(. /etc/os-release 2>/dev/null; printf '%s %s' "${ID:-}" "${ID_LIKE:-}")"
fi
case " $os_like " in
  *debian*|*ubuntu*) : ;;
  *)
    echo "!! 未识别为 Debian/Ubuntu 系（探测到: ${os_like:-未知}）"
    echo "   本脚本的包管理写死 apt-get、nginx 目录结构写死 sites-available/，"
    echo "   Alpine(apk) 与 RHEL 系(dnf，只有 conf.d/) 请按 README 手动部署。"
    if [ "${FORCE:-0}" = 1 ]; then
      echo "   FORCE=1 已给出，继续执行（后果自负）。"
    else
      echo "   确认是本系请加 FORCE=1 重跑。"
      exit 1
    fi ;;
esac

missing=""
for t in curl openssl base64 grep sed; do
  command -v "$t" > /dev/null 2>&1 || missing="$missing $t"
done
# 解压：unzip 与 python3 有其一即可
if ! command -v unzip > /dev/null 2>&1 && ! command -v python3 > /dev/null 2>&1; then
  missing="$missing unzip(或python3)"
fi
if [ "$need_sudo" = 1 ]; then
  command -v sudo > /dev/null 2>&1 || missing="$missing sudo"
fi
if [ "$WITH_NGINX" = 1 ]; then
  command -v apt-get > /dev/null 2>&1 || missing="$missing apt-get"
  command -v systemctl > /dev/null 2>&1 || missing="$missing systemctl"
fi
if [ -n "$missing" ]; then
  echo "!! 缺少必要工具:$missing"
  echo "   先装好再重跑：sudo apt-get update && sudo apt-get install -y curl ca-certificates openssl coreutils python3 sudo"
  exit 1
fi
echo "==> 依赖预检通过（发行版: ${os_like:-未知}）"

# ---------- 1. 探测架构 ----------
case "$(uname -m)" in
  x86_64)          ASSET="v2ray-linux-64.zip" ;;
  aarch64|arm64)   ASSET="v2ray-linux-arm64-v8a.zip" ;;
  armv7l|armv6l|arm) ASSET="v2ray-linux-arm32-v7a.zip" ;;
  i386|i686)       ASSET="v2ray-linux-32.zip" ;;
  *) echo "!! 未识别的 CPU 架构: $(uname -m)，请到 v2fly 发布页手动选择"; exit 1 ;;
esac

# ---------- 2. 下载最新 v2ray-core ----------
# 注意：先落盘再 grep，避免 pipefail 下 grep -m1 提前关管道导致 curl 报 23
curl -fsSL --max-time 30 -o "$BASE/.release.json" \
  https://api.github.com/repos/v2fly/v2ray-core/releases/latest \
  || { echo "!! 无法访问 GitHub API，请检查本机能否访问 github.com"; exit 1; }
TAG="$(grep '"tag_name"' "$BASE/.release.json" | head -1 | cut -d'"' -f4)"
rm -f "$BASE/.release.json"
[ -n "$TAG" ] || { echo "!! 解析最新版本号失败"; exit 1; }
URL="https://github.com/v2fly/v2ray-core/releases/download/${TAG}/${ASSET}"
echo "==> 下载 V2Ray ${TAG} (${ASSET})"

TMP="$BASE/.download"
rm -rf "$TMP"; mkdir -p "$TMP"
curl -fL --retry 3 -o "$TMP/core.zip" "$URL"

# 解压：优先 unzip，没有就用 python3
if command -v unzip >/dev/null 2>&1; then
  unzip -q "$TMP/core.zip" -d "$TMP"
else
  python3 -I -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$TMP/core.zip" "$TMP"
fi

mv -f "$TMP/v2ray" "$BASE/v2ray"
[ -f "$TMP/geoip.dat" ]   && mv -f "$TMP/geoip.dat"   "$BASE/geoip.dat"   || true
[ -f "$TMP/geosite.dat" ] && mv -f "$TMP/geosite.dat" "$BASE/geosite.dat" || true
rm -rf "$TMP"
chmod +x "$BASE/v2ray"
echo "==> 二进制就绪: $("$BASE/v2ray" version | head -1)"

# ---------- 3. 拉取最新 geo 数据（失败则保留 zip 里自带的） ----------
fetch_geo() { # $1=url $2=输出文件
  if curl -fsL --retry 2 --max-time 60 -o "$2.tmp" "$1"; then mv -f "$2.tmp" "$2"; else rm -f "$2.tmp"; fi
}
fetch_geo "https://github.com/v2fly/geoip/releases/latest/download/geoip.dat" "$BASE/geoip.dat"
fetch_geo "https://github.com/v2fly/domain-list-community/releases/latest/download/dlc.dat" "$BASE/geosite.dat"
echo "==> geoip/geosite 数据已更新（拉不到就用内置版本，不影响启动）"

# ---------- 4. 生成服务端 config.json ----------
cat > "$BASE/config.json" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "port": $PORT,
      "listen": "$LISTEN",
      "protocol": "vmess",
      "settings": {
        "clients": [ { "id": "$UUID", "alterId": 0 } ]
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "$WSPATH" }
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ],
  "routing": {
    "rules": [
      { "type": "field", "ip": ["geoip:private"], "outboundTag": "block" },
      { "type": "field", "protocol": ["http", "tls"], "outboundTag": "block" }
    ]
  }
}
EOF
echo "==> 已生成 config.json"

# ---------- 5. 探测服务器地址（用于客户端配置和 vmess 链接） ----------
ADDR="${DOMAIN:-}"
if [ -z "$ADDR" ]; then
  ADDR="$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null \
       || curl -fsS --max-time 8 https://myip.ipip.net 2>/dev/null | grep -o '[0-9.]\{7,\}' | head -1 \
       || echo '<服务器IP>')"
fi

# ---------- 6. 生成客户端 config.json ----------
# 有域名时：走 Caddy/Nginx 反代，客户端连 443 并启用 TLS（即 WSS）
if [ -n "$DOMAIN" ]; then
  CLIENT_PORT=443
  CLIENT_STREAM="\"streamSettings\": {
      \"network\": \"ws\",
      \"security\": \"tls\",
      \"tlsSettings\": { \"serverName\": \"$ADDR\" },
      \"wsSettings\": { \"path\": \"$WSPATH\", \"headers\": { \"Host\": \"$ADDR\" } }
    }"
  CLIENT_TLS="tls"
else
  CLIENT_PORT=$PORT
  CLIENT_STREAM="\"streamSettings\": { \"network\": \"ws\", \"wsSettings\": { \"path\": \"$WSPATH\" } }"
  CLIENT_TLS=""
fi

mkdir -p "$BASE/client"
cp -f "$BASE/geoip.dat" "$BASE/client/geoip.dat" 2>/dev/null || true
cp -f "$BASE/geosite.dat" "$BASE/client/geosite.dat" 2>/dev/null || true
cat > "$BASE/client/config.json" <<EOF
{
  "log": { "loglevel": "warning" },
  "dns": { "servers": ["1.1.1.1", "https://1.1.1.1/dns-query", "8.8.8.8"] },
  "inbounds": [
    { "port": 10808, "listen": "127.0.0.1", "protocol": "socks",
      "settings": { "udp": true } },
    { "port": 10809, "listen": "127.0.0.1", "protocol": "http" }
  ],
  "outbounds": [
    {
      "protocol": "vmess",
      "settings": {
        "vnext": [
          { "address": "$ADDR", "port": $CLIENT_PORT,
            "users": [ { "id": "$UUID", "alterId": 0, "encryption": "auto" } ] }
        ]
      },
      $CLIENT_STREAM
    },
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      { "type": "field", "outboundTag": "direct", "ip": ["geoip:private"] },
      { "type": "field", "outboundTag": "direct", "domain": ["geosite:cn"] },
      { "type": "field", "outboundTag": "direct", "ip": ["geoip:cn"] }
    ]
  }
}
EOF
echo "==> 已生成客户端配置 client/config.json（拷到你本地机器的 v2ray 目录即可，"
echo "    国内直连规则需要 geoip.dat/geosite.dat 一起拷过去）"

# ---------- 7. 配置自检 ----------
"$BASE/v2ray" test -config "$BASE/config.json" && echo "==> 服务端配置校验通过"
"$BASE/v2ray" test -config "$BASE/client/config.json" && echo "==> 客户端配置校验通过"

# ---------- 8. 输出连接信息 + vmess:// 链接 ----------
VMESS_JSON="{\"v\":\"2\",\"ps\":\"v2ray-${CLIENT_TLS:-ws}\",\"add\":\"${ADDR}\",\"port\":\"${CLIENT_PORT}\",\"id\":\"${UUID}\",\"aid\":\"0\",\"scy\":\"0\",\"net\":\"ws\",\"type\":\"none\",\"host\":\"${DOMAIN}\",\"path\":\"${WSPATH}\",\"tls\":\"${CLIENT_TLS}\"}"
VMESS_LINK="vmess://$(printf '%s' "$VMESS_JSON" | base64 -w0)"

cat > "$BASE/connection-info.txt" <<EOF
服务器地址 : $ADDR
端口       : $CLIENT_PORT${DOMAIN:+（Caddy/Nginx 的 443，V2Ray 本体监听 127.0.0.1:$PORT）}
用户 ID    : $UUID
alterId    : 0
传输协议   : WebSocket
WebSocket 路径: $WSPATH
TLS        : ${DOMAIN:+由 $DOMAIN 前面的 Web 服务器终结}

vmess:// 链接（可直接导入各客户端 App）:
$VMESS_LINK
EOF

# ---------- 9. 可选：systemd 常驻 ----------
if [ "$WITH_SERVICE" = 1 ]; then
  echo "==> 安装 systemd 服务（运行用户: $SERVICE_USER）"
  if [ "$SERVICE_USER" = "root" ]; then
    echo "    提示：以 root 跑服务可用，但更干净的做法是专设用户："
    echo "    sudo useradd -r -s /usr/sbin/nologin v2ray && SERVICE_USER=v2ray bash setup.sh ..."
    echo "    （需保证 $BASE 及 v2ray 二进制对该用户可读可执行）"
  fi
  sed -e "s|__BASE__|$BASE|g" -e "s|__USER__|$SERVICE_USER|g" "$BASE/v2ray.service" \
    | sudo tee /etc/systemd/system/v2ray.service > /dev/null
  sudo systemctl daemon-reload
  sudo systemctl enable v2ray > /dev/null 2>&1 || true
  sudo systemctl restart v2ray
  sleep 1
  if systemctl is-active --quiet v2ray; then
    echo "==> v2ray.service 运行中，已设开机自启"
  else
    echo "!! 服务未起来，排查：journalctl -u v2ray -n 20"; exit 1
  fi
fi

# ---------- 10. 可选：nginx 反代 + 伪网站 + certbot ----------
if [ "$WITH_NGINX" = 1 ]; then
  command -v nginx > /dev/null || { echo "!! 未检测到 nginx，尝试 apt 安装..."; sudo apt-get install -y nginx > /dev/null 2>&1 || { echo "!! nginx 安装失败，请手动安装后重跑"; exit 1; }; }
  WEBROOT="${WEBROOT:-/srv/www}"
  sudo mkdir -p "$WEBROOT"
  sudo cp "$BASE/web/index.html" "$WEBROOT/index.html"

  # 没有真证书时先放临时自签，certbot 成功后自动把路径改到 /etc/letsencrypt
  LE_CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  if [ -f "$LE_CERT" ]; then
    CERT="$LE_CERT"; KEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"; CERT_SOURCE="letsencrypt"
  else
    sudo mkdir -p /etc/nginx/ssl
    CERT="/etc/nginx/ssl/v2ray-selfsigned.crt"; KEY="/etc/nginx/ssl/v2ray-selfsigned.key"; CERT_SOURCE="selfsigned"
    sudo openssl req -x509 -nodes -newkey rsa:2048 -days 365 -keyout "$KEY" -out "$CERT" -subj "/CN=$DOMAIN" 2> /dev/null
  fi

  if [ -d /etc/nginx/sites-available ]; then
    sed -e "s|__DOMAIN__|$DOMAIN|g" -e "s|__WSPATH__|$WSPATH|g" -e "s|__PORT__|$PORT|g" \
        -e "s|__WEBROOT__|$WEBROOT|g" -e "s|__CERT__|$CERT|g" -e "s|__KEY__|$KEY|g" \
        "$BASE/nginx/v2ray-site.conf" | sudo tee /etc/nginx/sites-available/v2ray-ws > /dev/null
    sudo ln -sf /etc/nginx/sites-available/v2ray-ws /etc/nginx/sites-enabled/v2ray-ws
  else
    echo "!! 该系统 nginx 无 sites-available 结构，请按 README 手动放置站点配置"; exit 1
  fi
  sudo nginx -t && sudo systemctl reload nginx
  echo "==> nginx 就绪：$WSPATH → 127.0.0.1:$PORT，其余路径为伪站（$WEBROOT）"

  command -v certbot > /dev/null || sudo apt-get install -y certbot python3-certbot-nginx > /dev/null 2>&1 || true
  if command -v certbot > /dev/null; then
    if sudo certbot --nginx -d "$DOMAIN" --noninteractive --agree-tos --register-unsafely-without-email 2>&1 \
       | grep -qE "Successfully deployed|successfully enabled HTTPS|not yet due for renewal"; then
      echo "==> Let's Encrypt 证书已部署（certbot.timer 自动续期）"
      CERT_SOURCE="letsencrypt"
    else
      echo "!! certbot 未成功（检查域名解析与 80 端口），当前暂用自签证书，可稍后手动：sudo certbot --nginx -d $DOMAIN"
    fi
    sudo systemctl reload nginx 2> /dev/null || true
  else
    echo "!! certbot 不可用，请手动签发证书后重跑"
  fi

  # 自签降级必须落到 connection-info.txt：否则客户端报 TLS 校验失败，
  # 人会先去怀疑 UUID 填错，而不是证书
  if [ "${CERT_SOURCE:-selfsigned}" != "letsencrypt" ]; then
    {
      echo
      echo "!! 警告：当前是【自签证书】，不是 Let's Encrypt。"
      echo "   手机端/v2rayN 开着 TLS 校验时会直接连不上（表现为证书无效，而非超时）。"
      echo "   成因几乎都是：域名 A 记录未生效，或云安全组没放行 TCP 80。"
      echo "   修好后手动签发并覆盖 nginx 站点里的证书路径："
      echo "   sudo certbot --nginx -d $DOMAIN -d www.$DOMAIN"
    } >> "$BASE/connection-info.txt"
    echo
    echo "!!! 注意：证书仍是自签，节点连不上先看这里（详情已写入 connection-info.txt）"
  fi
fi

# ---------- 11. 端到端自检 ----------
# 为什么要单独一步：--with-service（第 9 步）先跑完，那会儿 systemctl 报的
# active 只代表 v2ray 起来了，443 完全可能还没通。别拿「服务运行中」当连通。
# 这里用 --resolve 强制打本机，避免被「DNS 还没切过来」误导成部署失败。
if [ "$WITH_NGINX" = 1 ]; then
  echo
  echo "==> 端到端自检（$DOMAIN 强制解析到 127.0.0.1，不受 DNS 生效进度影响）"
  RESOLVE="$DOMAIN:443:127.0.0.1"

  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$RESOLVE" "https://$DOMAIN/" 2>/dev/null || true)"
  if [ "$code" = "200" ]; then
    echo "    ✅ https://$DOMAIN/ → 200，443 与证书链正常"
  else
    echo "    ❌ https://$DOMAIN/ → ${code:-无响应}（非 200）"
    echo "       常见原因：证书仍是自签（curl 不带 -k 会拒）、或 443 未放行"
  fi

  ws="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$RESOLVE" \
        -H 'Upgrade: websocket' -H 'Connection: Upgrade' \
        -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H 'Sec-WebSocket-Version: 13' \
        "https://$DOMAIN$WSPATH" 2>/dev/null || true)"
  case "$ws" in
    101|400|401|405)
      echo "    ✅ $WSPATH → HTTP $ws，握手已被 V2Ray 接住（反代链路通）";;
    502|504)
      echo "    ❌ $WSPATH → HTTP $ws，nginx 活着但连不上 127.0.0.1:$PORT —— v2ray 没起来";;
    404)
      echo "    ❌ $WSPATH → HTTP 404，location 没匹配上 —— 核对 WSPATH";;
    *)
      echo "    ❌ $WSPATH → HTTP ${ws:-无响应}，443 或 nginx 有问题";;
  esac

  echo "==> 自检结论已追加到 connection-info.txt"
  {
    echo
    echo "端到端自检（服务端本机，$(date -Iseconds 2>/dev/null || date)）"
    echo "  https://$DOMAIN/           → ${code:-无响应}"
    echo "  https://$DOMAIN$WSPATH (WS) → ${ws:-无响应}"
  } >> "$BASE/connection-info.txt"
fi

echo
echo "================= 部署完成 ================="
cat "$BASE/connection-info.txt"
echo "============================================"
[ "$WITH_SERVICE" = 1 ] || echo "启动服务：  cd $BASE && ./v2ray run -config config.json（常驻请加 --with-service）"
[ "$WITH_NGINX" = 1 ] || [ -z "$DOMAIN" ] || echo "Web 前端：  自动配置请加 --with-nginx，或按 README 手配 nginx/Caddy"
echo "自测连通：  浏览器打开 https://${DOMAIN:-$ADDR} 应见伪站；从外部扫端口用 tcp.ping.pe"
echo "            （本机自检只证明链路自洽，能否真用还要看公网与 DNS）"
