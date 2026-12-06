#!/bin/sh
# 天翼云电脑控制中心 · OpenWrt 一键安装脚本
# 用法: sh -c "$(wget -4 -qO- https://raw.githubusercontent.com/likz0421/ctyun-dashboard-rs/main/openwrt/install.sh)"
#
# 自动识别：CPU 架构 / 设备型号 / 内存 / 存储 / 系统版本 / 包管理器
# 自动探测：网络环境 / 下载源 / 端口占用
# 自动适配：架构选二进制、端口冲突规避、下载源择优、低资源告警

# 不使用 set -e：这是一键脚本，任何可选命令（uci / nftables / 重启服务）返回非 0
# 都不应让整个安装中断。真正致命的步骤（架构不支持、下载失败、MD5 不符）已经显式 exit 1。
set +e

REPO="likz0421/ctyun-dashboard-rs"
BRANCH="main"
BASE="https://raw.githubusercontent.com/${REPO}/${BRANCH}/openwrt"
RELEASE="https://github.com/${REPO}/releases/latest/download"

INST_BIN="/usr/bin/ctyun-dashboard"
CONF_DIR="/etc/ctyun-dashboard"
DATA_DIR="/var/lib/ctyun-dashboard"
INIT="/etc/init.d/ctyun-dashboard"
PORT="8571"

log()  { echo "[ctyun] $*"; }
err()  { echo "[ctyun][错误] $*" >&2; }
warn() { echo "[ctyun][警告] $*" >&2; }
line() { echo "--------------------------------------------"; }

# ============================================================
# 1. 设备识别
# ============================================================
line
log "开始设备识别 ..."

# CPU 架构（决定下载哪个二进制）
ARCH_RAW="$(uname -m 2>/dev/null | tr '[:upper:]' '[:lower:]')"
case "$ARCH_RAW" in
  x86_64|amd64)         ARCH="x86_64-musl" ;;
  aarch64|armv8*|arm64) ARCH="aarch64-musl" ;;
  armv7l|armv7|armhf)   ARCH="armv7-musl" ;;
  *)                    ARCH="" ;;
esac

# 设备型号：优先 device-tree model，其次 OpenWrt board/description，最后 hostname
DEV_MODEL=""
[ -r /proc/device-tree/model ] && DEV_MODEL="$(tr -d '\000' </proc/device-tree/model 2>/dev/null)"
if [ -z "$DEV_MODEL" ] && [ -r /etc/openwrt_release ]; then
  DEV_MODEL="$(. /etc/openwrt_release 2>/dev/null; echo "${DISTRIB_DESCRIPTION:-$BOARD_NAME}")"
fi
[ -z "$DEV_MODEL" ] && DEV_MODEL="$(uname -n 2>/dev/null)"

# 系统版本
SYS_VER="unknown"
if [ -r /etc/openwrt_release ]; then
  SYS_VER="$(. /etc/openwrt_release 2>/dev/null; echo "${DISTRIB_RELEASE:-${DISTRIB_DESCRIPTION:-openwrt}}")"
elif [ -r /etc/os-release ]; then
  SYS_VER="$(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")"
fi

# 内存总量（KB -> MB）
MEM_KB="$(awk '/MemTotal/{print $2;exit}' /proc/meminfo 2>/dev/null)"
MEM_MB="$(( ${MEM_KB:-0} / 1024 ))"

# 存储可用（KB -> MB，根分区）
FREE_KB="$(df -k / 2>/dev/null | awk 'NR==2{print $4}')"
FREE_MB="$(( ${FREE_KB:-0} / 1024 ))"

# 包管理器
if command -v opkg >/dev/null 2>&1; then PKG="opkg"
elif command -v apk >/dev/null 2>&1; then PKG="apk"
else PKG="none"; fi

log "设备型号   : ${DEV_MODEL}"
log "CPU 架构   : ${ARCH_RAW} -> ${ARCH:-不支持}"
log "系统版本   : ${SYS_VER}"
log "内存       : ${MEM_MB} MB"
log "存储可用   : ${FREE_MB} MB"
log "包管理器   : ${PKG}"

if [ -z "$ARCH" ]; then
  err "不支持的 CPU 架构: ${ARCH_RAW}"
  err "请到 https://github.com/${REPO}/releases 手动下载，或源码编译（见 openwrt/README.md）"
  exit 1
fi

# 资源告警（不阻断）
[ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 64 ]  && warn "内存仅 ${MEM_MB}MB，建议减少并发保活或增加 swap"
[ "$FREE_MB" -gt 0 ] && [ "$FREE_MB" -lt 20 ] && warn "存储仅剩 ${FREE_MB}MB，二进制约 7-9MB，请先清理空间"

# ============================================================
# 2. 网络环境探测
# ============================================================
line
log "开始网络环境探测 ..."

LAN_IP="$(uci get network.lan.ipaddr 2>/dev/null | awk -F'/' '{print $1}')"
[ -z "$LAN_IP" ] && LAN_IP="$(ip -4 addr show br-lan 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)"
[ -z "$LAN_IP" ] && LAN_IP="路由器IP"

GW="$(ip route 2>/dev/null | awk '/^default/{print $3;exit}')"
DNS="$(awk '/^nameserver/{print $2;exit}' /etc/resolv.conf 2>/dev/null)"

PROXY_ENV="$(env 2>/dev/null | grep -iE '^(http|https|all)_proxy=' | head -1)"
[ -n "$PROXY_ENV" ] && log "检测到代理环境变量: ${PROXY_ENV}"

# 外网连通性：不做主动探测。
# 原因：弱网/DNS 异常时 curl/wget（尤其 busybox wget 无超时）可能无限挂起，
# 而这个结果并未被任何逻辑使用——下载器自带多源回退与超时，能下就是通。
if command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1; then
  log "下载工具   : 就绪（下载阶段自动多源择优，不做预探测以免弱网卡住）"
else
  err "未找到 curl 或 wget，无法下载二进制"; exit 1
fi

# 端口占用：被占则顺延
port_in_use() {
  P="$1"
  if command -v netstat >/dev/null 2>&1; then
    netstat -tln 2>/dev/null | grep -q ":${P} "
  elif [ -r /proc/net/tcp ]; then
    HEX=$(printf '%04X' "$P")
    awk -v h=":${HEX}" 'NR>1 && $2 ~ h"$" {found=1} END{exit !found}' /proc/net/tcp 2>/dev/null
  else
    return 1
  fi
}
if port_in_use "$PORT"; then
  # 关键：占用者很可能就是本服务自己（重装场景）。先确认健康检查，能通就沿用原端口。
  if curl -fsS --max-time 3 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
    log "端口 ${PORT} 已被本服务自身占用，沿用该端口（不误改端口）"
  else
    # 检查占用者是不是 ctyun-dashboard 进程
    OWNER="$(ps -w 2>/dev/null | grep '[c]tyun-dashboard' | awk '{print $1}' | head -1)"
    if [ -n "$OWNER" ]; then
      warn "端口 ${PORT} 被本服务旧进程 (PID ${OWNER}) 占用，将先停止再复用"
      kill "$OWNER" 2>/dev/null || true
      sleep 1
    fi
    if port_in_use "$PORT"; then
      warn "端口 ${PORT} 仍被其他程序占用，自动寻找空闲端口 ..."
      P=$PORT
      while port_in_use "$P" && [ "$P" -lt $((PORT+20)) ]; do P=$((P+1)); done
      if port_in_use "$P"; then err "8571-8591 端口均被占用，请手动指定"; exit 1; fi
      PORT="$P"
      log "已自动改用端口: ${PORT}"
    fi
  fi
fi

log "LAN 地址   : ${LAN_IP}"
log "默认网关   : ${GW:-未获取}"
log "DNS        : ${DNS:-未获取}"
log "服务端口   : ${PORT}（可用）"

# ============================================================
# 3. 下载器（多源回退 + 进度显示 + 大小校验）
# ============================================================
# 二进制正常 6-9MB；小于 1MB 基本是 404 页面/错误响应，直接判失败
MIN_SIZE=1048576

download() {
  url="$1" out="$2"
  rm -f "$out"
  if command -v curl >/dev/null 2>&1; then
    # 注意：--progress-bar 的进度输出到 stderr，绝不能 2>/dev/null 吞掉，
    # 否则用户看到的就是长时间"卡住无反应"。--fail 让 404 直接失败，-L 跟随跳转。
    curl -4 -fL --connect-timeout 10 --max-time 120 --progress-bar -o "$out" "$url"
  elif command -v wget >/dev/null 2>&1; then
    # busybox wget 无进度条：用后台点阵模拟，每 3 秒一个点，让用户知道还在下载
    (
      wget -4 --no-check-certificate --timeout=15 --tries=1 -O "$out" "$url" 2>/dev/null &
      WPID=$!
      while kill -0 "$WPID" 2>/dev/null; do printf "."; sleep 3; done
      printf "\n"
      wait "$WPID"
    )
  else
    return 1
  fi
}

# 下载并校验：返回 0 仅当文件存在且大小达标
fetch_bin() {
  url="$1" out="$2"
  download "$url" "$out" || return 1
  [ -f "$out" ] || return 1
  sz=$(wc -c < "$out" 2>/dev/null)
  if [ "${sz:-0}" -lt "$MIN_SIZE" ]; then
    # 看下是不是 HTML 错误页
    head -c 200 "$out" 2>/dev/null | grep -qiE '<html|<!DOCTYPE|404: Not Found' && \
      log "  (返回内容不是二进制，已跳过)"
    rm -f "$out"
    return 1
  fi
  log "  下载完成: $(( sz / 1024 )) KB"
  return 0
}

line
log "下载二进制 (${ARCH}, 约 7-9MB，请稍候) ..."
TMP="/tmp/ctyun-dashboard-$$.bin"
OK=0

# 下载源优先级：Release(CDN) > raw 分支 > 多个镜像（镜像始终作为后备）
SOURCES="
${RELEASE}/ctyun-dashboard-${ARCH}
${BASE}/bin/ctyun-dashboard-${ARCH}
https://ghproxy.net/https://github.com/${REPO}/releases/latest/download/ctyun-dashboard-${ARCH}
https://ghfast.top/https://github.com/${REPO}/releases/latest/download/ctyun-dashboard-${ARCH}
https://gh-proxy.com/https://github.com/${REPO}/releases/latest/download/ctyun-dashboard-${ARCH}
"
i=0
for src in ${SOURCES}; do
  i=$((i+1))
  log "[${i}] ${src}"
  if fetch_bin "$src" "$TMP"; then OK=1; break; fi
  log "  源 ${i} 失败，切换下一个 ..."
done
[ "$OK" = "1" ] || { err "所有下载源均失败。可手动下载后上传，或:\n  wget -4 -O /usr/bin/ctyun-dashboard ${BASE}/bin/ctyun-dashboard-${ARCH}"; rm -f "$TMP"; exit 1; }

# ============================================================
# 4. MD5 完整性校验
# ============================================================
log "校验文件完整性 ..."
REMOTE_MD5=""
for src in "${RELEASE}/ctyun-dashboard-${ARCH}.md5" "${BASE}/bin/ctyun-dashboard-${ARCH}.md5"; do
  if download "$src" "/tmp/ctyun-$$.md5" 2>/dev/null; then
    REMOTE_MD5="$(awk '{print $1}' /tmp/ctyun-$$.md5 | head -1)"
    break
  fi
done
if [ -n "$REMOTE_MD5" ]; then
  LOCAL_MD5="$(md5sum "$TMP" 2>/dev/null | awk '{print $1}')"
  [ "$LOCAL_MD5" = "$REMOTE_MD5" ] || { err "MD5 校验失败 (本地=${LOCAL_MD5} 远程=${REMOTE_MD5})"; rm -f "$TMP"; exit 1; }
  log "MD5 校验通过"
else
  warn "未找到 MD5 校验文件，跳过校验"
fi

# ============================================================
# 5. 安装二进制 + 目录
# ============================================================
log "安装主程序到 ${INST_BIN} ..."
chmod +x "$TMP"
mv -f "$TMP" "$INST_BIN"
mkdir -p "$CONF_DIR" "$DATA_DIR"

# ============================================================
# 5.5 免登录默认配置（OpenWrt 本地服务）
#   LuCI 页面本身受 OpenWrt 系统登录保护，无需应用层二次鉴权。
#   后端 auth_required=false 时 auth_is_open() 放行所有 API，
#   status.js 读到 false 直接以 admin 进入、不再显示登录卡片。
#   AppConfig/Settings 均为 #[serde(default)]，其余字段自动补默认值。
# ============================================================
CFG_FILE="$DATA_DIR/app_config.json"
if [ ! -s "$CFG_FILE" ]; then
  cat > "$CFG_FILE" <<'CTYUN_CFG'
{"settings":{"auth_required":false}}
CTYUN_CFG
  log "已写入免登录默认配置（本地服务）"
elif grep -q '"auth_required"' "$CFG_FILE"; then
  sed -i 's/"auth_required"[[:space:]]*:[[:space:]]*true/"auth_required": false/g' "$CFG_FILE"
  log "已将现有配置改为免登录（本地服务）"
else
  sed -i 's/"settings"[[:space:]]*:[[:space:]]*{/"settings":{"auth_required":false,/' "$CFG_FILE"
  log "已补充免登录配置（本地服务）"
fi

# ============================================================
# 6. procd 服务（自启 + 异常拉起）
# ============================================================
log "注册开机自启服务 ..."
cat > "$INIT" <<'EOF'
#!/bin/sh /etc/rc.common
START=95
STOP=10
USE_PROCD=1

start_service() {
  config_load ctyun_dashboard
  local enabled port data_dir
  config_get_bool enabled main enabled 1
  config_get port main port 8571
  config_get data_dir main data_dir /var/lib/ctyun-dashboard
  [ "$enabled" = "1" ] || return 0

  procd_open_instance
  procd_set_param command /usr/bin/ctyun-dashboard
  procd_set_param env CTYUN_DATA_DIR="$data_dir" CTYUN_PORT="$port"
  procd_set_param respawn ${respawn_threshold:-3600} ${respawn_timeout:-5} ${respawn_retry:-5}
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
EOF
chmod +x "$INIT"

mkdir -p /etc/config
if [ ! -f /etc/config/ctyun_dashboard ]; then
cat > /etc/config/ctyun_dashboard <<EOF
config main
	option enabled '1'
	option port '${PORT}'
	option data_dir '${DATA_DIR}'
EOF
else
  uci set ctyun_dashboard.main.port="${PORT}" 2>/dev/null
  uci set ctyun_dashboard.main.data_dir="${DATA_DIR}" 2>/dev/null
  uci commit ctyun_dashboard 2>/dev/null
fi

# ============================================================
# 7. 防火墙放行（fw3 / fw4 兼容）
# ============================================================
if command -v fw3 >/dev/null 2>&1; then
  if ! uci show firewall 2>/dev/null | grep -q "ctyun_dashboard"; then
    uci add firewall rule >/dev/null
    uci set firewall.@rule[-1].name='ctyun-dashboard'
    uci set firewall.@rule[-1].src='lan'
    uci set firewall.@rule[-1].dest_port="${PORT}"
    uci set firewall.@rule[-1].proto='tcp'
    uci set firewall.@rule[-1].target='ACCEPT'
    uci commit firewall >/dev/null 2>&1
    /etc/init.d/firewall restart >/dev/null 2>&1 || true
    log "防火墙已放行 LAN 端口 ${PORT}"
  fi
elif command -v fw4 >/dev/null 2>&1; then
  RULE_FILE="/etc/nftables.d/30-ctyun-dashboard.nft"
  mkdir -p /etc/nftables.d
  if [ ! -f "$RULE_FILE" ]; then
    cat > "$RULE_FILE" <<EOF
chain input {
  tcp dport ${PORT} ct state new accept
}
EOF
    log "已写入 nftables 放行规则（fw4）"
  fi
fi

# ============================================================
# 8. 安装 LuCI 插件（新旧两套都装，互不冲突，自动适配）
#    - 传统 Lua LuCI (OpenWrt ≤23.x)：controller/cbi/htm
#    - 现代 ucode/JS LuCI (24.10+/SNAPSHOT，apk 固件)：menu.d JSON + rpcd ACL + JS view
#    同一设备只会有一套生效；两个路径不同，不会互相覆盖。
# ============================================================
log "安装 LuCI 界面插件（兼容 Lua / ucode 两种 LuCI）..."

# --- 传统 Lua LuCI 文件：仅当设备真的装了 Lua runtime 时才下载 ---
# 新版 OpenWrt（apk/SNAPSHOT）的 LuCI 是 ucode/JS：/usr/lib/lua/luci 目录可能残留，
# 但没有 lua 解释器，下这些文件纯属白等（status.htm 在弱网下曾卡满 120 秒）。
# 无 runtime 直接跳过，把时间留给必须成功的 ucode 三件套。
HAS_LUA=0
command -v lua >/dev/null 2>&1 && HAS_LUA=1
if [ "$HAS_LUA" = "1" ]; then
  for f in \
    "luasrc/controller/ctyun_dashboard.lua:/usr/lib/lua/luci/controller/ctyun_dashboard.lua" \
    "luasrc/model/cbi/ctyun_dashboard.lua:/usr/lib/lua/luci/model/cbi/ctyun_dashboard.lua" \
    "luasrc/view/ctyun_dashboard/status.htm:/usr/lib/lua/luci/view/ctyun_dashboard/status.htm" \
    "root/usr/bin/ctyun-dashboard-ctl:/usr/bin/ctyun-dashboard-ctl"; do
    src="${f%%:*}"; dst="${f##*:}"
    mkdir -p "$(dirname "$dst")"
    if download "${BASE}/luci-app-ctyun-dashboard/${src}" "$dst" 2>/dev/null; then
      if head -c 100 "$dst" 2>/dev/null | grep -qiE '404: Not Found|<html|<!DOCTYPE'; then
        err "LuCI 文件内容异常（疑似 404）: ${src}"; rm -f "$dst"
      fi
    else
      warn "传统 LuCI 文件下载失败（不影响 ucode 界面）: ${src}"
    fi
  done
else
  log "设备无 Lua runtime，跳过传统 Lua 文件（仅用 ucode 原生视图）"
fi

# --- 现代 ucode/JS LuCI 三件套：全部内嵌写入，不依赖任何下载（关键，必须成功）---
# 新版 OpenWrt（apk/SNAPSHOT）没有 Lua 运行时，菜单只能靠 menu.d + JS view 注册。
mkdir -p /usr/share/luci/menu.d /usr/share/rpcd/acl.d /www/luci-static/resources/view/ctyun-dashboard

cat > /usr/share/luci/menu.d/luci-app-ctyun-dashboard.json <<'CTYUN_JSON'
{
  "admin/services/ctyun_dashboard": {
    "title": "天翼云电脑",
    "order": 60,
    "action": {
      "type": "view",
      "path": "ctyun-dashboard/status"
    }
  }
}
CTYUN_JSON

cat > /usr/share/rpcd/acl.d/luci-app-ctyun-dashboard.json <<'CTYUN_JSON'
{
  "luci-app-ctyun-dashboard": {
    "description": "Grant access to ctyun-dashboard LuCI page",
    "read": {
      "ubus": { "uci": ["*"] },
      "uci": ["ctyun_dashboard", "network"]
    },
    "write": {
      "ubus": { "uci": ["*"] },
      "uci": ["ctyun_dashboard"]
    }
  }
}
CTYUN_JSON

# JS 原生视图（~700 行）直接内嵌，弱网/raw 超时都不影响安装。
cat > /www/luci-static/resources/view/ctyun-dashboard/status.js <<'CTYUN_VIEW_JS'
'use strict';
'require view';
'require uci';

/*
 * 天翼云电脑控制中心 · LuCI 原生视图（完全用 LuCI 控件风格构建，非 iframe）
 * 直接 fetch 后端 API（Bearer token），后端需开启 CORS。
 * 只用原生 DOM API，不依赖 E()/H()/_() 等辅助函数，兼容所有 LuCI 版本。
 */
/* ============================================================
   全局状态（必须在 return 之前初始化：return 之后的 var 赋值不会执行）
   ============================================================ */
var CTX = {
	api: '', token: '', user: null, tab: 'dashboard',
	accounts: [], status: null, rewards: [], selected: '',
	poll: null, logPoll: null
};
var TABS = [
	['dashboard', '总览'], ['accounts', '云电脑'], ['tasks', '任务中心'],
	['rewards', '积分商城'], ['aitoken', 'Token 中心'], ['logs', '实时日志'], ['settings', '系统设置']
];

return view.extend({
	load: function () {
		return uci.load('ctyun_dashboard');
	},

	render: function () {
		var root = document.createElement('div');
		root.className = 'ctyun-app';
		root.appendChild(buildStyle());

		var port = uci.get('ctyun_dashboard', 'main', 'port') || '8571';
		var host = window.location.hostname || location.hostname;
		CTX.api = 'http://' + host + ':' + port;

		var main = document.createElement('div');
		main.id = 'ctyun-main';
		root.appendChild(main);

		// 异步启动：先判断登录态
		boot(main);
		return root;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});

/* ============================================================
   基础工具
   ============================================================ */
function el(tag, attrs, kids) {
	var e = document.createElement(tag);
	if (attrs) for (var k in attrs) {
		if (!Object.prototype.hasOwnProperty.call(attrs, k)) continue;
		var v = attrs[k];
		if (v === null || v === undefined) continue;
		if (k === 'class') e.className = v;
		else if (k === 'style') e.setAttribute('style', v);
		else if (k === 'html') e.innerHTML = v;
		else if (k.indexOf('on') === 0 && typeof v === 'function') e.addEventListener(k.slice(2), v);
		else if (v === true) e.setAttribute(k, k);
		else if (v !== false) e.setAttribute(k, v);
	}
	if (kids) {
		if (!Array.isArray(kids)) kids = [kids];
		for (var i = 0; i < kids.length; i++) {
			var c = kids[i];
			if (c === null || c === undefined || c === false) continue;
			e.appendChild(typeof c === 'string' || typeof c === 'number'
				? document.createTextNode(String(c)) : c);
		}
	}
	return e;
}
function clearNode(n) { while (n.firstChild) n.removeChild(n.firstChild); }
function esc(v) { return String(v == null ? '' : v).replace(/[&<>"']/g, function (c) {
	return ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c];
}); }
// 账号显示名：占位名回退手机号，并附加手机号后 4 位，避免多个账号同名分不清。
function ctyunAccLabel(a) {
	var name = String(a && a.name || '');
	var user = String(a && a.user || '');
	var base = (name && name !== '扫码账号') ? name : (user || '云电脑账号');
	var last4 = user.replace(/\s/g, '').slice(-4);
	if (!last4 || base.indexOf(user) >= 0 || base.indexOf(last4) >= 0) return esc(base);
	return esc(base) + ' · ' + esc(last4);
}
function token() {
	if (CTX.token) return CTX.token;
	try { return localStorage.getItem('ctyun_token') || ''; } catch (e) { return ''; }
}
function saveToken(t) {
	CTX.token = t;
	try { if (t) localStorage.setItem('ctyun_token', t); else localStorage.removeItem('ctyun_token'); } catch (e) {}
}
function num(v) { return Number(v || 0).toLocaleString('zh-CN'); }
// Token 数量可读化：20万 / 1.5万 / 1.02亿 / 999
function fmtToken(n) {
	var v = Number(n) || 0, neg = v < 0, a = Math.abs(v), s;
	if (a >= 1e8) s = (a / 1e8).toFixed(2).replace(/\.?0+$/, '') + '亿';
	else if (a >= 1e4) s = (a / 1e4).toFixed(1).replace(/\.0$/, '') + '万';
	else s = num(a);
	return (neg ? '-' : '') + s;
}

/* ============================================================
   API 封装
   ============================================================ */
async function api(path, opts) {
	opts = opts || {};
	opts.headers = opts.headers || {};
	var tk = token();
	if (tk) opts.headers['Authorization'] = 'Bearer ' + tk;
	if (opts.body && typeof opts.body !== 'string') {
		opts.headers['Content-Type'] = 'application/json';
		opts.body = JSON.stringify(opts.body);
	}
	var res;
	try { res = await fetch(CTX.api + path, opts); }
	catch (e) { throw new Error('无法连接后端服务（' + CTX.api + '），请确认服务已启动: ' + e.message); }
	var text = await res.text();
	var data; try { data = text ? JSON.parse(text) : null; } catch (e) { data = text; }
	if (!res.ok) {
		var emsg = (data && (data.error || data.message)) || ('请求失败 (' + res.status + ')');
		// 401 且确实已登录过才提示会话过期；登录接口自身返回的 401 是用户名/密码错误，原样显示。
		if (res.status === 401 && !opts.__login) { saveToken(''); emsg = '登录已过期，请重新登录'; }
		throw new Error(emsg);
	}
	return data;
}

/* ============================================================
   提示条（LuCI alert 风格）
   ============================================================ */
function notify(msg, type) {
	type = type || 'info';
	var host = document.getElementById('ctyun-notify');
	if (!host) {
		host = el('div', { id: 'ctyun-notify', style: 'position:fixed;top:8px;right:8px;z-index:9999;max-width:420px' });
		document.body.appendChild(host);
	}
	var cls = type === 'error' ? 'alert-danger' : type === 'success' ? 'alert-success' : 'alert-info';
	var box = el('div', { 'class': 'alert ' + cls, style: 'margin-bottom:6px;padding:8px 12px' }, msg);
	host.appendChild(box);
	setTimeout(function () { if (box.parentNode) box.parentNode.removeChild(box); }, 4000);
}

/* 主题化确认/输入弹窗：跟随 LuCI 深浅主题，替代浏览器原生 confirm/prompt */
function uiConfirm(title, desc, okText, inputLabel, defaultValue) {
	return new Promise(function (resolve) {
		var isPrompt = typeof inputLabel === 'string';
		var mask = el('div', { 'class': 'ctyun-confirm-mask' });
		var box = el('div', { 'class': 'ctyun-confirm-box cbi-section' });
		box.appendChild(el('h3', { style: 'margin:0 0 6px;font-size:16px' }, title || '确认操作'));
		if (desc) box.appendChild(el('p', { style: 'margin:0 0 12px;font-size:12px;opacity:.75;white-space:pre-line;line-height:1.6' }, desc));
		var input = null;
		if (isPrompt) {
			input = el('input', { 'class': 'cbi-input', type: 'text', value: defaultValue || '', style: 'width:100%;box-sizing:border-box;margin-bottom:12px' });
			box.appendChild(el('label', { style: 'display:block;font-size:11px;margin-bottom:4px;opacity:.8' }, inputLabel));
			box.appendChild(input);
		}
		var done = function (val) {
			if (mask.parentNode) mask.parentNode.removeChild(mask);
			resolve(val);
		};
		var okBtn = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, okText || '确定');
		var cancelBtn = el('button', { 'class': 'btn cbi-button', type: 'button', style: 'margin-left:8px' }, '取消');
		okBtn.addEventListener('click', function () { done(isPrompt ? (input && input.value ? input.value : null) : true); });
		cancelBtn.addEventListener('click', function () { done(null); });
		mask.addEventListener('click', function (e) { if (e.target === mask) done(null); });
		box.appendChild(el('div', { style: 'margin-top:6px' }, [okBtn, cancelBtn]));
		mask.appendChild(box);
		document.body.appendChild(mask);
		if (input) setTimeout(function () { input.focus(); }, 50);
	});
}

/* ============================================================
   登录页
   ============================================================ */
function renderLogin(main) {
	clearNode(main);
	stopPolls();
	var card = el('div', { 'class': 'cbi-section', style: 'max-width:420px;margin:40px auto' });
	card.appendChild(el('h3', { 'class': 'cbi-section-title' }, '云电脑控制中心 · 登录'));
	var inner = el('div', { style: 'padding:16px' });

	var u = el('input', { 'class': 'cbi-input', type: 'text', id: 'cty-u', placeholder: '用户名', autocomplete: 'username' });
	var p = el('input', { 'class': 'cbi-input', type: 'password', id: 'cty-p', placeholder: '密码', autocomplete: 'current-password' });
	inner.appendChild(field('用户名', u));
	inner.appendChild(field('密码', p));
	var btn = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '登录');
	btn.addEventListener('click', async function () {
		btn.disabled = true;
		try {
			var d = await api('/api/auth/login', { method: 'POST', __login: true, body: {
				username: u.value.trim(), password: p.value, remember: true
			} });
			saveToken(d.token || (d && d.data && d.data.token) || '');
			var me;
			try { me = await api('/api/auth/me'); } catch (e) { me = { username: u.value.trim(), role: 'user' }; }
			CTX.user = me;
			notify('登录成功', 'success');
			renderShell(main);
			refreshTab();
		} catch (e) { notify(e.message, 'error'); }
		finally { btn.disabled = false; }
	});
	p.addEventListener('keydown', function (e) { if (e.key === 'Enter') btn.click(); });
	inner.appendChild(el('div', { style: 'margin-top:12px' }, btn));
	card.appendChild(inner);
	main.appendChild(card);
}

function field(label, input) {
	return el('div', { 'class': 'cbi-value' }, [
		el('label', { 'class': 'cbi-value-title' }, label),
		el('div', { 'class': 'cbi-value-field' }, input)
	]);
}

/* ============================================================
   主框架：顶部栏 + Tab 导航 + 内容区
   ============================================================ */
function renderShell(main) {
	clearNode(main);
	stopPolls();
	var bar = el('div', { 'class': 'cbi-section', style: 'padding:10px 14px;margin-bottom:10px;display:flex;align-items:center;gap:12px;flex-wrap:wrap' });
	bar.appendChild(el('strong', { style: 'font-size:16px' }, '☁ 天翼云电脑控制中心'));
	bar.appendChild(el('span', { style: 'flex:1' }));
	var who = el('span', { style: 'color:#666;font-size:13px' },
		((CTX.user && CTX.user.username) || '用户') + (CTX.user && CTX.user.role === 'admin' ? '（管理员）' : ''));
	bar.appendChild(who);
	var out = el('button', { 'class': 'btn cbi-button', type: 'button' }, '退出');
	out.addEventListener('click', async function () {
		try { await api('/api/auth/logout', { method: 'POST' }); } catch (e) {}
		saveToken(''); CTX.user = null; renderLogin(main);
	});
	bar.appendChild(out);
	main.appendChild(bar);

	var nav = el('div', { 'class': 'tabs', style: 'margin-bottom:12px' });
	var ul = el('ul', { 'class': 'nav nav-tabs', style: 'display:flex;gap:4px;flex-wrap:wrap;list-style:none;margin:0;padding:0' });
	TABS.forEach(function (t) {
		var li = el('li', { 'data-tab': t[0] });
		var a = el('a', { href: '#', 'class': 'btn cbi-button' + (CTX.tab === t[0] ? ' cbi-button-action active' : '') }, t[1]);
		a.addEventListener('click', function (e) {
			e.preventDefault();
			CTX.tab = t[0];
			Array.prototype.forEach.call(ul.querySelectorAll('a'), function (x) { x.className = 'btn cbi-button'; });
			a.className = 'btn cbi-button cbi-button-action active';
			refreshTab();
		});
		li.appendChild(a); ul.appendChild(li);
	});
	nav.appendChild(ul);
	main.appendChild(nav);

	var content = el('div', { id: 'ctyun-content' });
	main.appendChild(content);
}

function refreshTab() {
	var c = document.getElementById('ctyun-content');
	if (!c) return;
	stopPolls();
	switch (CTX.tab) {
		case 'dashboard': viewDashboard(c); break;
		case 'accounts': viewAccounts(c); break;
		case 'tasks': viewTasks(c); break;
		case 'rewards': viewRewards(c); break;
		case 'aitoken': viewAitoken(c); break;
		case 'logs': viewLogs(c); break;
		case 'settings': viewSettings(c); break;
	}
}

function stopPolls() {
	if (CTX.poll) { clearInterval(CTX.poll); CTX.poll = null; }
	if (CTX.logPoll) { clearInterval(CTX.logPoll); CTX.logPoll = null; }
	if (CTX.qrPoll) { clearInterval(CTX.qrPoll); CTX.qrPoll = null; }
}

async function boot(main) {
	// 先查询鉴权模式：内网关闭鉴权时免登录，直接以管理员身份进入
	try {
		var cfg = await fetch(CTX.api + '/api/auth/config').then(function (r) { return r.ok ? r.json() : null; });
		if (cfg && cfg.auth_required === false) {
			CTX.user = { username: 'admin', role: 'admin' };
			renderShell(main);
			refreshTab();
			return;
		}
	} catch (e) {}
	var tk = token();
	if (tk) {
		try {
			CTX.user = await api('/api/auth/me');
			renderShell(main);
			refreshTab();
			return;
		} catch (e) { saveToken(''); }
	}
	renderLogin(main);
}

/* ============================================================
   总览
   ============================================================ */
async function viewDashboard(c) {
	clearNode(c);
	var sec = el('div', { 'class': 'cbi-section' });
	sec.appendChild(el('h3', { 'class': 'cbi-section-title' }, '运行总览'));
	var cards = el('div', { id: 'cty-cards', style: 'display:flex;gap:12px;flex-wrap:wrap;padding:12px' });
	sec.appendChild(cards);
	var tblHost = el('div', { id: 'cty-tasktbl', style: 'padding:0 12px 12px' });
	sec.appendChild(tblHost);
	// 版本与更新：紧凑小徽标条（能看见即可，不喧宾夺主）
	if (CTX.user && CTX.user.role === 'admin') {
		var verBox = el('div', { id: 'cty-verbox', style: 'margin:0 12px 12px;display:inline-flex;align-items:center;gap:8px;padding:5px 10px;border:1px solid rgba(128,128,128,.25);border-radius:999px;background:rgba(128,128,128,.06);flex-wrap:wrap' });
		var verBadge = el('span', { id: 'cty-ver-badge', style: 'font-size:10px;font-weight:700;padding:3px 8px;border-radius:999px;background:rgba(106,138,163,.18);color:#3f5f7d;white-space:nowrap' }, '版本');
		var verNum = el('strong', { id: 'cty-ver-num', style: 'font-size:11px;font-weight:700' }, 'v—');
		var verStatus = el('span', { id: 'cty-ver-status', style: 'font-size:10px;color:#888;white-space:nowrap' }, '正在检查更新…');
		var verCheck = el('button', { 'class': 'btn cbi-button', type: 'button', style: 'height:24px;padding:0 9px;font-size:10px' }, '检查更新');
		var verDo = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button', style: 'height:24px;padding:0 9px;font-size:10px;display:none' }, '立即升级');
		verBox.appendChild(verBadge);
		verBox.appendChild(verNum);
		verBox.appendChild(verStatus);
		verBox.appendChild(el('div', {}, [verCheck, verDo]));
		sec.insertBefore(verBox, cards);
		ctyunBindUpgrade(verStatus, verDo, verCheck, null, verBadge);
	}
	c.appendChild(sec);

	async function load() {
		try {
			var s = await api('/api/status');
			CTX.status = s;
			clearNode(cards);
			card(cards, '账号总数', s.accountsTotal, '#40916c');
			card(cards, '在线保活', s.onlineKeepAlive, '#2a9d8f');
			card(cards, '今日签到', s.signedToday, '#e9c46a');
			card(cards, '今日积分', num(s.totalEarnedPoints), '#e76f51');
			card(cards, '今日Token', '+' + fmtToken(s.tokenAddedToday), '#6a8aa3');
			renderTaskTable(tblHost, s.pointsDetails || [], s.currentTime);
		} catch (e) { notify(e.message, 'error'); }
	}
	load();
	CTX.poll = setInterval(load, 10000);
}

/* 升级检查/执行：供总览卡片与设置页共用 */
function ctyunBindUpgrade(statusEl, doEl, checkEl, infoEl, badgeEl) {
	function setBadge(text, bg, fg) {
		if (!badgeEl) return;
		badgeEl.textContent = text;
		badgeEl.style.background = bg;
		badgeEl.style.color = fg;
	}
	var aboutVer = document.getElementById('cty-about-ver');
	function render(r, manual) {
		var cur = r.current_version || '?';
		var lat = (r.latest_version || '').replace(/^v/, '') || '?';
		var numEl = document.getElementById('cty-ver-num');
		if (numEl) numEl.textContent = 'v' + cur;
		if (aboutVer) aboutVer.textContent = 'v' + cur;
		var showDo = false, text = '', cls = '#888';
		if (!r.reachable) { text = '暂时无法连接更新服务器'; showDo = false; setBadge('离线', '#f2f2f2', '#888'); }
		else if (r.update_available) { text = '发现新版本 v' + lat + '，点击升级'; showDo = true; cls = '#b45309'; setBadge('可升级', 'rgba(180,83,9,.15)', '#b45309'); }
		else {
			var byMd5 = r.method === 'md5' && r.local_md5 && r.remote_md5;
			text = byMd5 ? '已是最新版本（校验值一致）' : '已是最新版本';
			showDo = false; cls = '#2a9d8f'; setBadge('最新', 'rgba(47,125,91,.14)', '#2f7d5b');
		}
		if (statusEl) { statusEl.textContent = text; statusEl.style.color = cls; }
		if (infoEl) infoEl.textContent = (statusEl ? text : '') || '当前版本 v' + cur + ' · ' + text;
		if (doEl) doEl.style.display = showDo ? '' : 'none';
		if (manual) notify(text, r.reachable ? 'success' : 'warning');
	}
	function check(manual) {
		if (manual && statusEl) statusEl.textContent = '正在检查更新…';
		api('/api/upgrade/check').then(function (r) { render(r, manual); })
			.catch(function (e) { if (statusEl) statusEl.textContent = '检查更新失败'; if (manual) notify(e.message, 'error'); });
	}
	if (checkEl) checkEl.addEventListener('click', function () { check(true); });
	if (doEl) doEl.addEventListener('click', async function () {
		if (!await uiConfirm('确认在线升级', '账号与数据全部保留，升级后服务自动重启，请稍后刷新页面。', '立即升级')) return;
		doEl.disabled = true;
		if (statusEl) statusEl.textContent = '正在下载并安装新版本…';
		if (infoEl) infoEl.textContent = '正在下载并安装新版本…';
		api('/api/upgrade/do', { method: 'POST', body: {} }).then(function (r) {
			notify(r.message || '升级完成，正在重启', 'success');
			if (statusEl) statusEl.textContent = '升级完成，服务重启中…';
			if (infoEl) infoEl.textContent = '升级完成，服务重启中…';
			if (doEl) doEl.style.display = 'none';
			var n = 0;
			var tick = function () {
				n++;
				fetch('/health', { cache: 'no-store' }).then(function (resp) { if (resp.ok) { location.reload(); return; } }).catch(function () {});
				if (n < 60) setTimeout(tick, 1500); else notify('请稍后手动刷新页面', 'warning');
			};
			setTimeout(tick, 2500);
		}).catch(function (e) { doEl.disabled = false; if (statusEl) statusEl.textContent = '升级失败，请重试'; if (infoEl) infoEl.textContent = '升级失败，请重试'; notify(e.message, 'error'); });
	});
	check(false);
}

function card(host, label, value, color) {
	host.appendChild(el('div', { style: 'flex:1;min-width:120px;border:1px solid #ddd;border-radius:8px;padding:12px;text-align:center' }, [
		el('div', { style: 'font-size:26px;font-weight:600;color:' + color }, String(value)),
		el('div', { style: 'font-size:12px;color:#888;margin-top:4px' }, label)
	]));
}

function renderTaskTable(host, details, now) {
	clearNode(host);
	host.appendChild(el('h4', { style: 'margin:4px 0 8px' }, '今日任务完成情况'));
	if (!details.length) { host.appendChild(el('p', { style: 'color:#888' }, '暂无账号，请先在“云电脑”页添加账号。')); return; }
	var tbl = el('table', { 'class': 'table cbi-section-table', style: 'width:100%;border-collapse:collapse' });
	var head = el('tr', {}, [
		th('账号'), th('今日积分'), th('积分余额'), th('任务进度')
	]);
	tbl.appendChild(el('thead', {}, head));
	var body = el('tbody');
	details.forEach(function (d) {
		var tasks = el('div', { style: 'display:flex;flex-direction:column;gap:7px' });
		(d.tasks || []).forEach(function (t) {
			var prog = t.progress || '0/1';
			var pm = String(prog).match(/^(\d+)\/(\d+)$/);
			if (!t.completed && pm && Number(pm[2]) >= 600 && /使用1小时|挂机/.test(t.name || '')) {
				prog = Math.round(Number(pm[1]) / 60) + '/' + Math.round(Number(pm[2]) / 60) + ' 分钟';
			}
			var done = !!t.completed, pts = Number(t.points) || 0;
			var row = el('div', { style: 'display:flex;align-items:flex-start;gap:8px;padding:7px 9px;border-radius:8px;background:rgba(128,128,128,.07)' });
			row.appendChild(el('span', { style: 'width:18px;height:18px;flex:none;border-radius:50%;display:grid;place-items:center;font-size:11px;font-weight:700;color:' + (done ? '#2a9d8f' : '#999') + ';background:' + (done ? 'rgba(42,157,143,.15)' : 'rgba(128,128,128,.12)') }, done ? '✓' : '·'));
			var main = el('div', { style: 'flex:1;min-width:0' });
			var top = el('div', { style: 'display:flex;align-items:center;justify-content:space-between;gap:8px' });
			top.appendChild(el('strong', { style: 'font-size:12px;font-weight:600' }, esc(t.name || '')));
			top.appendChild(el('span', { style: 'font-size:10px;font-weight:700;padding:2px 7px;border-radius:20px;white-space:nowrap;color:' + (done ? '#2a9d8f' : '#999') + ';background:' + (done ? 'rgba(42,157,143,.14)' : 'rgba(128,128,128,.12)') }, done ? '+' + pts + ' 积分' : '待领 +' + pts));
			main.appendChild(top);
			if (done) {
				main.appendChild(el('div', { style: 'font-size:10px;color:#999;margin-top:3px' }, '达成 ' + esc(t.completedAt || '今日已达成')));
			} else {
				var pm2 = String(t.progress || '').match(/^(\d+)\/(\d+)$/);
				var pct = pm2 && Number(pm2[2]) > 0 ? Math.min(100, Math.round(Number(pm2[1]) / Number(pm2[2]) * 100)) : 0;
				main.appendChild(el('div', { style: 'height:3px;border-radius:3px;background:rgba(128,128,128,.18);margin-top:6px;overflow:hidden' }, [
					el('i', { style: 'display:block;height:100%;border-radius:3px;background:#5f86a8;width:' + pct + '%' })
				]));
				main.appendChild(el('div', { style: 'font-size:10px;color:#b45309;margin-top:3px' }, '进行中 · ' + prog));
			}
			row.appendChild(main);
			tasks.appendChild(row);
		});
		body.appendChild(el('tr', {}, [
			td(esc(d.accountName || '')), td(String(d.todayPoints || 0)), td(String(d.totalPoints || 0)), el('td', {}, tasks)
		]));
	});
	tbl.appendChild(body);
	host.appendChild(tbl);
	if (now) host.appendChild(el('div', { style: 'font-size:11px;color:#999;margin-top:6px' }, '更新于 ' + now));
}
function th(t) { return el('th', { style: 'text-align:left;padding:6px;border-bottom:1px solid #ddd' }, t); }
function td(t) { return el('td', { style: 'padding:6px;border-bottom:1px solid #eee' }, t); }

/* ============================================================
   云电脑（账号 + 实例 + 电源 + 保活开关）
   ============================================================ */
async function viewAccounts(c) {
	clearNode(c);
	var sec = el('div', { 'class': 'cbi-section' });
	var head = el('div', { style: 'display:flex;align-items:center;gap:8px;padding:10px 12px' });
	head.appendChild(el('h3', { 'class': 'cbi-section-title', style: 'margin:0;flex:1' }, '云电脑账号与实例'));
	var add = el('button', { 'class': 'btn cbi-button cbi-button-add', type: 'button' }, '+ 添加账号');
	add.addEventListener('click', function () { dlgAddAccount(c); });
	head.appendChild(add);
	head.appendChild(el('button', {
		'class': 'btn cbi-button', type: 'button',
		onclick: function () { viewAccounts(c); }
	}, '刷新'));
	sec.appendChild(head);
	var host = el('div', { id: 'cty-acchost', style: 'padding:0 12px 12px' });
	sec.appendChild(host);
	c.appendChild(sec);

	try { CTX.accounts = await api('/api/accounts'); }
	catch (e) { notify(e.message, 'error'); CTX.accounts = []; }
	renderAccountList(host);
}

function renderAccountList(host) {
	clearNode(host);
	if (!CTX.accounts.length) { host.appendChild(el('p', { style: 'color:#888' }, '暂无账号。点击“添加账号”开始。')); return; }
	CTX.accounts.forEach(function (a) {
		var box = el('div', { style: 'border:1px solid #ddd;border-radius:8px;margin-bottom:10px;padding:10px 12px' });
		var head = el('div', { style: 'display:flex;align-items:center;gap:8px;flex-wrap:wrap' });
		head.appendChild(el('strong', {}, esc(a.name || a.user || '未命名账号')));
		head.appendChild(el('span', { style: 'font-size:12px;color:#888' }, '手机 ' + esc(a.user || '-')));
		head.appendChild(el('span', { style: 'font-size:12px;color:' + (a.enabled ? '#2a9d8f' : '#999') }, a.enabled ? '● 已启用' : '○ 已停用'));
		var expired = !!(a.session_expired || a.sessionExpired);
		head.appendChild(el('span', { style: 'font-size:12px;color:' + (expired ? '#e76f51' : '#2a9d8f') }, expired ? '会话过期' : '会话正常'));
		head.appendChild(el('span', { style: 'flex:1' }));
		var en = el('input', { type: 'checkbox' }); en.checked = !!a.enabled;
		en.addEventListener('change', async function () {
			try { await api('/api/accounts/' + a.id, { method: 'PUT', body: { enabled: en.checked } }); notify('已更新启用状态', 'success'); }
			catch (e) { notify(e.message, 'error'); }
		});
		head.appendChild(el('label', { style: 'font-size:12px' }, [en, ' 启用']));
		var del = el('button', { 'class': 'btn cbi-button cbi-button-remove', type: 'button' }, '删除');
		del.addEventListener('click', async function () {
			if (!await uiConfirm('删除账号', '确定删除账号「' + (a.name || a.user) + '」？此操作不可撤销。', '删除')) return;
			try { await api('/api/accounts/' + a.id, { method: 'DELETE' }); notify('已删除', 'success'); viewAccounts(document.getElementById('ctyun-content')); }
			catch (e) { notify(e.message, 'error'); }
		});
		head.appendChild(del);
		box.appendChild(head);

		var vmHead = el('div', { style: 'margin-top:8px;font-size:12px;color:#666' });
		vmHead.appendChild(el('button', {
			'class': 'btn cbi-button', type: 'button',
			onclick: async function () {
				try { await api('/api/accounts/' + a.id + '/desktops'); notify('云电脑列表已刷新', 'success'); viewAccounts(document.getElementById('ctyun-content')); }
				catch (e) { notify(e.message, 'error'); }
			}
		}, '刷新实例'));
		box.appendChild(vmHead);

		var vms = a.desktops || [];
		if (!vms.length) box.appendChild(el('div', { style: 'color:#999;font-size:12px;margin-top:6px' }, '未获取到云电脑实例，请点“刷新实例”。'));
		vms.forEach(function (vm) {
			var row = el('div', { style: 'display:flex;align-items:center;gap:8px;flex-wrap:wrap;border-top:1px solid #eee;padding:8px 0;font-size:13px' });
			row.appendChild(el('span', {}, esc(vm.desktopName || vm.desktop_id || '实例')));
			row.appendChild(el('span', { style: 'color:#888;font-size:12px' }, esc(vm.flavorName || vm.specStr || '')));
			row.appendChild(el('span', { style: 'color:#888;font-size:12px' }, esc(vm.useStatusText || '')));
			row.appendChild(el('span', { style: 'flex:1' }));
			['boot', 'shutdown', 'reboot'].forEach(function (act) {
				var b = el('button', { 'class': 'btn cbi-button', type: 'button' }, act === 'boot' ? '开机' : act === 'shutdown' ? '关机' : '重启');
				b.addEventListener('click', async function () {
					try {
						var r = await api('/api/accounts/' + a.id + '/power/' + act, { method: 'POST', body: { desktopId: vm.desktop_id } });
						notify(r.message || r.error || '已下发', r.error ? 'error' : 'success');
					} catch (e) { notify(e.message, 'error'); }
				});
				row.appendChild(b);
			});
			box.appendChild(row);
		});
		host.appendChild(box);
	});
}

function dlgAddAccount(c) {
	var modal = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px;margin-bottom:12px;background:#fafafa' });
	modal.appendChild(el('h4', { style: 'margin:0 0 8px' }, '添加天翼云账号'));
	var name = el('input', { 'class': 'cbi-input', type: 'text', placeholder: '备注名称（可选）' });
	var user = el('input', { 'class': 'cbi-input', type: 'text', placeholder: '手机号（必填）' });
	var pass = el('input', { 'class': 'cbi-input', type: 'password', placeholder: '密码' });
	var dev = el('input', { 'class': 'cbi-input', type: 'text', placeholder: '设备编号（可选，留空自动生成）' });
	modal.appendChild(field('备注名称', name));
	modal.appendChild(field('手机号', user));
	modal.appendChild(field('密码', pass));
	modal.appendChild(field('设备编号', dev));
	var save = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '保存');
	save.addEventListener('click', async function () {
		if (!user.value.trim()) { notify('手机号不能为空', 'error'); return; }
		save.disabled = true;
		try {
			await api('/api/accounts', { method: 'POST', body: {
				name: name.value.trim(), user: user.value.trim(), password: pass.value, deviceCode: dev.value.trim()
			} });
			notify('账号已添加', 'success');
			viewAccounts(c);
		} catch (e) { notify(e.message, 'error'); }
		finally { save.disabled = false; }
	});
	modal.appendChild(el('div', { style: 'margin-top:10px' }, [save,
		el('button', { 'class': 'btn cbi-button', type: 'button', style: 'margin-left:8px', onclick: function () { modal.parentNode.removeChild(modal); } }, '取消')
	]));

	// 扫码添加账号（复用后端 generate + status 轮询，与独立面板一致）
	var qrsec = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px;margin-top:10px;background:#fff' });
	qrsec.appendChild(el('h4', { style: 'margin:0 0 8px' }, '扫码添加账号（天翼云电脑 App 授权）'));
	var qrHint = el('div', { style: 'font-size:12px;color:#888;margin-bottom:8px' }, '填好备注后点“生成二维码”，用天翼云电脑 App 扫码授权，授权成功会自动添加。');
	qrsec.appendChild(qrHint);
	var qrImg = el('div', { style: 'min-height:40px;margin:8px 0' });
	qrsec.appendChild(qrImg);
	var qrDev = el('input', { 'class': 'cbi-input', type: 'text', placeholder: '设备编号（可选，留空自动生成）' });
	qrsec.appendChild(field('设备编号', qrDev));
	var qrBtn = el('button', { 'class': 'btn cbi-button cbi-button-add', type: 'button' }, '生成二维码');
	qrsec.appendChild(qrBtn);
	qrBtn.addEventListener('click', async function () {
		qrBtn.disabled = true;
		try {
			var r = await api('/api/account/qrcode/generate', { method: 'POST', body: { deviceCode: qrDev.value.trim() } });
			if (r.success === false) throw new Error(r.error || '二维码生成失败');
			qrDev.value = r.deviceCode || qrDev.value;
			clearNode(qrImg);
			if (r.qrImage) qrImg.appendChild(el('img', { src: r.qrImage, alt: '授权二维码', style: 'width:180px;height:180px' }));
			else qrImg.appendChild(el('a', { href: r.qrUrl, target: '_blank' }, '打开授权页面'));
			qrHint.textContent = '已生成，请用天翼云电脑 App 扫码授权，等待自动添加…';
			if (CTX.qrPoll) clearInterval(CTX.qrPoll);
			var tries = 0;
			CTX.qrPoll = setInterval(async function () {
				if (++tries > 120) { clearInterval(CTX.qrPoll); qrHint.textContent = '扫码超时，请重新生成二维码'; return; }
				try {
					var st = await api('/api/account/qrcode/status?qrCodeId=' + encodeURIComponent(r.qrCodeId) +
						'&deviceCode=' + encodeURIComponent(r.deviceCode) +
						'&accountName=' + encodeURIComponent(name.value.trim() || ''));
					if (st.codeStatus === 'authorize' || st.codeStatus === 'success') {
						clearInterval(CTX.qrPoll);
						qrHint.textContent = '授权成功，账号已添加';
						notify('扫码授权成功，账号已添加', 'success');
						viewAccounts(c);
					}
				} catch (e) { /* 轮询中忽略瞬时错误 */ }
			}, 2500);
		} catch (e) { notify(e.message, 'error'); }
		finally { qrBtn.disabled = false; }
	});
	modal.appendChild(qrsec);

	var anchor = document.getElementById('ctyun-content').firstChild;
	anchor.parentNode.insertBefore(modal, anchor);
}

/* ============================================================
   任务中心
   ============================================================ */
async function viewTasks(c) {
	clearNode(c);
	var sec = el('div', { 'class': 'cbi-section' });
	sec.appendChild(el('h3', { 'class': 'cbi-section-title' }, '任务中心'));
	var host = el('div', { style: 'padding:12px' });
	sec.appendChild(host);
	c.appendChild(sec);
	try { CTX.accounts = await api('/api/accounts'); }
	catch (e) { notify(e.message, 'error'); CTX.accounts = []; }
	if (!CTX.accounts.length) { host.appendChild(el('p', { style: 'color:#888' }, '暂无账号。')); return; }

	var sel = el('select', { 'class': 'cbi-input' });
	CTX.accounts.forEach(function (a) {
		var o = el('option', { value: a.id }, ctyunAccLabel(a));
		if (a.id === CTX.selected) o.selected = true;
		sel.appendChild(o);
	});
	if (!CTX.selected && CTX.accounts.length) CTX.selected = CTX.accounts[0].id;
	sel.value = CTX.selected;
	sel.addEventListener('change', function () { CTX.selected = sel.value; });
	host.appendChild(field('目标账号', sel));

	var grid = el('div', { style: 'display:flex;gap:10px;flex-wrap:wrap;margin-top:12px' });
	[['sign', '立即签到', 'cbi-button-action'],
	 ['aitoken', 'Token 签到', ''],
	 ['hang', '挂机 1 小时', ''],
	 ['aiChat', 'AI 对话', ''],
	 ['redeem', '执行兑换', '']].forEach(function (t) {
		var b = el('button', { 'class': 'btn cbi-button ' + t[2], type: 'button' }, t[1]);
		b.addEventListener('click', async function () {
			if (!CTX.selected) { notify('请先选择账号', 'error'); return; }
			b.disabled = true;
			try {
				var r = await api('/api/accounts/' + CTX.selected + '/run/' + t[0], { method: 'POST' });
				notify(r.message || r.error || '任务已下发', r.error ? 'error' : 'success');
			} catch (e) { notify(e.message, 'error'); }
			finally { b.disabled = false; }
		});
		grid.appendChild(b);
	});
	host.appendChild(grid);
	host.appendChild(el('p', { style: 'color:#888;font-size:12px;margin-top:12px' }, '签到/挂机为异步任务，进度请到“总览”页或“实时日志”查看。'));
}

/* ============================================================
   Token 中心：云智助手签到领 Token
   ============================================================ */
async function viewAitoken(c) {
	clearNode(c);
	var sec = el('div', { 'class': 'cbi-section' });
	sec.appendChild(el('h3', { 'class': 'cbi-section-title' }, 'Token 中心 · 云智助手每日签到'));
	var host = el('div', { style: 'padding:12px' });
	sec.appendChild(host);
	c.appendChild(sec);

	// 账号选择
	if (!CTX.accounts.length) {
		try { CTX.accounts = await api('/api/accounts'); } catch (e) { host.appendChild(el('p', { style: 'color:#e76f51' }, esc(e.message))); return; }
	}
	if (!(CTX.accounts || []).length) { host.appendChild(el('p', { style: 'color:#888' }, '请先添加账号')); return; }
	if (!CTX.selected || !CTX.accounts.find(function (a) { return a.id === CTX.selected; })) CTX.selected = CTX.accounts[0].id;
	var sel = el('select', { 'class': 'cbi-input-select', style: 'margin-bottom:12px;max-width:280px' });
	CTX.accounts.forEach(function (a) {
		var label = (a.name && a.name !== '扫码账号' ? a.name : a.user) + ' · ' + String(a.user || '').slice(-4);
		sel.appendChild(el('option', { value: a.id, selected: a.id === CTX.selected ? 'selected' : null }, label));
	});
	sel.addEventListener('change', function () { CTX.selected = sel.value; viewAitoken(c); });
	host.appendChild(sel);

	host.appendChild(el('p', { style: 'color:#888;font-size:12px;margin:0 0 12px' }, '正在从云智助手拉取签到详情…'));
	var data;
	try { data = await api('/api/accounts/' + encodeURIComponent(CTX.selected) + '/aitoken'); }
	catch (e) { host.innerHTML = ''; host.appendChild(el('p', { style: 'color:#e76f51' }, '加载失败: ' + esc(e.message))); return; }
	clearNode(host);
	host.appendChild(sel);
	var sign = data.sign || {};
	if (!sign.available) { host.appendChild(el('p', { style: 'color:#888' }, '该账号暂无 Token 签到活动或未开通云智助手')); return; }

	var days = sign.days || [];
	var fmtWan = function (n) { return fmtToken(n); };
	var claimed = days.filter(function (x) { return x.claimed; });
	var totalClaimed = claimed.reduce(function (s, x) { return s + (Number(x.reward) || 0); }, 0);
	var fullTotal = days.reduce(function (s, x) { return s + (Number(x.reward) || 0); }, 0);
	var canReceive = !!sign.canReceive;

	// 统计卡片
	var stats = el('div', { style: 'display:flex;gap:10px;flex-wrap:wrap;margin-bottom:12px' });
	[['累计已领', fmtWan(totalClaimed), 'Tokens'], ['今日进度', (sign.current || 0) + '/' + (sign.total || 7), '天'], ['满签总额', fmtWan(fullTotal), 'Tokens']].forEach(function (it) {
		var box = el('div', { style: 'flex:1;min-width:120px;padding:12px;border:1px solid #d9d9d9;border-radius:10px;background:rgba(128,128,128,.05)' });
		box.appendChild(el('div', { style: 'font-size:11px;color:#888' }, it[0]));
		box.appendChild(el('div', { style: 'font-size:20px;font-weight:800;color:#40916c' }, it[1]));
		box.appendChild(el('small', { style: 'font-size:10px;color:#888' }, it[2]));
		stats.appendChild(box);
	});
	host.appendChild(stats);
	host.appendChild(el('div', { style: 'font-size:12px;color:' + (canReceive ? '#40916c' : '#888') + ';font-weight:' + (canReceive ? '700' : '400') + ';margin-bottom:14px' },
		canReceive ? '今日签到已可领取，任务执行后自动到账' : '今日已领取或尚未到领取时间，自动签到每日推进'));

	// 签到日历
	host.appendChild(el('h4', { style: 'margin:6px 0 10px' }, '签到日历'));
	var grid = el('div', { style: 'display:grid;grid-template-columns:repeat(7,minmax(0,1fr));gap:7px' });
	days.forEach(function (x) {
		var st = x.claimed ? '已领取' : (x.is_today ? (canReceive ? '今日可领' : '今日') : '待签到');
		var bg = x.claimed ? 'rgba(64,145,108,.1)' : (x.is_today ? 'rgba(64,145,108,.18)' : 'rgba(128,128,128,.05)');
		var bd = x.claimed || x.is_today ? '1px solid #40916c' : '1px solid #ddd';
		var cell = el('div', { style: 'text-align:center;padding:10px 4px;border-radius:9px;background:' + bg + ';border:' + bd });
		cell.appendChild(el('div', { style: 'font-size:11px;color:#888' }, '第 ' + x.day + ' 天'));
		cell.appendChild(el('div', { style: 'font-size:13px;font-weight:800' }, fmtWan(x.reward)));
		cell.appendChild(el('div', { style: 'font-size:10px;color:#888;margin-top:3px' }, st));
		grid.appendChild(cell);
	});
	host.appendChild(grid);

	// Token 余额与用量（官方接口真实数据）
	var dataOf = function (o) { return (o && o.data && o.data.data && o.data.resultCode === 0) ? o.data.data : null; };
	var bal = dataOf(data.summary) || {};
	var td = dataOf(data.today) || {};
	var det = dataOf(data.detail) || {};
	var plans = (dataOf(data.prods) || {}).codingPlan || [];
	var N = function (v) { return Number(v) || 0; };
	if (bal.remainTokens !== undefined) {
		host.appendChild(el('h4', { style: 'margin:16px 0 8px' }, 'Token 余额'));
		var wallet = el('div', { style: 'padding:14px;border:1px solid #d9d9d9;border-radius:10px;background:rgba(128,128,128,.05);margin-bottom:8px' });
		wallet.appendChild(el('div', { style: 'font-size:28px;font-weight:800;color:#40916c', title: '精确值 ' + num(bal.remainTokens) }, fmtToken(bal.remainTokens)));
		wallet.appendChild(el('div', { style: 'font-size:11px;color:#888' }, '剩余 Tokens'));
		var wb = el('div', { style: 'display:flex;gap:10px;flex-wrap:wrap;margin-top:10px' });
		[['总量', fmtToken(bal.totalTokens)], ['已用', fmtToken(bal.usedTokens)],
		 ['今日获得', '+' + fmtToken(td.addedTokens)], ['今日消耗', '-' + fmtToken(td.consumedTokens)]].forEach(function (it) {
			var bx = el('div', { style: 'flex:1;min-width:110px;padding:10px;border:1px solid #ddd;border-radius:8px' });
			bx.appendChild(el('div', { style: 'font-size:11px;color:#888' }, it[0]));
			bx.appendChild(el('div', { style: 'font-size:15px;font-weight:700' }, it[1]));
			wb.appendChild(bx);
		});
		wallet.appendChild(wb);
		host.appendChild(wallet);
	}
	// 流水明细
	var flows = det.items || [];
	if (flows.length) {
		host.appendChild(el('h4', { style: 'margin:16px 0 8px' }, 'Token 流水明细'));
		flows.slice(0, 10).forEach(function (x) {
			var inc = String(x.tokensChange || '').trim().indexOf('+') === 0;
			var color = inc ? '#b23a48' : '#2f7d5b';
			var row = el('div', { style: 'display:flex;align-items:center;gap:8px;padding:8px 10px;border:1px solid #ddd;border-radius:8px;margin-bottom:5px' });
			row.appendChild(el('div', { style: 'flex:1;min-width:0' }, [
				el('strong', { style: 'font-size:12px' }, x.actionName || '变动'),
				el('div', { style: 'font-size:10px;color:#888' }, (x.effTime || '') + (x.expTime ? ' · 到期 ' + x.expTime : ''))
			]));
			row.appendChild(el('div', { style: 'font-size:13px;font-weight:800;color:' + color, title: '精确值 ' + String(x.tokensChange || '') }, (inc ? '+' : '-') + fmtToken(Math.abs(Number(x.tokensChange) || 0))));
			host.appendChild(row);
		});
	}
	// 套餐
	if (plans.length) {
		host.appendChild(el('h4', { style: 'margin:16px 0 8px' }, '可用套餐'));
		plans.slice(0, 4).forEach(function (p) {
			var box = el('div', { style: 'padding:10px;border:1px solid #ddd;border-radius:8px;margin-bottom:6px' });
			box.appendChild(el('strong', { style: 'font-size:13px' }, p.prodContent || p.prodName || '套餐'));
			box.appendChild(el('span', { style: 'float:right;font-size:15px;font-weight:800;color:#40916c' }, (p.price || '') + ' ' + (p.priceUnit || '')));
			box.appendChild(el('div', { style: 'font-size:10px;color:#888;margin-top:4px' }, (p.features || []).join(' · ')));
			host.appendChild(box);
		});
	}
	host.appendChild(el('p', { style: 'font-size:11px;color:#888;line-height:1.7;margin-top:12px' },
		'说明：签到奖励由天翼云官方按天发放（每天 ' + fmtWan((days[0] || {}).reward) + ' Tokens）。余额与流水来自云智助手账户实时数据。'));
}

/* ============================================================
   积分商城
   ============================================================ */
async function viewRewards(c) {
	clearNode(c);
	var sec = el('div', { 'class': 'cbi-section' });
	sec.appendChild(el('h3', { 'class': 'cbi-section-title' }, '积分商城'));
	var host = el('div', { style: 'padding:12px' });
	sec.appendChild(host);
	c.appendChild(sec);

	try { CTX.accounts = await api('/api/accounts'); }
	catch (e) { notify(e.message, 'error'); CTX.accounts = []; }
	if (!CTX.accounts.length) { host.appendChild(el('p', { style: 'color:#888' }, '暂无账号。')); return; }

	var sel = el('select', { 'class': 'cbi-input' });
	CTX.accounts.forEach(function (a) {
		var o = el('option', { value: a.id }, ctyunAccLabel(a));
		if (a.id === CTX.selected) o.selected = true;
		sel.appendChild(o);
	});
	if (!CTX.selected) CTX.selected = CTX.accounts[0].id;
	sel.value = CTX.selected;
	sel.addEventListener('change', function () { CTX.selected = sel.value; viewRewards(c); });
	host.appendChild(field('兑换账号', sel));

	try { CTX.rewards = await api('/api/rewards'); }
	catch (e) { notify(e.message, 'error'); CTX.rewards = []; }
	if (CTX.rewards && CTX.rewards.error) { host.appendChild(el('p', { style: 'color:#e76f51' }, esc(CTX.rewards.error))); CTX.rewards = []; }

	var list = el('div', { style: 'margin-top:12px;display:grid;grid-template-columns:repeat(auto-fill,minmax(320px,1fr));gap:12px' });
	(CTX.rewards || []).forEach(function (r) {
		var card = el('div', { style: 'border:1px solid rgba(128,128,128,.25);border-radius:8px;overflow:hidden;background:rgba(128,128,128,.03)' });
		// 商品信息区
		var info = el('div', { style: 'padding:12px 14px 10px' }, [
			el('div', { style: 'display:flex;align-items:center;justify-content:space-between;gap:8px' }, [
				el('strong', { style: 'font-size:13px' }, esc(r.prodName || '商品')),
				el('span', { style: 'font-size:10px;font-weight:700;padding:2px 8px;border-radius:999px;background:rgba(106,138,163,.16);color:#3f5f7d;white-space:nowrap' }, esc(r.prodType || '商品'))
			]),
			el('div', { style: 'font-size:11px;color:#888;line-height:1.6;margin:6px 0 8px;min-height:18px' }, esc(r.description || '')),
			el('div', { style: 'font-size:16px;font-weight:800;color:#e76f51' }, [
				(r.costPoints || 0).toLocaleString('zh-CN') + ' ',
				el('small', { style: 'font-size:10px;font-weight:500;color:#888' }, '积分')
			])
		]);
		card.appendChild(info);
		// 操作区
		var ops = el('div', { style: 'display:flex;align-items:center;gap:8px;padding:10px 14px;border-top:1px solid rgba(128,128,128,.15);background:rgba(128,128,128,.05);flex-wrap:wrap' });
		var times = el('input', { 'class': 'cbi-input', type: 'number', min: '1', value: '1', style: 'width:58px' });
		ops.appendChild(times);
		var vmSel = el('select', { 'class': 'cbi-input', style: 'flex:1;min-width:120px' });
		vmSel.appendChild(el('option', { value: '' }, '选择云电脑'));
		var acc = CTX.accounts.filter(function (a) { return a.id === CTX.selected; })[0];
		(acc && acc.desktops || []).forEach(function (vm) {
			vmSel.appendChild(el('option', { value: vm.desktop_id }, esc(vm.desktopName || vm.desktop_id)));
		});
		ops.appendChild(vmSel);
		var b = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '兑换');
		b.addEventListener('click', async function () {
			b.disabled = true;
			try {
				var res = await api('/api/accounts/' + CTX.selected + '/order', { method: 'POST', body: {
					prodId: r.prodId, prodName: r.prodName, prodType: r.prodType,
					costPoints: r.costPoints, times: Number(times.value || 1), desktopId: vmSel.value
				} });
				notify(res.message || res.error || '已提交', res.success === false || res.error ? 'error' : 'success');
			} catch (e) { notify(e.message, 'error'); }
			finally { b.disabled = false; }
		});
		ops.appendChild(b);
		card.appendChild(ops);
		list.appendChild(card);
	});
	if (!(CTX.rewards || []).length) list.appendChild(el('p', { style: 'color:#888' }, '未获取到商品列表。'));
	host.appendChild(list);

	// 积分余额变动历史：峰峦面积图 + 默认折叠的明细
	var histBox = el('div', { style: 'margin-top:18px;border:1px solid #ddd;border-radius:8px;padding:14px' });
	histBox.appendChild(el('h4', { style: 'margin:0 0 10px' }, '积分余额历史'));
	host.appendChild(histBox);
	ctyunRenderHistory(histBox, CTX.accounts, CTX.selected);
}

/* 绘制积分余额峰峦面积图（纯 SVG 字符串），带默认折叠明细 */
function ctyunHistorySVG(hist) {
	var data = (hist || []).map(function (e) { return { v: Number(e.points || 0), ts: e.ts || '' }; });
	if (data.length < 2) return '<div style="padding:16px;text-align:center;color:#999;font-size:12px">再积累几次积分变动后显示余额走势图</div>';
	var W = 320, H = 90, PAD = 8;
	var vals = data.map(function (d) { return d.v; });
	var lo = Math.min.apply(null, vals), hi = Math.max.apply(null, vals);
	if (hi === lo) hi = lo + 1;
	var span = hi - lo;
	var step = (W - PAD * 2) / (data.length - 1);
	var pts = data.map(function (d, i) {
		return { x: PAD + i * step, y: PAD + (H - PAD * 2) * (1 - (d.v - lo) / span), v: d.v, ts: d.ts };
	});
	var line = 'M ' + pts[0].x.toFixed(1) + ' ' + pts[0].y.toFixed(1);
	for (var i = 1; i < pts.length; i++) {
		var p = pts[i - 1], q = pts[i], mx = (p.x + q.x) / 2;
		line += ' Q ' + p.x.toFixed(1) + ' ' + p.y.toFixed(1) + ' ' + mx.toFixed(1) + ' ' + ((p.y + q.y) / 2).toFixed(1);
	}
	line += ' T ' + pts[pts.length - 1].x.toFixed(1) + ' ' + pts[pts.length - 1].y.toFixed(1);
	var area = line + ' L ' + pts[pts.length - 1].x.toFixed(1) + ' ' + H + ' L ' + pts[0].x.toFixed(1) + ' ' + H + ' Z';
	var dots = pts.map(function (p) {
		return '<circle cx="' + p.x.toFixed(1) + '" cy="' + p.y.toFixed(1) + '" r="2.4" fill="#fff" stroke="#40916c" stroke-width="1.6"><title>' + esc(p.ts) + ' · ' + p.v + ' 积分</title></circle>';
	}).join('');
	return '<div style="font-size:12px;color:#666;margin:2px 0 6px">积分余额走势 <span style="float:right;color:#999;font-size:11px">最低 ' + lo + ' · 最高 ' + hi + '</span></div>'
		+ '<svg viewBox="0 0 ' + W + ' ' + H + '" preserveAspectRatio="none" style="display:block;width:100%;height:90px">'
		+ '<defs><linearGradient id="ctyPhGrad" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#40916c" stop-opacity=".35"/><stop offset="100%" stop-color="#40916c" stop-opacity="0"/></linearGradient></defs>'
		+ '<path d="' + area + '" fill="url(#ctyPhGrad)"/><path d="' + line + '" fill="none" stroke="#2a9d8f" stroke-width="2" stroke-linejoin="round"/><g>' + dots + '</g></svg>';
}
function ctyunRenderHistory(box, accounts, selected) {
	clearNode(box);
	box.appendChild(el('h4', { style: 'margin:0 0 10px' }, '积分余额历史'));
	var withHist = (accounts || []).filter(function (a) { return a.stats && a.stats.points_history && a.stats.points_history.length; });
	if (!withHist.length) { box.appendChild(el('p', { style: 'color:#999;font-size:12px' }, '暂无余额变动记录，积分每次增减时自动记录（每 90 秒同步）。')); return; }
	var chosen = withHist.filter(function (a) { return a.id === selected; })[0] || withHist[0];
	var chrono = chosen.stats.points_history.slice();
	var desc = chrono.slice().reverse();
	var tip = el('div', { style: 'font-size:12px;color:#666;margin-bottom:8px' },
		'共 ' + chrono.length + ' 条记录（最多 200 条）· 当前余额 ' + (chosen.stats.points || 0));
	box.appendChild(tip);
	var chart = el('div');
	chart.innerHTML = ctyunHistorySVG(chrono);
	box.appendChild(chart);
	var fold = el('details', { style: 'margin-top:8px;border:1px solid #eee;border-radius:6px;padding:8px 10px' });
	fold.appendChild(el('summary', { style: 'cursor:pointer;font-size:12px;color:#666' }, '展开变动明细（' + chrono.length + ' 条）'));
	var rows = el('div', { style: 'margin-top:8px;max-height:320px;overflow-y:auto;overscroll-behavior:contain;-webkit-overflow-scrolling:touch;padding-right:6px' });
	desc.forEach(function (e) {
		var d = Number(e.delta || 0);
		var color = d > 0 ? '#2a9d8f' : (d < 0 ? '#e76f51' : '#888');
		rows.appendChild(el('div', { style: 'display:flex;justify-content:space-between;gap:8px;padding:6px 0;border-bottom:1px solid #f2f2f2;font-size:12px' }, [
			el('span', {}, [esc(e.reason || '余额变动') + ' ', el('small', { style: 'color:#aaa' }, esc(e.ts || ''))]),
			el('strong', { style: 'color:' + color }, (d > 0 ? '+' : '') + d + ' · 余额 ' + e.points)
		]));
	});
	fold.appendChild(rows);
	box.appendChild(fold);
}

/* ============================================================
   实时日志（轮询 /api/logs）
   ============================================================ */
async function viewLogs(c) {
	clearNode(c);
	var sec = el('div', { 'class': 'cbi-section' });
	var head = el('div', { style: 'display:flex;gap:8px;padding:10px 12px;align-items:center' });
	head.appendChild(el('h3', { 'class': 'cbi-section-title', style: 'margin:0;flex:1' }, '实时日志'));
	var clearBtn = el('button', { 'class': 'btn cbi-button', type: 'button' }, '清空');
	clearBtn.addEventListener('click', async function () {
		try { await api('/api/logs/clear', { method: 'POST' }); notify('已清空', 'success'); load(); } catch (e) { notify(e.message, 'error'); }
	});
	head.appendChild(clearBtn);
	sec.appendChild(head);
	var host = el('div', { id: 'cty-loghost', style: 'padding:0 12px 12px;max-height:60vh;overflow:auto;font-family:monospace;font-size:12px' });
	sec.appendChild(host);
	c.appendChild(sec);

	var SRC_LABEL = { Task: '任务', Scheduler: '调度', KeepAlive: '保活', Bms: 'BMS', Account: '账号', Auth: '登录', Upgrade: '升级', Notify: '通知', System: '系统', Api: '接口' };
	var LEVEL_LABEL = { success: '成功', info: '信息', warning: '警告', error: '错误' };
	async function load() {
		try {
			var logs = await api('/api/logs');
			clearNode(host);
			(logs || []).slice().reverse().forEach(function (l) {
				var color = l.level === 'error' || l.level === 'warning' ? '#e76f51' : l.level === 'success' ? '#2a9d8f' : '#555';
				var src = SRC_LABEL[l.source] || l.source || '系统';
				var lvl = LEVEL_LABEL[l.level] || '';
				var tagBg = l.level === 'error' ? 'rgba(231,111,81,.14)' : l.level === 'warning' ? 'rgba(180,83,9,.15)' : l.level === 'success' ? 'rgba(42,157,143,.14)' : 'rgba(106,138,163,.16)';
				host.appendChild(el('div', { style: 'display:grid;grid-template-columns:58px 88px minmax(0,1fr);align-items:baseline;gap:10px;padding:6px 0;border-bottom:1px solid rgba(128,128,128,.15)' }, [
					el('span', { style: 'color:#999;font-size:11px;white-space:nowrap' }, (l.timestamp || '').slice(11, 19)),
					el('span', { style: 'color:' + color + ';background:' + tagBg + ';padding:2px 7px;border-radius:6px;font-size:10px;font-weight:700;max-width:100%;text-align:center;white-space:nowrap' }, esc(src) + (lvl ? ' · ' + lvl : '')),
					el('span', { style: 'color:' + color + ';min-width:0;word-break:break-word' }, esc(l.message || '') + ((l.repeat_count || 1) > 1 ? ' ×' + l.repeat_count : ''))
				]));
			});
			if (!(logs || []).length) host.appendChild(el('div', { style: 'color:#999' }, '暂无日志。'));
		} catch (e) { notify(e.message, 'error'); }
	}
	load();
	CTX.logPoll = setInterval(load, 5000);
}

/* ============================================================
   系统设置（调度 / 通知 / 修改密码）
   ============================================================ */
async function viewSettings(c) {
	clearNode(c);
	var sec = el('div', { 'class': 'cbi-section' });
	sec.appendChild(el('h3', { 'class': 'cbi-section-title' }, '系统设置'));
	var host = el('div', { style: 'padding:12px' });
	sec.appendChild(host);
	c.appendChild(sec);

	// 登录验证开关（管理员）：内网可关闭以便免登录 —— 醒目卡片置于设置页顶部
	var authBox = el('div', { style: 'border:1px solid #b8c9d6;border-radius:8px;padding:14px 16px;margin-bottom:14px;background:rgba(106,138,163,.09)' });
	authBox.appendChild(el('h4', { style: 'margin:0 0 4px;font-size:15px' }, '登录验证'));
	authBox.appendChild(el('p', { style: 'margin:0 0 10px;font-size:11px;color:#888' }, '公网环境务必开启；仅纯内网、不对外暴露时可关闭以便免登录访问'));
	var authEn = el('input', { type: 'checkbox' });
	var authSw = el('label', { 'class': 'ctyun-switch' }, [authEn, el('span', { 'class': 'sw-ui' }), el('span', { 'class': 'sw-txt' }, '开启登录验证（关闭后免登录，仅限内网）')]);
	authBox.appendChild(authSw);
	var authCfg = null;
	try { authCfg = await api('/api/auth/config'); authEn.checked = authCfg.auth_required !== false; } catch (e) {}
	var saveAuth = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '保存验证设置');
	saveAuth.addEventListener('click', async function () {
		if (!(CTX.user && CTX.user.role === 'admin')) { notify('仅管理员可修改', 'error'); return; }
		saveAuth.disabled = true;
		try {
			var st = await api('/api/settings');
			st.auth_required = authEn.checked;
			await api('/api/settings', { method: 'PUT', body: st });
			notify('已保存' + (authEn.checked ? '' : '（已关闭登录验证，仅限内网使用）'), 'success');
		} catch (e) { notify(e.message, 'error'); }
		finally { saveAuth.disabled = false; }
	});
	authBox.appendChild(el('div', { style: 'margin-top:8px' }, saveAuth));
	host.appendChild(authBox);

	// 调度设置（管理员）
	var sched = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px;margin-bottom:12px' });
	sched.appendChild(el('h4', { style: 'margin:0 0 8px' }, '定时任务调度'));
	var timeIn = el('input', { 'class': 'cbi-input', type: 'text', placeholder: 'HH:MM', value: '01:20' });
	var enSub = el('input', { type: 'checkbox' });
	var signIn = el('input', { 'class': 'cbi-input', type: 'text' });
	var aiIn = el('input', { 'class': 'cbi-input', type: 'text' });
	var tokenIn = el('input', { 'class': 'cbi-input', type: 'text' });
	var hangIn = el('input', { 'class': 'cbi-input', type: 'text' });
	sched.appendChild(field('每日执行时间', timeIn));
	sched.appendChild(el('label', { 'class': 'ctyun-switch' }, [enSub, el('span', { 'class': 'sw-ui' }), el('span', { 'class': 'sw-txt' }, '启用独立子任务调度（各任务分别按 cron 执行）')]));
	sched.appendChild(field('签到 cron', signIn));
	sched.appendChild(field('AI 对话 cron', aiIn));
	sched.appendChild(field('Token 签到 cron', tokenIn));
	sched.appendChild(field('挂机 cron', hangIn));
	var isAdmin = CTX.user && CTX.user.role === 'admin';
	if (isAdmin) {
		try {
			var st = await api('/api/settings');
			timeIn.value = st.cron && st.cron.execute_time || '01:20';
			enSub.checked = !!(st.cron && st.cron.enable_sub_cron);
			signIn.value = st.cron && st.cron.sign_cron || '';
			aiIn.value = st.cron && st.cron.ai_chat_cron || '';
			tokenIn.value = st.cron && st.cron.token_cron || '';
			hangIn.value = st.cron && st.cron.cloud_hang_cron || '';
		} catch (e) {}
	}
	var saveSched = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '保存调度');
	saveSched.addEventListener('click', async function () {
		if (!isAdmin) { notify('仅管理员可修改', 'error'); return; }
		try {
			var st = await api('/api/settings');
			st.cron.execute_time = /^\d{1,2}:\d{2}$/.test(timeIn.value.trim()) ? timeIn.value.trim() : '01:20';
			st.cron.enable_sub_cron = enSub.checked;
			st.cron.sign_cron = signIn.value.trim() || st.cron.sign_cron;
			st.cron.ai_chat_cron = aiIn.value.trim() || st.cron.ai_chat_cron;
			st.cron.token_cron = tokenIn.value.trim() || st.cron.token_cron;
			st.cron.cloud_hang_cron = hangIn.value.trim() || st.cron.cloud_hang_cron;
			await api('/api/settings', { method: 'PUT', body: st });
			notify('调度已保存', 'success');
		} catch (e) { notify(e.message, 'error'); }
	});
	var triggerBtn = el('button', { 'class': 'btn cbi-button', type: 'button', style: 'margin-left:8px' }, '立即触发任务');
	triggerBtn.addEventListener('click', async function () {
		try { await api('/api/scheduler/trigger', { method: 'POST' }); notify('已触发', 'success'); }
		catch (e) { notify(e.message, 'error'); }
	});
	sched.appendChild(el('div', { style: 'margin-top:10px' }, [saveSched, triggerBtn]));
	host.appendChild(sched);

	// 通知设置
	var nt = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px;margin-bottom:12px' });
	nt.appendChild(el('h4', { style: 'margin:0 0 8px' }, '消息通知'));
	var nEn = el('input', { type: 'checkbox' });
	var nCh = el('input', { 'class': 'cbi-input', type: 'text', placeholder: '通道（如 webhook）' });
	var nUrl = el('input', { 'class': 'cbi-input', type: 'text', placeholder: 'Webhook URL' });
	nt.appendChild(field('启用通知', nEn));
	nt.appendChild(field('通道', nCh));
	nt.appendChild(field('Webhook URL', nUrl));
	try {
		var n = await api('/api/user/notify');
		nEn.checked = !!n.enabled; nCh.value = n.channel || ''; nUrl.value = n.webhook_url || '';
	} catch (e) {}
	var saveN = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '保存通知');
	saveN.addEventListener('click', async function () {
		try {
			await api('/api/user/notify', { method: 'PUT', body: { enabled: nEn.checked, channel: nCh.value.trim(), webhook_url: nUrl.value.trim() } });
			notify('通知已保存', 'success');
		} catch (e) { notify(e.message, 'error'); }
	});
	var testBtn = el('button', { 'class': 'btn cbi-button', type: 'button', style: 'margin-left:8px' }, '发送测试');
	testBtn.addEventListener('click', async function () {
		try { var r = await api('/api/user/notify/test', { method: 'POST' }); notify(r.message || r.error || '已发送', r.success === false ? 'error' : 'success'); }
		catch (e) { notify(e.message, 'error'); }
	});
	nt.appendChild(el('div', { style: 'margin-top:10px' }, [saveN, testBtn]));
	host.appendChild(nt);

	// 在线升级（管理员）
	if (isAdmin) {
		var up = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px;margin-bottom:12px' });
		up.appendChild(el('h4', { style: 'margin:0 0 8px' }, '在线升级'));
		var upInfo = el('div', { style: 'font-size:12px;margin-bottom:8px' }, '正在检查版本…');
		up.appendChild(upInfo);
		up.appendChild(el('div', { style: 'font-size:11px;color:#888;line-height:1.6;margin-bottom:10px' },
			'升级仅更新程序本体，账号、配置与全部数据均会保留；完成后服务自动重启，约需数秒。'));
		var upCheck = el('button', { 'class': 'btn cbi-button', type: 'button' }, '检查更新');
		var upDo = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button', style: 'margin-left:8px;display:none' }, '立即升级');
		up.appendChild(el('div', { style: 'margin-top:6px' }, [upCheck, upDo]));
		host.appendChild(up);
		ctyunBindUpgrade(null, upDo, upCheck, upInfo);
	}

	// 修改密码
	var pw = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px' });
	pw.appendChild(el('h4', { style: 'margin:0 0 8px' }, '修改密码'));
	var oldP = el('input', { 'class': 'cbi-input', type: 'password' });
	var newP = el('input', { 'class': 'cbi-input', type: 'password' });
	pw.appendChild(field('原密码', oldP));
	pw.appendChild(field('新密码（至少 6 位）', newP));
	var saveP = el('button', { 'class': 'btn cbi-button cbi-button-apply', type: 'button' }, '修改密码');
	saveP.addEventListener('click', async function () {
		try {
			await api('/api/auth/change-password', { method: 'POST', body: { oldPassword: oldP.value, newPassword: newP.value } });
			notify('密码已修改', 'success'); oldP.value = ''; newP.value = '';
		} catch (e) { notify(e.message, 'error'); }
	});
	pw.appendChild(el('div', { style: 'margin-top:10px' }, saveP));
	host.appendChild(pw);

	// 用户管理（管理员）：卡片式列表
	if (isAdmin) {
		var um = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px;margin-bottom:12px' });
		um.appendChild(el('h4', { style: 'margin:0 0 10px' }, '用户管理'));
		host.appendChild(um);
		ctyunRenderUsers(um);
	}

	// 关于（移至设置页）
	var about = el('div', { style: 'border:1px solid #ddd;border-radius:8px;padding:12px' });
	about.appendChild(el('h4', { style: 'margin:0 0 8px' }, '关于'));
	about.appendChild(el('p', { style: 'font-size:12px;color:#777;line-height:1.7;margin:0 0 8px' }, '基于 Rust · axum · tokio 构建，单文件部署，数据本地加密存储。'));
	about.appendChild(el('span', { id: 'cty-about-ver', style: 'font-size:11px;color:#999;font-weight:600' }, 'v—'));
	host.appendChild(about);
}

/* 用户管理：卡片式排版 */
async function ctyunRenderUsers(box) {
	var users = [];
	try { users = await api('/api/admin/users'); }
	catch (e) { box.appendChild(el('p', { style: 'color:#999;font-size:12px' }, '加载失败：' + e.message)); return; }
	var list = el('div', { style: 'display:flex;flex-direction:column;gap:10px' });
	(users || []).forEach(function (u) {
		var isAdmin = u.role === 'admin';
		var initial = (u.username || '?').trim().charAt(0).toUpperCase();
		var created = u.createdAt ? String(u.createdAt).slice(0, 16) : '—';
		var row = el('div', { style: 'display:flex;align-items:center;gap:12px;flex-wrap:wrap;border:1px solid #eee;border-radius:8px;padding:12px;background:#fff' }, [
			el('span', { style: 'width:40px;height:40px;border-radius:12px;display:grid;place-items:center;background:rgba(64,145,108,.14);color:#2a9d8f;font-weight:700;flex:none' }, initial),
			el('span', { style: 'flex:1;min-width:120px;display:flex;flex-direction:column' }, [
				el('strong', { style: 'font-size:13px' }, esc(u.username || '')),
				el('small', { style: 'color:#999;font-size:11px' }, '创建于 ' + esc(created))
			]),
			el('span', { style: 'font-size:11px;font-weight:600;padding:4px 10px;border-radius:999px;white-space:nowrap;color:' + (isAdmin ? '#2a6e58' : '#888') + ';background:' + (isAdmin ? 'rgba(64,145,108,.14)' : '#f2f2f2') }, isAdmin ? '管理员' : '普通用户')
		]);
		var reset = el('button', { 'class': 'btn cbi-button', type: 'button', style: 'margin-left:auto' }, '重置密码');
		reset.addEventListener('click', async function () {
			var p = await uiConfirm('重置密码', '为用户「' + (u.username || '') + '」设置新密码，至少 6 位。', '确认重置', '新密码', '');
			if (!p) return;
			reset.disabled = true;
			try { await api('/api/admin/users/' + u.id + '/password', { method: 'PUT', body: { password: p } }); notify('密码已重置', 'success'); }
			catch (e) { notify(e.message, 'error'); }
			finally { reset.disabled = false; }
		});
		row.appendChild(reset);
		list.appendChild(row);
	});
	if (!users.length) list.appendChild(el('p', { style: 'color:#999' }, '暂无用户。'));
	box.appendChild(list);
}

/* ============================================================
   注入样式：让自定义 DOM 融入 LuCI 主题
   ============================================================ */
function buildStyle() {
	var css = ''
		+ '.ctyun-app .cbi-section{margin-bottom:12px}'
		+ '.ctyun-app .cbi-value{display:flex;align-items:center;gap:8px;margin:6px 0}'
		+ '.ctyun-app .cbi-value-title{width:150px;flex:none;text-align:right;color:#666}'
		+ '.ctyun-app .cbi-value-field{flex:1}'
		+ '.ctyun-app .cbi-input{padding:5px 8px;border:1px solid #ccc;border-radius:4px}'
		+ '.ctyun-app table.table th,.ctyun-app table.table td{vertical-align:top}'
		+ '.ctyun-app .btn.active{box-shadow:inset 0 0 0 2px rgba(0,0,0,.15)}'
		+ '.ctyun-app h4{margin-top:4px}'
		/* 醒目开关：跟随 LuCI 主题，替代原生小复选框 */
		+ '.ctyun-switch{display:inline-flex;align-items:center;gap:10px;cursor:pointer;user-select:none}'
		+ '.ctyun-switch input{position:absolute;opacity:0;width:0;height:0}'
		+ '.ctyun-switch .sw-ui{width:44px;height:25px;flex:none;border-radius:999px;background:rgba(128,128,128,.28);position:relative;transition:background .2s,box-shadow .2s;border:1px solid rgba(128,128,128,.3)}'
		+ '.ctyun-switch .sw-ui::after{content:"";position:absolute;top:3px;left:3px;width:17px;height:17px;border-radius:50%;background:#fff;box-shadow:0 1px 3px rgba(0,0,0,.25);transition:transform .2s}'
		+ '.ctyun-switch input:checked + .sw-ui{background:#3f7f6f;border-color:#3f7f6f;box-shadow:0 0 0 3px rgba(63,127,111,.18)}'
		+ '.ctyun-switch input:checked + .sw-ui::after{transform:translateX(19px)}'
		+ '.ctyun-switch input:focus-visible + .sw-ui{outline:2px solid #3f7f6f;outline-offset:2px}'
		+ '.ctyun-switch .sw-txt{font-size:12px;color:var(--text-color,#333)}'
		/* 主题化确认弹窗：用 LuCI 主题变量，深浅色都跟随 */
		+ '.ctyun-confirm-mask{position:fixed;inset:0;z-index:10000;display:flex;align-items:flex-start;justify-content:center;overflow-y:auto;padding:6vh 20px 24px;background:rgba(0,0,0,.45);backdrop-filter:blur(4px)}'
		+ '.ctyun-confirm-box{width:min(100%,420px);margin:auto;max-height:88vh;overflow:auto;padding:20px 22px;border-radius:10px;background:var(--background-color,#fff);color:var(--text-color,#333);border:1px solid var(--border-color,#ddd);box-shadow:0 20px 60px -20px rgba(0,0,0,.5)}';
	var s = document.createElement('style');
	s.setAttribute('type', 'text/css');
	s.appendChild(document.createTextNode(css));
	return s;
}
CTYUN_VIEW_JS

log "ucode 三件套已内嵌写入 (视图 $(wc -c < /www/luci-static/resources/view/ctyun-dashboard/status.js) 字节)"
chmod +x /usr/bin/ctyun-dashboard-ctl 2>/dev/null || true
rm -rf /tmp/luci-modulecache /tmp/luci-indexcache /tmp/luci-*cache 2>/dev/null || true
# 现代 LuCI：rpcd 重载加载新 ACL，uhttpd 重载扫描新视图
if [ -x /etc/init.d/rpcd ]; then /etc/init.d/rpcd restart >/dev/null 2>&1 || true; fi
if [ -x /etc/init.d/uhttpd ]; then
  /etc/init.d/uhttpd restart >/dev/null 2>&1 || true
  log "已重启 rpcd / uhttpd 刷新 LuCI 菜单"
fi

# ============================================================
# 9. 启动 + 健康检查
# ============================================================
line
log "启动服务 ..."
"$INIT" enable || warn "设置开机自启失败（不影响本次启动）"
"$INIT" restart 2>&1 || "$INIT" start 2>&1 || warn "服务启动命令执行失败"
sleep 3

# 端口以 Rust 实际读取的为准：优先 UCI（现已通过 CTYUN_PORT 传给程序）。
# 兜底：若程序仍在旧数据目录里用了别的端口，扫监听端口确认真实端口。
ACTUAL_PORT="$PORT"
if ! curl -fsS --max-time 4 "http://127.0.0.1:${ACTUAL_PORT}/health" >/dev/null 2>&1; then
  for p in "$PORT" 8571; do
    if curl -fsS --max-time 2 "http://127.0.0.1:${p}/health" >/dev/null 2>&1; then
      ACTUAL_PORT="$p"; break
    fi
  done
fi

if curl -fsS --max-time 4 "http://127.0.0.1:${ACTUAL_PORT}/health" >/dev/null 2>&1; then
  log "健康检查: 通过 (端口 ${ACTUAL_PORT})"
else
  warn "健康检查未通过，开始诊断 ..."
  warn "  进程状态: $(ps -w 2>/dev/null | grep '[c]tyun-dashboard' | head -2)"
  warn "  监听端口: $(netstat -tln 2>/dev/null | grep -E ':(${PORT}|8571) ' || echo '无')"
  warn "  最近日志: $(logread 2>/dev/null | grep -i ctyun | tail -5)"
  warn "  手动排查: /etc/init.d/ctyun-dashboard restart; logread -f | grep ctyun"
fi

line
log "安装完成!"
log " 设备       : ${DEV_MODEL} (${ARCH_RAW}, ${MEM_MB}MB 内存)"
log " 网络       : LAN ${LAN_IP} / 网关 ${GW:-未知} / DNS ${DNS:-未知}"
log " 独立面板   : http://${LAN_IP}:${PORT}"
log " LuCI 菜单  : 服务 -> 天翼云电脑"
log " 访问方式   : 本地服务免登录，直接打开即可（如需鉴权可在系统设置开启）"
log " 服务管理   : /etc/init.d/ctyun-dashboard {start|stop|restart}"
log " 卸载       : sh -c \"\$(wget -4 -qO- ${BASE}/uninstall.sh)\""
line
