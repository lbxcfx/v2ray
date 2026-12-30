# V2Ray 自建部署方案（VMess + WebSocket + TLS + Web 伪装）

按 [toutyrater《V2Ray 配置指南》](https://toutyrater.github.io/) 高级篇的思路，
在单台 Linux VPS 上实现「对外只暴露一个 443 端口的 HTTPS 网站」的自建代理部署。
一条命令安装，TLS 由 nginx 终结，V2Ray 只监听回环，其余路径挂一个伪网站。

```
客户端 App ──wss://your.domain:443/ray──► nginx（TLS 终结 / Let's Encrypt）
                                              │  其他路径 → 伪网站落地页
                                              └─► V2Ray 127.0.0.1:12345（VMess+WS）──► 互联网
```

**特点**

- 端口只有 443，流量外层就是普通 HTTPS + WebSocket，路径可自定义
- V2Ray 不直接对外，真实架构藏在 Web 服务器后面，方便后续套 CDN
- 证书 certbot 自动签发 + systemd 定时器自动续期
- 服务端/客户端配置开机常驻（systemd）

## 环境要求

- Linux VPS（x86_64 / arm64），能访问 github.com（下载 core 与证书）
- 一个域名，A 记录解析到服务器 IP（阿里云直接解析或 Cloudflare 均可）
- 放行入站 TCP 80、443（80 用于签发证书）
- 已实测：Ubuntu 24.04 + v2fly v2ray-core v5.53.0

## 快速部署

前提：域名 A 记录已指向服务器，云安全组放行 TCP 80、443。

```bash
git clone https://github.com/lbxcfx/v2ray.git && cd v2ray

# 全一键：core + 配置 + systemd 常驻 + nginx 反代 + 伪网站 + Let's Encrypt 证书
DOMAIN=your.domain bash setup.sh --with-nginx --with-service

# 只装 V2Ray 与配置（Web 前端自己配）
DOMAIN=your.domain bash setup.sh
```

`setup.sh` 会：

1. 探测 CPU 架构，下载 v2fly 官方最新 release 二进制与 geoip/geosite 数据
2. 生成随机 UUID（重跑时保留原 UUID，不会把老客户端冲掉）
3. 服务端监听 `127.0.0.1:12345`（VMess + WS，路径 `/ray`）
4. 生成 `client/config.json`（443 + TLS + WSS，含国内直连分流）
5. `v2ray test` 校验两份配置，输出可导入各 App 的 vmess:// 链接

> 无域名调试时直接 `bash setup.sh`，则退化为明文 VMess+WS 监听 `$PORT`，仅用于跑通链路。

## nginx 反向代理（TLS 终结）

> `setup.sh --with-nginx` 会自动完成本节 + 伪网站（`web/index.html`）+ certbot 证书。
> 现成模板在 `nginx/v2ray-site.conf`（`__DOMAIN__` 等占位符自动替换），手动部署参考：

```nginx
server {
    listen 80;
    server_name your.domain;
    location / { return 301 https://$host$request_uri; }
}

server {
    listen 443 ssl http2;
    server_name your.domain;
    ssl_certificate     /etc/letsencrypt/live/your.domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/your.domain/privkey.pem;

    # WebSocket → V2Ray（map $http_upgrade $connection_upgrade 需定义在 http 层）
    location /ray {
        proxy_pass http://127.0.0.1:12345;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_set_header Host $host;
        proxy_read_timeout 300s;
        proxy_buffering off;
    }

    # 其余路径 → 伪网站
    location / {
        root /srv/www;
        try_files $uri /index.html;
    }
}
```

签发证书：

```bash
sudo apt install -y certbot python3-certbot-nginx
sudo certbot --nginx -d your.domain -d www.your.domain
sudo systemctl reload nginx
```

## systemd 常驻

推荐直接 `bash setup.sh --with-service`（自动把 `v2ray.service` 模板中的
`__BASE__`/`__USER__` 渲染为实际路径并启动）。手动方式：

```bash
sed -e "s|__BASE__|$(pwd)|g" -e "s|__USER__|$(id -un)|g" v2ray.service | sudo tee /etc/systemd/system/v2ray.service
sudo systemctl daemon-reload
sudo systemctl enable --now v2ray
journalctl -u v2ray -f          # 查看日志
```

## 客户端配置

| 参数 | 值 |
|---|---|
| 地址 | 你的域名 |
| 端口 | 443 |
| UUID | setup.sh 生成（见 connection-info.txt） |
| alterId | 0 |
| 加密 | auto |
| 传输协议 | WebSocket，路径 `/ray` |
| TLS | 开启，SNI = 你的域名 |

v2rayN / v2rayNG / Shadowrocket 直接导入 vmess:// 链接即可；Clash 系需手动填参数。

### 手机端 Shadowrocket

#### 方式 A：导入 vmess:// 链接（推荐，不用写 JSON）

Shadowrocket → **配置** → 右上角 **+** → **创建配置** 后进入 **扫描 / 粘贴链接**，
粘贴 `setup.sh` 输出的（或 `vmess-link.txt` 里的）完整一行：

```
vmess://eyJ2IjoiMiIsInBzIjoi...   ← base64 编码的 JSON，整行粘贴
```

App 会自动解出地址/端口/UUID/WS/TLS，生成一个节点，无需手填任何字段。

#### 方式 B：导入 JSON 配置文件

Shadowrocket 的「配置文件」导入要求的是**完整 config**（顶层带 `outbounds` 数组），
把下面这份存成 `shadowrocket.json`，替换域名与 UUID 后导入即可：

```json
{
  "loglevel": "warning",
  "outbounds": [
    {
      "protocol": "vmess",
      "tag": "v2ray-tls",
      "settings": {
        "vnext": [
          {
            "address": "your.domain",
            "port": 443,
            "users": [
              {
                "id": "替换为 setup.sh 生成的 UUID",
                "alterId": 0,
                "encryption": "auto"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "tls",
        "tlsSettings": { "serverName": "your.domain" },
        "wsSettings": {
          "path": "/ray",
          "headers": { "Host": "your.domain" }
        }
      },
      "mux": { "enabled": false }
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      { "type": "field", "outboundTag": "direct", "ip": ["geoip:private"] }
    ]
  }
}
```

免传文件的办法：把它放进伪网站根目录（本方案是 `/srv/www/`），
再在 Shadowrocket 的 **配置 → 新建 → 远程文件** 填 `https://your.domain/xxx.json`，
复用已有的 443，不用额外开端口。

#### 方式 C：手动新建场景

**配置 → 新建场景**，类型选 **VMess**，逐项填：

| 字段 | 值 |
|---|---|
| 地址 Address | 你的域名 |
| 端口 Port | 443 |
| UUID | setup.sh 生成的那一串 |
| AlterId | 0 |
| 加密 Protocol | auto |
| Obfs | none |
| 传输协议 Transfer-protocol | WebSocket |
| Path | `/ray` |
| Host | 你的域名 |
| TLS | 开启 |
| Peer-verification | 填你的域名（即 SNI） |

#### 三个常见的坑

1. **v2rayN 界面上显示的那一行不能直接导入。** 它印的是
   `vmess://ws+tls:UUID-0@host:443/?...`，两处不可用：
   - `ws+tls:` 不是标准 scheme，Shadowrocket 不识别；
   - UUID 末尾的 `-0` 是 **alterId 串位**，多敲进去会导致鉴权失败。
   可导入的只有 `vmess-link.txt` 里那行 base64，或用方式 C 手填。
2. **VMess 和 Shadowsocks 的 JSON 结构不通用。** SS 的 outbound 用
   `settings.servers[].{address,port,method,password}`；VMess 必须用
   `settings.vnext[].users[].{id,alterId,encryption}` + `streamSettings`。
   照抄 SS 模板改改字段名是连不上的。
3. **裸的一个 outbound 对象导入不了。** 只贴 `{"settings":{...},"streamSettings":{...},"tag":"..."}`
   这样单个对象 Shadowrocket 不认，必须外面套 `{"outbounds":[ ... ]}`。

## 排障与自检

- **配置写法**：v2ray-core v5 起命令行改为子命令风格，启动是 `v2ray run -config config.json`，
  老教程里的 `v2ray -config` 会报 `flag provided but not defined`
- **端口连通**：用 <https://tcp.ping.pe/> 从境外探测点扫 443，全红但本机正常 ≈ IP 被封
- **证书验证**：`curl -sI https://your.domain/`（不带 -k）返回 200 即证书链正常
- **续期演练**：`sudo certbot renew --dry-run`
- **`$connection_upgrade` 的来源**：若这个 map 是写在别的站点文件里（如共用的
  `sites-enabled/other-site`），停用那个站点会让 nginx 因变量未定义而**整机起不来**，
  表现是 v2ray 进程健在但节点全挂。建议把 map 单独放 `conf.d/` 一份
- **手机端连不上的定位顺序**：先 `curl -sI https://your.domain/` 确认 TLS 与 443 通，
  再确认 UUID 没被多敲了 alterId 的 `-0`，最后才怀疑服务端

## 安全提醒

- `config.json` / `connection-info.txt` / `vmess-link.txt` / `client/` 含真实 UUID，
  **已通过 .gitignore 排除，切勿提交或外发**
- UUID 泄露 = 任何人可蹭你的服务器；怀疑泄露时重跑 `setup.sh` 前手动换 UUID 并重启服务
- 建议定期更换 WebSocket 路径与 UUID

## 进阶：套 Cloudflare CDN

解析迁到 Cloudflare、A 记录开橙色云（Proxied）、SSL/TLS 模式 Full (strict)：
真实 IP 被隐藏，WebSocket 经 CF 边缘转发。注意 CF 免费套餐代理非 HTML 流量存在
账号风控先例，新域名建议低调观察。

## License

MIT
