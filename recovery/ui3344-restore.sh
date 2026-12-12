#!/usr/bin/env bash
# =============================================================================
#  ui3344-restore.sh —— 雷电面板(ui3344) 一键导出 / 还原 / 迁移脚本
#
#  用途：换服务器、机器被回收、面板被玩坏时，只要「这个脚本 + 一份状态包」，
#        一条命令把面板恢复到导出时的样子（数据库、入站、订阅路径、证书、域名）。
#
#  一句话用法：
#      bash ui3344-restore.sh --export                    # 打包当前面板状态
#      bash ui3344-restore.sh --backup ./ui3344-state.tar.gz   # 还原
#
#  设计原则：
#    1. 幂等：重复跑不会把已经好的东西搞坏
#    2. 可回滚：还原前自动把现有库备份成 .pre-restore-<时间>
#    3. 自检：每一步都验证，最后给一份 PASS/FAIL 清单
#    4. 不猜：缺参数就报错退出，不会瞎改生产
#    5. 不泄密：状态包里含密钥，导出时提示 0600；脚本本身不含任何凭据
# =============================================================================
set -Eeuo pipefail

SCRIPT_VERSION='1.0.0'
SCRIPT_NAME='ui3344-restore.sh'

# ── 产品默认值（与 install-standalone.sh 保持一致）───────────────────────────
PRODUCT='ui3344'
INSTALL_DIR='/usr/local/ui3344'
DATA_DIR='/etc/ui3344'
DB_FILE='/etc/ui3344/ui3344.db'
ENV_FILE='/etc/default/ui3344'
SERVICE='ui3344'
CERT_ROOT='/root/cert'
RESULT_FILE='/etc/ui3344/install-result.env'
BACKUP_DIR='/root/.ui3344-backup'

# ── 上游仓库/制品（私有仓库，下载需 token）──────────────────────────────────
GH_REPO='scaryburial/leidian-panel'
GH_TAG='v2.4'
GH_ASSET_PKG='715632204'
GH_ASSET_SHA='715632430'
# 状态包所在位置（私有仓库里的 recovery/），--from-repo 时从这里拉
STATE_REPO="${UI3344_STATE_REPO:-scaryburial/leidian-panel}"
STATE_PATH="${UI3344_STATE_PATH:-recovery/ui3344-state.tar.gz}"

# ── 运行参数 ────────────────────────────────────────────────────────────────
BACKUP=''
PKG=''
GH_TOKEN="${UI3344_GH_TOKEN:-}"
ZONE_ID="${UI3344_ZONE_ID:-}"
CF_TOKEN="${UI3344_CF_TOKEN:-}"
DOMAIN="${UI3344_DOMAIN:-}"
PANEL_PORT=''
PANEL_USER=''
PANEL_PASS=''
PANEL_PATH=''
DNS_MODE='auto'          # auto | off
FROM_REPO=0
DO_EXPORT=0
DO_VERIFY=0
DRY_RUN=0
FORCE=0
INSTALLER=''

# ── 输出 ────────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_0=$'\033[0m'
else
    C_R=''; C_G=''; C_Y=''; C_B=''; C_0=''
fi
_ts() { date '+%H:%M:%S'; }
info() { printf '%s[%s] [信息]%s %s\n' "$C_B" "$(_ts)" "$C_0" "$*"; }
ok()   { printf '%s[%s] [完成]%s %s\n' "$C_G" "$(_ts)" "$C_0" "$*"; }
warn() { printf '%s[%s] [注意]%s %s\n' "$C_Y" "$(_ts)" "$C_0" "$*" >&2; }
err()  { printf '%s[%s] [错误]%s %s\n' "$C_R" "$(_ts)" "$C_0" "$*" >&2; }
die()  { err "$*"; exit 1; }
step() { printf '\n%s==> %s%s\n' "$C_B" "$*" "$C_0"; }

trap 'die "第 $LINENO 行执行失败（退出码 $?）"' ERR

usage() {
    cat <<'EOF'
ui3344-restore.sh —— 雷电面板一键导出/还原

用法:
  bash ui3344-restore.sh --export [--out FILE]        打包当前面板状态
  bash ui3344-restore.sh --backup FILE                从状态包还原（会装面板+导库+修IP+验证）
  bash ui3344-restore.sh --verify                     只体检，不改任何东西

状态包内容:
  db/ui3344.db            面板数据库（入站、客户端、订阅路径、CF token 全在这）
  cert/<域名>/            面板与订阅的证书
  meta.env                导出时间、版本、域名、面板路径
  checksums.sha256        逐文件校验

常用参数:
  --backup <file>       状态包路径（.tar.gz）
  --export              导出当前状态（输出到 /root/ui3344-state-<时间>.tar.gz）
  --out <file>          --export 的输出路径
  --pkg <file>          本地安装包（离线场景）；缺省自动下载 v2.4
  --gh-token <token>    下载私有仓库安装包/状态包用的 GitHub token（或用 UI3344_GH_TOKEN）
  --from-repo           不指定本地状态包，直接从私有仓库 recovery/ 拉最新那份
  --port <n>            全新安装时的面板端口（无备份时使用）
  --username/--password 全新安装时的面板账号密码（无备份时使用）
  --web-base-path <p>   全新安装时的面板路径
  --domain <fqdn>       强制指定域名（缺省从数据库里读）
  --cf-token <token>    Cloudflare API Token（缺省从数据库读）
  --zone-id <id>        Cloudflare Zone ID（缺省自动按域名查）
  --dns auto|off        auto=自动把域名 A 记录改到本机公网 IP（默认 auto）
  --verify              还原后额外跑一遍完整体检
  --dry-run             只打印计划，不动系统
  --force               允许覆盖已存在的同版本安装
  -h, --help            本帮助

示例:
  # 旧机还能动的时候，先打包
  bash ui3344-restore.sh --export

  # 新机上一条命令还原
  UI3344_GH_TOKEN=ghp_xxx bash ui3344-restore.sh --backup ./ui3344-state-20261212-1319.tar.gz

  # 不换域名、只恢复面板
  bash ui3344-restore.sh --backup ./state.tar.gz --dns off

退出码:
  0 成功   1 参数/环境错误   2 安装失败   3 还原失败   4 验证未通过
EOF
}

# ─────────────────────────────────────────────────────────────────────────────
#  基础探测
# ─────────────────────────────────────────────────────────────────────────────
need_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]] || die '必须以 root 运行'; }

have() { command -v "$1" >/dev/null 2>&1; }

detect_installer() {
    local d
    for d in "$(dirname "$(readlink -f "$0")")" '/root' '/root/panel-deploy' "$PWD"; do
        if [[ -f "${d}/install-standalone.sh" ]]; then
            INSTALLER="${d}/install-standalone.sh"
            return 0
        fi
    done
    return 1
}

public_ip() {
    local ip=''
    local u
    for u in https://api.ipify.org https://ifconfig.me/ip https://ipinfo.io/ip; do
        ip="$(curl -4 -fsS --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]')" || true
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            printf '%s' "$ip"; return 0
        fi
    done
    return 1
}

service_active() { systemctl is-active --quiet "$SERVICE" 2>/dev/null; }

db_get() {
    [[ -f "$DB_FILE" ]] || return 1
    sqlite3 "$DB_FILE" "select value from settings where key='$1';" 2>/dev/null
}

db_set() {
    sqlite3 "$DB_FILE" "update settings set value='$(printf '%s' "$2" | sed "s/'/''/g")' where key='$1';"
}

ensure_sqlite() {
    have sqlite3 && return 0
    info '安装 sqlite3…'
    if have apt-get; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq sqlite3 >/dev/null 2>&1 || die 'sqlite3 安装失败'
    else
        die '缺少 sqlite3，请先安装'
    fi
}

ensure_python() {
    have python3 || die '缺少 python3（解析 JSON 用）'
}

# ─────────────────────────────────────────────────────────────────────────────
#  导出当前状态
# ─────────────────────────────────────────────────────────────────────────────
do_export() {
    need_root; ensure_sqlite
    [[ -f "$DB_FILE" ]] || die "找不到数据库：$DB_FILE（这台机器上没装面板？）"

    local out="${OUT_FILE:-}"
    if [[ -z "$out" ]]; then
        out="/root/ui3344-state-$(date +%Y%m%d-%H%M).tar.gz"
    fi
    [[ -e "$out" ]] && [[ "$FORCE" -ne 1 ]] && die "输出文件已存在：$out（加 --force 覆盖）"

    local domain webport webpath subpath
    domain="$(db_get subDomain || true)"
    webport="$(db_get webPort || true)"
    webpath="$(db_get webBasePath || true)"
    subpath="$(db_get subPath || true)"

    local work; work="$(mktemp -d)"
    mkdir -p "$work/db" "$work/cert"

    info '停服务以保证数据库一致性…'
    systemctl stop "$SERVICE" 2>/dev/null || true
    # 把 WAL 合并进主库，否则导出的是半截数据
    if [[ -f "${DB_FILE}-wal" ]]; then
        sqlite3 "$DB_FILE" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null 2>&1 || true
    fi
    cp -f "$DB_FILE" "$work/db/ui3344.db"
    systemctl start "$SERVICE" 2>/dev/null || true

    ok "数据库：$(du -h "$work/db/ui3344.db" | cut -f1)"

    # 证书目录（按域名）
    if [[ -n "$domain" && -d "${CERT_ROOT}/${domain}" ]]; then
        cp -a "${CERT_ROOT}/${domain}" "$work/cert/" 2>/dev/null || true
        ok "证书：${CERT_ROOT}/${domain}"
    else
        warn "没找到证书目录 ${CERT_ROOT}/${domain:-<未知域名>}，还原时会自动自签"
    fi

    # 元信息
    {
        echo "FORMAT=1"
        echo "EXPORTED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        echo "HOSTNAME=$(hostname)"
        echo "PUBLIC_IP=$(public_ip || echo unknown)"
        echo "DOMAIN=${domain}"
        echo "WEB_PORT=${webport}"
        echo "WEB_BASE_PATH=${webpath}"
        echo "SUB_PATH=${subpath}"
        echo "PANEL_VERSION=$( $INSTALL_DIR/$PRODUCT -v 2>/dev/null | head -1 || echo unknown )"
        echo "DB_BYTES=$(stat -c%s "$work/db/ui3344.db" 2>/dev/null || echo 0)"
        echo "INBOUNDS=$(sqlite3 "$work/db/ui3344.db" 'select count(*) from inbounds;' 2>/dev/null || echo 0)"
        echo "CLIENTS=$(sqlite3 "$work/db/ui3344.db" 'select count(*) from clients;' 2>/dev/null || echo 0)"
    } > "$work/meta.env"

    if [[ -f "$RESULT_FILE" ]]; then
        cp -f "$RESULT_FILE" "$work/install-result.env" 2>/dev/null || true
    fi

    # 校验
    ( cd "$work" && find . -type f ! -name checksums.sha256 -print0 | sort -z | \
        xargs -0 sha256sum > checksums.sha256 )

    tar czf "$out" -C "$work" .
    chmod 600 "$out"

    ok "状态包已生成：$out（$(du -h "$out" | cut -f1)）"
    echo
    echo "  域名      : ${domain:-<无>}"
    echo "  面板端口  : ${webport:-<无>}"
    echo "  面板路径  : ${webpath:-<无>}"
    echo "  订阅路径  : ${subpath:-<无>}"
    echo "  入站数    : $(sqlite3 "$work/db/ui3344.db" 'select count(*) from inbounds;' 2>/dev/null || echo 0)"
    echo
    warn '这个包里含面板凭据、UUID、CF Token，权限已设 0600，别丢到公开网盘。'
}

# ─────────────────────────────────────────────────────────────────────────────
#  准备安装包
# ─────────────────────────────────────────────────────────────────────────────
resolve_pkg() {
    [[ -n "$PKG" ]] && { [[ -f "$PKG" ]] || die "本地安装包不存在：$PKG"; return 0; }

    if [[ -f /root/ui3344-linux-amd64.tar.gz ]] && [[ -f /root/ui3344-linux-amd64.tar.gz.sha256 ]]; then
        PKG='/root/ui3344-linux-amd64.tar.gz'
        info "复用已下载的安装包：$PKG"
        return 0
    fi

    [[ -n "$GH_TOKEN" ]] || die '下载私有仓库安装包需要 GitHub token：--gh-token 或 UI3344_GH_TOKEN（或用 --pkg 指定本地包）'

    info "下载 ${GH_REPO} ${GH_TAG} 安装包…"
    curl -fsSL --retry 3 --max-time 600 \
        -H "Authorization: token ${GH_TOKEN}" \
        -H 'Accept: application/octet-stream' \
        -o /root/ui3344-linux-amd64.tar.gz \
        "https://api.github.com/repos/${GH_REPO}/releases/assets/${GH_ASSET_PKG}" \
        || die '安装包下载失败'
    curl -fsSL --retry 3 --max-time 120 \
        -H "Authorization: token ${GH_TOKEN}" \
        -H 'Accept: application/octet-stream' \
        -o /root/ui3344-linux-amd64.tar.gz.sha256 \
        "https://api.github.com/repos/${GH_REPO}/releases/assets/${GH_ASSET_SHA}" \
        || die 'sha256 文件下载失败'
    PKG='/root/ui3344-linux-amd64.tar.gz'
    ok '安装包下载完成'
}

# ─────────────────────────────────────────────────────────────────────────────
#  安装面板
# ─────────────────────────────────────────────────────────────────────────────
install_panel() {
    if [[ -x "$INSTALL_DIR/$PRODUCT" ]] && service_active && [[ "$FORCE" -ne 1 ]]; then
        ok '面板已安装且在运行，跳过安装'
        return 0
    fi
    if [[ -x "$INSTALL_DIR/$PRODUCT" ]] && [[ "$FORCE" -ne 1 ]]; then
        warn '面板已安装但服务没在跑，尝试拉起'
        systemctl start "$SERVICE" 2>/dev/null || true
        sleep 3
        service_active && { ok '服务已拉起'; return 0; }
        warn '拉不起来，进入重新安装'
    fi

    detect_installer || die '找不到 install-standalone.sh（请与脚本放同一目录，或放到 /root）'
    resolve_pkg

    local -a args=(--pkg "$PKG" --port "${PANEL_PORT:-33441}")
    [[ -f /root/ui3344-linux-amd64.tar.gz.sha256 ]] && \
        args+=(--sha256 /root/ui3344-linux-amd64.tar.gz.sha256)
    [[ -n "$PANEL_USER" ]] && args+=(--username "$PANEL_USER")
    [[ -n "$PANEL_PASS" ]] && args+=(--password "$PANEL_PASS")
    [[ -n "$PANEL_PATH" ]] && args+=(--web-base-path "$PANEL_PATH")
    [[ "$DNS_MODE" == 'off' ]] && args+=(--ssl-mode off)

    info "执行安装：${INSTALLER} ${args[*]}"
    if ! bash "$INSTALLER" "${args[@]}" 2>&1 | tail -40; then
        die '面板安装脚本执行失败（看上面的输出）'
    fi

    service_active || die '安装后面板服务没起来'
    ok '面板安装完成'
}

# ─────────────────────────────────────────────────────────────────────────────
#  还原数据库 + 证书
# ─────────────────────────────────────────────────────────────────────────────
restore_db() {
    local pkg="$1"
    local work; work="$(mktemp -d)"
    step '解包状态包'
    tar xzf "$pkg" -C "$work" || die '状态包解压失败'

    if [[ -f "$work/checksums.sha256" ]]; then
        if ( cd "$work" && sha256sum -c checksums.sha256 >/dev/null 2>&1 ); then
            ok '校验和全部通过'
        else
            warn '校验和有不匹配（文件可能被改过），继续但请留意'
        fi
    fi

    [[ -f "$work/db/ui3344.db" ]] || die '状态包里没有 db/ui3344.db'

    local stamp; stamp="$(date +%Y%m%d-%H%M%S)"

    step '停服务并替换数据库'
    systemctl stop "$SERVICE" 2>/dev/null || true
    sleep 1

    if [[ -f "$DB_FILE" ]]; then
        cp -f "$DB_FILE" "${DB_FILE}.pre-restore-${stamp}"
        ok "现有库已备份：${DB_FILE}.pre-restore-${stamp}"
    fi

    # 关键：必须删 WAL/SHM，否则 SQLite 会回放旧 WAL，看起来"旧库没生效"
    rm -f "${DB_FILE}-wal" "${DB_FILE}-shm"

    cp -f "$work/db/ui3344.db" "$DB_FILE"
    chmod 600 "$DB_FILE"
    ok "数据库已还原（$(du -h "$DB_FILE" | cut -f1)）"

    # 证书
    step '还原证书'
    local d
    for d in "$work"/cert/*/; do
        [[ -d "$d" ]] || continue
        local name; name="$(basename "$d")"
        mkdir -p "${CERT_ROOT}/${name}"
        cp -a "${d}." "${CERT_ROOT}/${name}/"
        ok "证书 → ${CERT_ROOT}/${name}"
    done

    # 证书缺失则自签
    local domain; domain="$(sqlite3 "$DB_FILE" "select value from settings where key='subDomain';" 2>/dev/null || true)"
    if [[ -n "$domain" ]] && [[ ! -s "${CERT_ROOT}/${domain}/fullchain.pem" ]]; then
        warn "证书缺失，自签一份（CN/SAN=${domain}）"
        mkdir -p "${CERT_ROOT}/${domain}"
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
            -keyout "${CERT_ROOT}/${domain}/privkey.pem" \
            -out "${CERT_ROOT}/${domain}/fullchain.pem" -days 3650 \
            -subj "/CN=${domain}" -addext "subjectAltName=DNS:${domain}" >/dev/null 2>&1
        chmod 600 "${CERT_ROOT}/${domain}/privkey.pem"
        ok '自签证书已生成'
    fi

    # 修正 IP（库里常写死旧机 IP）
    step '修正数据库里的旧 IP'
    local old_ip new_ip
    new_ip="$(public_ip || true)"
    old_ip="$(python3 - "$DB_FILE" <<'PY' 2>/dev/null || true
import sqlite3, json, sys, re
db = sys.argv[1]
c = sqlite3.connect(db)
try:
    row = c.execute("select value from settings where key='domainConfig'").fetchone()
    if row and row[0]:
        cfg = json.loads(row[0])
        ip = cfg.get("ip") or ""
        if ip: print(ip); raise SystemExit
except Exception:
    pass
try:
    row = c.execute("select value from settings where key='clientDownloadBase'").fetchone()
    if row and row[0]:
        m = re.search(r"//([0-9.]+)", row[0])
        if m: print(m.group(1))
except Exception:
    pass
PY
)"
    if [[ -n "$new_ip" ]]; then
        if [[ -n "$old_ip" && "$old_ip" != "$new_ip" ]]; then
            sqlite3 "$DB_FILE" "update settings set value=replace(value,'${old_ip}','${new_ip}') where value like '%${old_ip}%';" 2>/dev/null || true
            ok "数据库内 IP：${old_ip} → ${new_ip}"
        else
            ok "数据库内 IP 无需修改（${old_ip:-无}）"
        fi
        # domainConfig 里的 ip 字段单独确认一次
        python3 - "$DB_FILE" "$new_ip" <<'PY' 2>/dev/null || true
import sqlite3, json, sys
db, new_ip = sys.argv[1], sys.argv[2]
c = sqlite3.connect(db)
row = c.execute("select value from settings where key='domainConfig'").fetchone()
if row and row[0]:
    try:
        cfg = json.loads(row[0])
    except Exception:
        raise SystemExit
    if cfg.get("ip") != new_ip:
        cfg["ip"] = new_ip
        c.execute("update settings set value=? where key='domainConfig'", (json.dumps(cfg, separators=(",", ":")),))
        c.commit()
PY
    else
        warn '取不到本机公网 IP，跳过 IP 修正（可用 --dns off 手动处理）'
    fi

    # 恢复凭证文件，并按数据库实际值修正（安装时用的是临时端口，容易误导）
    if [[ -f "$work/install-result.env" ]]; then
        cp -f "$work/install-result.env" "$RESULT_FILE" 2>/dev/null || true
        chmod 600 "$RESULT_FILE" 2>/dev/null || true
        local wp wb tip
        wp="$(sqlite3 "$DB_FILE" "select value from settings where key='webPort';" 2>/dev/null || true)"
        wb="$(sqlite3 "$DB_FILE" "select value from settings where key='webBasePath';" 2>/dev/null || true)"
        tip="${new_ip:-}"
        if [[ -n "$wp" ]]; then
            sed -i "s|^XUI_PANEL_PORT=.*|XUI_PANEL_PORT=${wp}|" "$RESULT_FILE" 2>/dev/null || true
        fi
        if [[ -n "$wb" ]]; then
            local wbc="${wb#/}"; wbc="${wbc%/}"
            sed -i "s|^XUI_WEB_BASE_PATH=.*|XUI_WEB_BASE_PATH=${wbc}|" "$RESULT_FILE" 2>/dev/null || true
        fi
        if [[ -n "$wp" && -n "$wb" ]]; then
            local access="https://${tip:-$(public_ip || echo 127.0.0.1)}:${wp}${wb}"
            sed -i "s|^XUI_ACCESS_URL=.*|XUI_ACCESS_URL=${access}|" "$RESULT_FILE" 2>/dev/null || true
            ok "凭据文件已按实际端口修正：${access}"
        fi
    fi

    rm -rf "$work"

    step '启动服务'
    systemctl start "$SERVICE"
    sleep 6
    service_active || { systemctl status "$SERVICE" --no-pager -l | tail -20; die '服务启动失败'; }
    ok '服务已启动'
}

# ─────────────────────────────────────────────────────────────────────────────
#  DNS 切换
# ─────────────────────────────────────────────────────────────────────────────
switch_dns() {
    [[ "$DNS_MODE" == 'off' ]] && { info 'DNS 切换已关闭（--dns off）'; return 0; }

    local domain="${DOMAIN:-$(db_get subDomain || true)}"
    [[ -n "$domain" ]] || { warn '库里没有域名，跳过 DNS'; return 0; }

    local token="${CF_TOKEN:-$(db_get cfApiToken || true)}"
    [[ -n "$token" ]] || { warn '没有 Cloudflare Token（--cf-token 或库里 cfApiToken），跳过 DNS'; return 0; }

    local ip; ip="$(public_ip || true)"
    [[ -n "$ip" ]] || { warn '取不到公网 IP，跳过 DNS'; return 0; }

    ensure_python
    step "Cloudflare DNS：${domain} → ${ip}"

    local zone="${ZONE_ID}"
    if [[ -z "$zone" ]]; then
        zone="$(curl -fsS --max-time 20 \
            -H "Authorization: Bearer ${token}" \
            "https://api.cloudflare.com/client/v4/zones?name=${domain#*.}" 2>/dev/null | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
    print(d["result"][0]["id"] if d.get("result") else "")
except Exception:
    print("")
' 2>/dev/null || true)"
    fi
    [[ -n "$zone" ]] || { warn '查不到 Zone ID，跳过 DNS（可用 --zone-id 指定）'; return 0; }

    local rid; rid="$(curl -fsS --max-time 20 \
        -H "Authorization: Bearer ${token}" \
        "https://api.cloudflare.com/client/v4/zones/${zone}/dns_records?type=A&name=${domain}" 2>/dev/null | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
    print(d["result"][0]["id"] if d.get("result") else "")
except Exception:
    print("")
' 2>/dev/null || true)"

    if [[ -z "$rid" ]]; then
        warn "没找到 ${domain} 的 A 记录，跳过（需要先在 CF 建记录）"
        return 0
    fi

    local resp; resp="$(curl -fsS --max-time 20 -X PATCH \
        -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
        --data "{\"type\":\"A\",\"name\":\"${domain}\",\"content\":\"${ip}\",\"proxied\":true,\"ttl\":1}" \
        "https://api.cloudflare.com/client/v4/zones/${zone}/dns_records/${rid}" 2>/dev/null || true)"

    if printf '%s' "$resp" | grep -q '"success":true'; then
        ok "DNS 已指向 ${ip}（proxied）"
        # 轮询公网解析
        local i
        for i in 1 2 3 4 5 6; do
            sleep 5
            if curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
                "https://${domain}:${WEB_PORT_EFFECTIVE:-8443}${WEB_PATH_EFFECTIVE:-/}" 2>/dev/null | grep -qE '^(200|301|302)$'; then
                ok '域名入口已可访问'
                return 0
            fi
            info "等待解析生效…（${i}/6）"
        done
        warn '域名暂未返回 200，可能还在生效，稍后手动访问确认'
    else
        warn "DNS PATCH 失败：${resp:0:200}"
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
#  体检
# ─────────────────────────────────────────────────────────────────────────────
verify() {
    ensure_sqlite
    local pass=0 fail=0 r=0
    local -a report=()

    _chk() { # 名称 结果(0/1) 说明
        if [[ "$2" -eq 0 ]]; then
            report+=("  [PASS] $1 —— $3"); pass=$((pass+1))
        else
            report+=("  [FAIL] $1 —— $3"); fail=$((fail+1))
        fi
    }

    step '体检'

    service_active || r=1
    _chk '服务运行' "$r" "$(systemctl is-active "$SERVICE" 2>/dev/null || echo unknown)"

    local port path domain
    port="$(db_get webPort || true)"; port="${port:-33441}"
    path="$(db_get webBasePath || true)"; path="${path:-/}"
    domain="$(db_get subDomain || true)"
    WEB_PORT_EFFECTIVE="$port"; WEB_PATH_EFFECTIVE="$path"

    local code
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 \
        "https://127.0.0.1:${port}${path}" 2>/dev/null || echo 000)"
    r=0; [[ "$code" == '200' ]] || r=1
    _chk '面板 HTTPS' "$r" "端口 ${port} 路径 ${path} → ${code}"

    local subpath subsize=0 subid=''
    subpath="$(db_get subPath || true)"
    subid="$(sqlite3 "$DB_FILE" "select sub_id from clients where sub_id<>'' limit 1;" 2>/dev/null || true)"
    if [[ -n "$subpath" && -n "$domain" && -n "$subid" ]]; then
        subsize="$(curl -sk -o /tmp/_verify_sub -w '%{size_download}' --max-time 10 \
            -H "Host: ${domain}" "https://127.0.0.1:2096${subpath}${subid}" 2>/dev/null || echo 0)"
        subsize="${subsize:-0}"
    fi
    r=0; [[ "$subsize" -gt 100 ]] || r=1
    _chk '订阅输出' "$r" "${subsize} 字节（${subpath:-无}${subid}）"

    local n; n="$(sqlite3 "$DB_FILE" "select count(*) from inbounds where enable=1;" 2>/dev/null || echo 0)"
    n="${n:-0}"
    r=0; [[ "$n" -gt 0 ]] || r=1
    _chk '启用入站' "$r" "${n} 个"

    local c; c="$(sqlite3 "$DB_FILE" "select count(*) from clients;" 2>/dev/null || echo 0)"
    c="${c:-0}"
    r=0; [[ "$c" -gt 0 ]] || r=1
    _chk '客户端记录' "$r" "${c} 条"

    local sid; sid="$(sqlite3 "$DB_FILE" "select sub_id from clients limit 1;" 2>/dev/null || true)"
    r=0; [[ -n "$sid" ]] || r=1
    _chk 'subId 可读' "$r" "${sid:-无}"

    printf '%s\n' "${report[@]}"
    echo
    if [[ "$fail" -eq 0 ]]; then
        ok "体检通过：${pass} 项"
        return 0
    else
        err "体检未通过：${pass} 通过 / ${fail} 失败"
        return 4
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
#  参数解析
# ─────────────────────────────────────────────────────────────────────────────
parse_args() {
    local action=''
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --backup)      BACKUP="${2:?}"; shift 2 ;;
            --export)      DO_EXPORT=1; shift ;;
            --out)         OUT_FILE="${2:?}"; shift 2 ;;
            --pkg)         PKG="${2:?}"; shift 2 ;;
            --gh-token)    GH_TOKEN="${2:?}"; shift 2 ;;
            --from-repo)   FROM_REPO=1; shift ;;
            --port)        PANEL_PORT="${2:?}"; shift 2 ;;
            --username)    PANEL_USER="${2:?}"; shift 2 ;;
            --password)    PANEL_PASS="${2:?}"; shift 2 ;;
            --web-base-path) PANEL_PATH="${2:?}"; shift 2 ;;
            --domain)      DOMAIN="${2:?}"; shift 2 ;;
            --cf-token)    CF_TOKEN="${2:?}"; shift 2 ;;
            --zone-id)     ZONE_ID="${2:?}"; shift 2 ;;
            --dns)         DNS_MODE="${2:?}"; shift 2 ;;
            --verify)      DO_VERIFY=1; shift ;;
            --dry-run)     DRY_RUN=1; shift ;;
            --force)       FORCE=1; shift ;;
            -h|--help)     usage; exit 0 ;;
            *) die "未知参数：$1（用 --help 看用法）" ;;
        esac
    done

    case "$DNS_MODE" in auto|off) ;; *) die '--dns 只支持 auto / off' ;; esac

    if [[ "$DO_EXPORT" -eq 0 && -z "$BACKUP" && "$DO_VERIFY" -eq 0 && "$FROM_REPO" -eq 0 ]]; then
        usage; exit 1
    fi
    if [[ -n "$BACKUP" && ! -f "$BACKUP" ]]; then
        die "状态包不存在：$BACKUP"
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
#  主流程
# ─────────────────────────────────────────────────────────────────────────────
main() {
    parse_args "$@"
    need_root

    echo "=== ${SCRIPT_NAME} v${SCRIPT_VERSION} ==="
    echo "主机：$(hostname)  时间：$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo

    if [[ "$DO_EXPORT" -eq 1 ]]; then
        [[ "$DRY_RUN" -eq 1 ]] && { info '[dry-run] 将导出状态包'; exit 0; }
        do_export
        exit 0
    fi

    # 只有「单纯体检」才走这里；--from-repo / --backup 要往下走还原流程
    if [[ "$DO_VERIFY" -eq 1 && -z "$BACKUP" && "$FROM_REPO" -eq 0 ]]; then
        local vrc=0
        verify || vrc=$?
        exit "$vrc"
    fi

    # --from-repo：从私有仓库拉状态包
    if [[ "$FROM_REPO" -eq 1 && -z "$BACKUP" ]]; then
        [[ -n "$GH_TOKEN" ]] || die '--from-repo 需要 GitHub token：--gh-token 或 UI3344_GH_TOKEN'
        ensure_python
        BACKUP='/root/ui3344-state-from-repo.tar.gz'
        step "从私有仓库拉状态包：${STATE_REPO}/${STATE_PATH}"
        if ! curl -fsSL --retry 2 --max-time 180 \
                -H "Authorization: token ${GH_TOKEN}" \
                -H 'Accept: application/vnd.github.raw' \
                -o "$BACKUP" \
                "https://api.github.com/repos/${STATE_REPO}/contents/${STATE_PATH}?ref=main"; then
            die '状态包下载失败（检查 token 权限，或仓库路径不对）'
        fi
        ok "状态包已下载：$BACKUP（$(du -h "$BACKUP" | cut -f1)）"
        tar tzf "$BACKUP" >/dev/null 2>&1 || die '下载到的文件不是合法 tar.gz'
        ok '状态包格式校验通过'
    fi

    # 还原流程
    step '0/6 环境检查'
    [[ -f /etc/os-release ]] && . /etc/os-release && info "系统：${PRETTY_NAME:-未知}"
    info "架构：$(uname -m)  内存：$(free -m | awk 'NR==2{print $2}')MB  磁盘可用：$(df -h / | awk 'NR==2{print $4}')"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo
        info '[dry-run] 计划：'
        echo "  1) $( [[ -x "$INSTALL_DIR/$PRODUCT" ]] && echo '面板已装，跳过安装' || echo '安装 ui3344' )"
        echo "  2) 从 $BACKUP 还原数据库与证书"
        echo "  3) 修正库内 IP 为本机公网 IP"
        echo "  4) 启动服务"
        echo "  5) DNS 模式：$DNS_MODE"
        echo "  6) $( [[ "$DO_VERIFY" -eq 1 ]] && echo '跑体检' || echo '不跑体检' )"
        exit 0
    fi

    ensure_sqlite; ensure_python

    step '1/6 安装面板'
    install_panel

    step '2/6 还原数据库与证书'
    restore_db "$BACKUP"

    step '3/6 读取还原后的配置'
    local domain port path subpath
    domain="$(db_get subDomain || true)"
    port="$(db_get webPort || true)"
    path="$(db_get webBasePath || true)"
    subpath="$(db_get subPath || true)"
    WEB_PORT_EFFECTIVE="${port:-8443}"
    WEB_PATH_EFFECTIVE="${path:-/}"
    echo "  域名：${domain:-<无>}"
    echo "  端口：${WEB_PORT_EFFECTIVE}"
    echo "  路径：${WEB_PATH_EFFECTIVE}"
    echo "  订阅：${subpath:-<无>}"

    step '4/6 校验证书'
    if [[ -n "$domain" && -s "${CERT_ROOT}/${domain}/fullchain.pem" ]]; then
        openssl x509 -in "${CERT_ROOT}/${domain}/fullchain.pem" -noout -subject -dates 2>/dev/null | sed 's/^/  /'
        ok '证书就位'
    else
        warn '证书缺失（面板可能仍可 HTTP 访问）'
    fi

    step '5/6 DNS'
    switch_dns

    step '6/6 验证'
    if ! verify; then
        warn '体检有失败项，请看上面清单'
        [[ "$DO_VERIFY" -eq 1 ]] && exit 4
    fi

    echo
    ok '还原完成'
    echo
    local sid_full; sid_full="$(sqlite3 "$DB_FILE" "select sub_id from clients limit 1;" 2>/dev/null || true)"
    echo "  面板入口 : https://${domain:-<域名>}:${WEB_PORT_EFFECTIVE}${WEB_PATH_EFFECTIVE}"
    echo "  订阅地址 : https://${domain:-<域名>}:2096${subpath:-<订阅路径>}${sid_full}"
    echo "  凭据文件 : ${RESULT_FILE}"
    [[ -f "$RESULT_FILE" ]] && { echo; sed 's/^/  /' "$RESULT_FILE"; }
    echo
    info "回滚：把 ${DB_FILE}.pre-restore-* 覆盖回 ${DB_FILE}（先 systemctl stop ${SERVICE} 并删 -wal/-shm）"
}

main "$@"
