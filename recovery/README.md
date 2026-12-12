# ui3344-restore.sh —— 雷电面板一键导出 / 还原 / 迁移

> 换服务器、机器被回收、面板被玩坏——只要「这个脚本 + 一份状态包」，一条命令恢复原样。

```
bash ui3344-restore.sh --export                        # 导出当前面板状态
bash ui3344-restore.sh --backup ./ui3344-state.tar.gz  # 新机上还原
```

---

## 一、它解决什么问题

雷电面板（ui3344）的所有身份都活在 `/etc/ui3344/ui3344.db` 里：入站配置、客户端 UUID、
订阅路径（`subPath` + `subId`）、Trojan 密码、CF Token、面板端口与安全路径。
换机器时如果只重装面板，这些全都会重新随机生成，**所有客户端订阅立刻失效**。

这个脚本把「数据库 + 证书 + 元信息」打成一个包，并且在新机器上按正确顺序装回去——
包括那个最容易踩的坑（SQLite WAL 回放）、库内写死的旧 IP、以及证书缺失。

---

## 二、快速开始

### 1. 旧机还能动的时候，先导出

```bash
bash ui3344-restore.sh --export
# → /root/ui3344-state-20261212-1319.tar.gz（0600）
```

### 2. 新机上一条命令还原

```bash
# 把脚本和状态包传上去
scp ui3344-restore.sh ui3344-state-*.tar.gz root@NEW_IP:/root/

# 还原（自动装面板 v2.4 → 导库 → 修 IP → 起服务 → 体检）
UI3344_GH_TOKEN=ghp_xxx bash /root/ui3344-restore.sh \
    --backup /root/ui3344-state-20261212-1319.tar.gz
```

`UI3344_GH_TOKEN` 只用于从私有仓库下载安装包；如果你已经把
`ui3344-linux-amd64.tar.gz` 放在 `/root/`，脚本会自动复用，不需要 token。

### 4. 完全自动：连状态包都不用自己拿

状态包推到私有仓库的 `recovery/` 之后，一条命令从头到尾：

```bash
UI3344_GH_TOKEN=ghp_xxx bash ui3344-restore.sh --from-repo
```

它会：**从私有仓库拉状态包 → 校验是合法 tar.gz → 装面板 → 导库 → 修 IP → 切 DNS → 体检**。

状态包默认位置：`scaryburial/leidian-panel` 的 `recovery/ui3344-state.tar.gz`。
换位置用环境变量：`UI3344_STATE_REPO`、`UI3344_STATE_PATH`。

每次重新导出后想同步回仓库，用 GitHub Contents API 覆盖那一个文件即可（约 20KB）。

### 3. 只想体检

```bash
bash ui3344-restore.sh --verify
```

```
==> 体检
  [PASS] 服务运行 —— active
  [PASS] 面板 HTTPS —— 端口 8443 路径 /EXnHS7ZEcQHXVw5jEk/ → 200
  [PASS] 订阅输出 —— 25320 字节（/oc9noo810avv4a4h/pdgef3vyk6x1fi7l）
  [PASS] 启用入站 —— 4 个
  [PASS] 客户端记录 —— 1 条
  [PASS] subId 可读 —— pdgef3vyk6x1fi7l

[完成] 体检通过：6 项
```

---

## 三、参数

| 参数 | 说明 |
|---|---|
| `--export` | 导出当前状态（默认输出 `/root/ui3344-state-<时间>.tar.gz`） |
| `--out <file>` | 指定导出路径 |
| `--backup <file>` | 从状态包还原 |
| `--verify` | 只体检：服务、面板 HTTPS、订阅输出、入站数、客户端数、subId |
| `--pkg <file>` | 本地安装包（离线）；缺省自动下 v2.4 |
| `--gh-token <t>` | 下私有仓库安装包/状态包用的 GitHub token（或环境变量 `UI3344_GH_TOKEN`） |
| `--from-repo` | 不自带状态包，直接从私有仓库 `recovery/` 拉最新那份 |
| `--port <n>` | 全新安装时的面板端口 |
| `--username` / `--password` | 全新安装时的面板账号密码 |
| `--web-base-path <p>` | 全新安装时的面板安全路径 |
| `--domain <fqdn>` | 强制指定域名（缺省从库里 `subDomain` 读） |
| `--cf-token <t>` | Cloudflare API Token（缺省从库里 `cfApiToken` 读） |
| `--zone-id <id>` | CF Zone ID（缺省按域名自动查） |
| `--dns auto\|off` | 是否自动把域名 A 记录改到本机公网 IP（默认 `auto`） |
| `--dry-run` | 只打印计划 |
| `--force` | 允许覆盖已存在的安装 |
| `-h` / `--help` | 帮助 |

环境变量也能代替参数：`UI3344_GH_TOKEN`、`UI3344_CF_TOKEN`、`UI3344_ZONE_ID`、`UI3344_DOMAIN`。

---

## 四、状态包里有什么

```
db/ui3344.db                 面板数据库（入站/客户端/subId/CF Token/端口/路径 全在这）
cert/<域名>/fullchain.pem    面板与订阅的证书
cert/<域名>/privkey.pem
meta.env                     导出时间、主机、公网IP、域名、端口、路径、版本、入站数
install-result.env           安装结果（账号密码，0600）
checksums.sha256             逐文件校验，还原时自动验
```

`meta.env` 示例：

```
FORMAT=1
EXPORTED_AT=2026-12-12T05:27:30Z
PUBLIC_IP=2.27.173.113
DOMAIN=t6dq6l0r.578272.xyz
WEB_PORT=8443
WEB_BASE_PATH=/EXnHS7ZEcQHXVw5jEk/
SUB_PATH=/oc9noo810avv4a4h/
PANEL_VERSION=3.7.0
DB_BYTES=299008
INBOUNDS=4
CLIENTS=1
```

---

## 五、还原时它按这个顺序做

| 步骤 | 动作 | 为什么 |
|---|---|---|
| 0 | 环境检查 | 打印系统/架构/内存/磁盘，避免 OOM |
| 1 | 装面板（已装则跳过） | 缺 `/usr/local/ui3344` 时自动跑 install-standalone.sh |
| 2 | **停服务 → 备份现有库 → 删 `db-wal`/`db-shm` → 覆盖库** | 不删 WAL，SQLite 会回放旧 WAL，旧库看起来"没生效" |
| 2b | 还原证书；缺失则自签 10 年 | CF 为 `full` 模式时不校验源站证书，自签够用 |
| 2c | 把库里写死的旧 IP 换成本机公网 IP | `domainConfig.ip` 和 `clientDownloadBase` |
| 3 | 读回域名/端口/路径/订阅路径 | 打给你看，也是后面拼 URL 的依据 |
| 4 | 校验证书（subject/dates） | 证书对不上会导致 8443 握手失败 |
| 5 | 改 Cloudflare A 记录 + 轮询生效 | 走 CF 代理，客户端只认域名 |
| 6 | 体检 | PASS/FAIL 清单，有失败直接非 0 退出 |

失败时不会静默：任何一步挂了都会打印行号并退出，现有库已备份成
`ui3344.db.pre-restore-<时间>`，可直接回滚。

---

## 六、实测记录（2026-12-12，Debian 12 / 1 核 / 973MB）

真实灾难演练，不是空跑：

```
1) 正常状态体检            → 6 项全 PASS，订阅 25,320 字节
2) --export 导出           → 20KB 包，校验和全对
3) 人为破坏：rm -rf /etc/ui3344 /root/cert + 停服务
   面板 8443 → 000（死了）
4) --backup 一键还原       → 退出码 0
   面板 HTTPS    200
   订阅输出      25,320 字节
   入站          4 个（2087 vless / 2083 vmess / 443 reality / 2053 trojan）
   subId         pdgef3vyk6x1fi7l（未变）
5) 幂等：服务正常时再还原一次 → 退出码 0，结果一致
```

---

## 七、坑位清单（都是实测踩出来的）

| 坑 | 现象 | 处理 |
|---|---|---|
| **WAL 回放** | 覆盖 db 后 settings 还是新的 | 停服务 + `rm -f ui3344.db-wal ui3344.db-shm` |
| **库内写死旧 IP** | `domainConfig.ip`、`clientDownloadBase` 还是老机 IP | 脚本自动 sed 成新公网 IP |
| **证书不在 db 里** | 只拷 db，8443 起不来 | 状态包单独带 `cert/<域名>/` |
| **CF Full vs Strict** | Strict 必须真证书 | 当前 zone 是 `full`，自签即可 |
| **非标端口直连被拦** | 本机 curl `IP:8443` 超时 | 服务侧自测公网 200，客户端一律走域名 |
| **订阅要带 Host** | 不带 Host 头 404/400 | 体检时显式 `-H "Host: <域名>"` |
| **订阅 URL 要拼 subId** | 只有 subPath 返回 18 字节 | `subPath + clients.sub_id` |
| **安装用临时端口** | install-result.env 写着 33441 | 还原后按 db 的 `webPort` 改写该文件 |

---

## 八、回滚

```bash
systemctl stop ui3344
rm -f /etc/ui3344/ui3344.db-wal /etc/ui3344/ui3344.db-shm
cp /etc/ui3344/ui3344.db.pre-restore-<时间> /etc/ui3344/ui3344.db
systemctl start ui3344
```

---

## 九、环境要求与安全

- Debian 11/12、Ubuntu 20.04+，root 运行
- 需要 `curl`、`tar`、`openssl`、`sqlite3`（缺 sqlite3 会自动装）、`python3`
- 状态包含面板密码、UUID、CF Token，导出即 0600——**不要放公开网盘、不要进公开仓库**
- 脚本本身不含任何凭据，可以公开分发

---

## 十、退出码

| 码 | 含义 |
|---|---|
| 0 | 成功 |
| 1 | 参数 / 环境错误 |
| 2 | 安装失败 |
| 3 | 还原失败 |
| 4 | 体检未通过 |

---

## 十一、怎么确认拿到的是最新版

脚本启动横幅会打印版本号（`ui3344-restore.sh v1.0.0`），也可以直接对哈希：

| 文件 | sha256 |
|---|---|
| `recovery/ui3344-restore.sh`（v1.0.0，含 `--from-repo`） | `83bf6816f56c84167b3a0b6060b7fbd86dbcf4450089017ca70a7190b1a61cb9` |

**注意 GitHub raw 有约 5 分钟的 CDN 缓存**：刚 push 完立刻 `curl` raw 链接，可能拿到的还是上一版
（`?t=时间戳` 绕不过去）。要立刻拿最新版，用 API 并带认证：

```bash
curl -fsSL -H "Authorization: token <pat>" -H 'Accept: application/vnd.github.raw' \
  -o ui3344-restore.sh \
  "https://api.github.com/repos/scaryburial/leidian-installer/contents/recovery/ui3344-restore.sh?ref=main"
```

不确定拿到的是哪版？看有没有这行（`--from-repo` 配合 `--verify` 的修复）：

```bash
grep -c 'FROM_REPO" -eq 0' ui3344-restore.sh   # 2 = 新版，1 = 旧版
```

