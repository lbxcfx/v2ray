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

- **发行版：Debian 11+ / Ubuntu 20.04+**。`setup.sh` 的包管理写死 `apt-get`，
  nginx 写死 `sites-available/` 目录结构；Alpine（apk）与 RHEL 系（dnf，只有 `conf.d/`）
  会在预检处退出，需要按下面两节手动部署（可加 `FORCE=1` 强跑，后果自负）
- Linux VPS（x86_64 / arm64 / arm32 / x86 均可，脚本按 `uname -m` 选包），能访问 github.com
- 依赖：`curl` `openssl` `base64` `sudo`，以及 `unzip` 或 `python3` 其一（脚本用后者兜底解压）
  —— 第 0 步会一次查完，缺了直接报，不会等下完 25MB 二进制才失败
- 一个域名，A 记录解析到服务器 IP（阿里云直接解析或 Cloudflare 均可）
- 放行入站 TCP 80、443（80 用于签发证书）；**云安全组**要单独在控制台开，别只开本机防火墙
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

0. **预检发行版与依赖**（`apt-get`/`sites-available`/`curl`/`openssl`/`sudo`…），
   不满足就在下载之前退出
1. 探测 CPU 架构，下载 v2fly 官方最新 release 二进制与 geoip/geosite 数据
2. 生成随机 UUID（**重跑时保留原 UUID**，不会把老客户端冲掉；新机器上是全新 UUID，
   手机端要重新导入）
3. 服务端监听 `127.0.0.1:12345`（VMess + WS，路径 `/ray`）
4. 生成 `client/config.json`（443 + TLS + WSS，含国内直连分流）
5. `v2ray test` 校验两份配置，输出可导入各 App 的 vmess:// 链接
6. 可选装 systemd 常驻、配 nginx 反代 + 伪网站 + 签证书
7. **端到端自检**：本机 `curl` 打 `https://DOMAIN/` 与 `https://DOMAIN/ray`（WebSocket 握手），
   结果写进 `connection-info.txt`

可选环境变量：

| 变量 | 默认 | 作用 |
|---|---|---|
| `DOMAIN` | 空 | 给了就走 WS+TLS+Web，V2Ray 只监听回环 |
| `PORT` | `12345` | 服务端监听端口 |
| `WSPATH` | `/ray` | WebSocket 路径 |
| `WEBROOT` | `/srv/www` | 伪网站根目录（`--with-nginx` 时生效） |
| `SERVICE_USER` | 当前用户 | systemd 运行用户，建议专设 `v2ray` |
| `FORCE` | 空 | `1` = 跳过 Debian/Ubuntu 预检 |

> 无域名调试时直接 `bash setup.sh`，则退化为明文 VMess+WS 监听 `$PORT`，仅用于跑通链路。
> 新开一台机器时，最后一步的自检只能证明**本机链路自洽**；能否真用还要看公网与 DNS，
> 用 <https://tcp.ping.pe/> 从境外探测点扫 443 确认。

## nginx 反向代理（TLS 终结）

> 优先用 `setup.sh --with-nginx`：本节 + 伪网站（`web/index.html`）+ certbot 证书全自动。
> 手配时**直接复制仓库里的 `nginx/v2ray-site.conf`**（把 `__DOMAIN__` 等占位符替换掉），
> 别从下面这个片段手抄 —— 下面这份是刻意写成自包含的，原因见紧接其后的说明。

```nginx
# 必须放在 http 层（sites-enabled/ 与 conf.d/ 里的文件本身就被 include 进 http{}，
# 所以写在站点文件顶部即可）。变量名刻意用 $v2ray_conn_upgrade 而非 $connection_upgrade，
# 避免与机器上其它站点的同名 map 冲突（同名 map 重复定义 nginx 会直接报错）
map $http_upgrade $v2ray_conn_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 80;
    listen [::]:80;
    server_name your.domain;
    location / { return 301 https://$host$request_uri; }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name your.domain;
    ssl_certificate     /etc/letsencrypt/live/your.domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/your.domain/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    # WebSocket → V2Ray
    location /ray {
        proxy_pass http://127.0.0.1:12345;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $v2ray_conn_upgrade;
        proxy_set_header Host $host;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_buffering off;
    }

    # 其余路径 → 伪网站
    location / {
        root /srv/www;
        try_files $uri /index.html;
    }
}
```

**跨文件依赖是个真坑**：不少教程（含本仓库旧版）会让你复用机器上已有的
`map $http_upgrade $connection_upgrade`。这样站点文件是能跑，但它的生死绑在了另一个
站点上 —— 哪天把那个站点 `disable`，nginx 会因为变量未定义而**整机起不来**，
表现是 v2ray 进程健在、`systemctl is-active` 一切正常，而节点全挂。
模板改用独立变量名 + 自带 map，就是为了断开这条依赖。

> 如果机器上确实已有别处的 map 想复用，至少把 `map` 单独放进 `conf.d/` 一份，
> 不要留在某个站点的文件里跟着一起被停用。

部署后必查（三行都该有合理结果）：

```bash
sudo nginx -t                                  # 语法与变量是否都能解析
sudo ss -tlnp | grep -E ':(443|12345)\b'       # 443 有 nginx、12345 有 v2ray
curl -sI https://your.domain/                  # 不带 -k；200 = 证书链正常
```

签发证书：

```bash
sudo apt install -y certbot python3-certbot-nginx
sudo certbot --nginx -d your.domain -d www.your.domain
sudo systemctl reload nginx
```

## systemd 常驻

推荐直接 `bash setup.sh --with-service`（自动把 `v2ray.service` 模板中的
`__BASE__`/`__USER__` 渲染为实际路径并启动）。`__USER__` 取自 `SERVICE_USER`，
不给就默认当前执行用户 —— 用 root 跑就是 root 跑服务。

unit 里已经做了 `NoNewPrivileges=true` + `CapabilityBoundingSet=CAP_NET_ADMIN,CAP_NET_BIND_SERVICE`
收敛，所以 root 跑不算裸奔；但更干净的是专设用户（服务端只监听 1024 以上回环端口，
连 `CAP_NET_BIND_SERVICE` 都不真需要）：

```bash
sudo useradd -r -s /usr/sbin/nologin v2ray
sudo chown -R v2ray:v2ray "$(pwd)"          # 保证二进制与 config 对该用户可读可执行
SERVICE_USER=v2ray DOMAIN=your.domain bash setup.sh --with-nginx --with-service
```

手动安装方式：

```bash
sed -e "s|__BASE__|$(pwd)|g" -e "s|__USER__|${SERVICE_USER:-$(id -un)}|g" v2ray.service | sudo tee /etc/systemd/system/v2ray.service
sudo systemctl daemon-reload
sudo systemctl enable --now v2ray
journalctl -u v2ray -f          # 查看日志
```

> 注意执行顺序：脚本先装 systemd（第 9 步）再配 nginx（第 10 步）。所以
> `systemctl is-active v2ray` 为 active **不代表 443 已通**，只代表 v2ray 起来了。
> 判断连通请走最后那步端到端自检，或 `curl -sI https://your.domain/`。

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

## 换机器 / 新增节点

被 `.gitignore` 排除的文件**全部都能由 `setup.sh` 现场生成或下载**，没有「只有原机器才有」
的隐藏依赖，所以新机器只需要 clone + 一条命令：

| 被排除的东西 | 新机器怎么来 |
|---|---|
| `config.json` `client/` `connection-info.txt` `vmess-link.txt` | 脚本现场生成，UUID 由 `/proc/sys/kernel/random/uuid` 现取 |
| `v2ray` 二进制 | 按 `uname -m` 拉 v2fly 最新 release（x86_64 / arm64 / arm32 / x86 都覆盖） |
| `geoip.dat` `geosite.dat` | release zip 自带，脚本再拉一次最新版；拉不到退回内置版本 |

```bash
git clone https://github.com/lbxcfx/v2ray.git && cd v2ray
DOMAIN=新节点域名 bash setup.sh --with-nginx --with-service
cat connection-info.txt                 # 取 vmess:// 链接，手机重新导入一次
```

三件事要预期到：

1. **UUID 是全新的**，老客户端不会自动跟过来。多节点想共用一份客户端配置，就手动把
   新机器的 `config.json` 里的 `id` 改成同一个（VMess 允许多 client，也可加第二个
   client 做灰度换钥）。
2. **新域名要有自己的 A 记录和 80/443**，否则 certbot 失败、降级自签，客户端表现为
   TLS 校验失败而不是超时。
3. **老机器不会自动下线**，两边同时跑等于两个出口。下线旧节点前记得先停服务、
   再删 DNS，不然手机会连着已经死掉的那条。

## 排障与自检

- **配置写法**：v2ray-core v5 起命令行改为子命令风格，启动是 `v2ray run -config config.json`，
  老教程里的 `v2ray -config` 会报 `flag provided but not defined`
- **端口连通**：用 <https://tcp.ping.pe/> 从境外探测点扫 443，全红但本机正常 ≈ IP 被封
- **证书验证**：`curl -sI https://your.domain/`（不带 -k）返回 200 即证书链正常
- **续期演练**：`sudo certbot renew --dry-run`
- **自签降级**：certbot 没成功时脚本不会中断，而是塞一张临时自签证书继续跑（站点照配、
  nginx 照 reload）。此时服务端一切正常，客户端却报「证书无效」而不是超时。
  脚本会把这条警告写进 `connection-info.txt` 末尾，看到就连夜去查 DNS 和 80 端口
- **`$connection_upgrade` / `$v2ray_conn_upgrade` 的来源**：见上一节「跨文件依赖是个真坑」。
  核心症状是 `nginx -t` 报 `unknown "connection_upgrade" variable`，
  或者停用另一个站点后 nginx 整机起不来
- **假健康**：systemd 在 nginx 之前装好，所以 `is-active` 只代表 v2ray 起来了，
  不代表 443 通。要判连通用 `curl -sI https://your.domain/` 或走脚本的端到端自检
- **惰性路由规则**：`config.json` / `config.example.json` 里那条
  `{"type":"field","protocol":["http","tls"],"outboundTag":"block"}` **实际不生效** ——
  `protocol` 匹配依赖 inbound 开嗅探，而模板没开。日志里会看到 TLS 流量走的是
  `default route ... [direct]` 而不是被 block。所以既别指望它防蹭，
  也不用担心它会误断 HTTPS；真要防蹭靠的是 VMess 鉴权本身
- **手机端连不上的定位顺序**：先 `curl -sI https://your.domain/` 确认 TLS 与 443 通，
  再确认 UUID 没被多敲了 alterId 的 `-0`，最后才怀疑服务端

## 安全提醒

- **本仓库是 public**（匿名即可 `git clone` / 读 README 与 `setup.sh`），所以文档与脚本里
  一律只写占位符，**真实域名和 UUID 一旦 commit 就等同公开**
- `config.json` / `connection-info.txt` / `vmess-link.txt` / `client/` 含真实 UUID，
  **已通过 .gitignore 排除，切勿提交或外发**
- 提交前自查一遍（本仓库惯常动作）：

  ```bash
  git add <files> && git diff --cached | grep -nE '<你的真实 UUID>|<你的真实域名>' \
    && echo '!!! 命中真实凭据，别 push !!!' || echo 'OK，全是占位符'
  ```

- UUID 泄露 = 任何人可蹭你的服务器；怀疑泄露时重跑 `setup.sh` 前手动换 UUID 并重启服务
- 建议定期更换 WebSocket 路径与 UUID
- 推送用的是 GitHub 的**仓库级 deploy key**（在 `~/.ssh/config` 里给该仓库单独配一个
  Host 别名 + `IdentityFile`），私钥**只在部署机上，不在仓库里**；换机器要另发一把，
  别把私钥 commit 进来
- 注意 deploy key 默认可能是只读的：`git push` 报 `Permission denied (publickey)` 或
  403 时，先去仓库 Settings → Deploy keys 勾上 *Allow write access*

## 进阶：套 Cloudflare CDN

解析迁到 Cloudflare、A 记录开橙色云（Proxied）、SSL/TLS 模式 Full (strict)：
真实 IP 被隐藏，WebSocket 经 CF 边缘转发。注意 CF 免费套餐代理非 HTML 流量存在
账号风控先例，新域名建议低调观察。

## License

MIT
