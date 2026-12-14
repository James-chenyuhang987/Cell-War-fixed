#!/usr/bin/env bash
# r2_upload.sh —— 把热更补丁与 manifest 传到 Cloudflare R2（Kevin 2026-12-14：桶 s2i2-hotupdate，公网 https://dl.s2i2.si/）
#
# 用法（仓库根目录；平时由 tools/build_patch.sh 调，不用手跑）：
#   tools/r2_upload.sh check                              # 只读：凭证能不能用、桶连不连得上
#   tools/r2_upload.sh selftest                           # 传一个小文件 → 从公网读回 → 删掉（建好令牌后跑一次）
#   tools/r2_upload.sh pck <dist/patch/patch-<版本号>.pck>  # 传补丁包；同名已经在 R2 上就拒绝
#   tools/r2_upload.sh manifest <latest.json> <latest.json.sig>
#
# **凭证只从环境变量读**，不进仓库、不写进任何文件：
#   R2_ACCOUNT_ID         Cloudflare 账号 ID（S3 端点是 https://<它>.r2.cloudflarestorage.com）
#   R2_ACCESS_KEY_ID      R2 API 令牌的 Access Key ID —— 令牌只给 s2i2-hotupdate 这一个桶的「对象读写」
#   R2_SECRET_ACCESS_KEY  同一个令牌的 Secret Access Key
# 推荐放在 ~/.cellwar/r2.env（chmod 600，和补丁签名私钥放一起），发补丁前先：
#   set -a; . ~/.cellwar/r2.env; set +a
# 令牌泄漏的最坏后果是有人改 / 删桶里的文件：改过的 manifest 验不过签名、换过的包对不上 SHA-256，
# 客户端一律不装 —— 只会暂时收不到更新，装不上别人的代码。泄漏了就在 Cloudflare 后台作废、换一个。
#
# **地址不在这儿写**：公网前缀与对象键前缀都从 game/scripts/boot.gd 的 UPDATE_BASE 读
#（https://dl.s2i2.si/cellwar/ → 键 cellwar/…），客户端与脚本只有一份，改它就是全量发版。
#
# 走 R2 的 S3 兼容接口，用 curl 自带的 --aws-sigv4 签名（macOS 自带的 curl 就支持），不用装 wrangler / aws。
#
# 缓存口径（自定义域前面是 Cloudflare 缓存）：
#   · 补丁包名带版本号、内容永不变 → Cache-Control: public, max-age=31536000, immutable。
#     所以**同名绝不覆盖**：版本号只精确到分钟，同一分钟打两次会撞名，覆盖了边缘节点还会接着发旧字节
#   · latest.json / .sig 地址固定、每次发补丁都变 → Cache-Control: no-cache；客户端另外带 ?t= 绕缓存。
#     **别给 dl.s2i2.si 配「缓存时忽略查询串」的规则**，不然 ?t= 失效、玩家很久才看到新补丁
# 顺序：包先上、从公网读回逐字节核对，manifest 和签名才上（两个紧挨着传；
# 中间那一瞬客户端可能拿到新 manifest 配旧签名 → 验不过 → 本次跳过、下次启动就好，安全的那一边）。
set -eu
set -o pipefail
cd "$(dirname "$0")/.."

die() { echo "✘ $1" >&2; exit 1; }

BUCKET="s2i2-hotupdate"
BASE_URL="$(tr -d '\r' < game/scripts/boot.gd | sed -nE 's/^const UPDATE_BASE := "([^"]+)"$/\1/p')"
case "$BASE_URL" in
	https://*/*/) ;;
	*) die "读不出 game/scripts/boot.gd 的 UPDATE_BASE（要 https:// 开头、带一层目录、/ 结尾）：'${BASE_URL}'" ;;
esac
HOST_AND_PATH="${BASE_URL#https://}"
PREFIX="${HOST_AND_PATH#*/}"          # 对象键前缀，例：cellwar/

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

need_creds() {
	: "${R2_ACCOUNT_ID:?没设 R2_ACCOUNT_ID（见本文件开头：凭证放 ~/.cellwar/r2.env，先 set -a; . ~/.cellwar/r2.env; set +a）}"
	: "${R2_ACCESS_KEY_ID:?没设 R2_ACCESS_KEY_ID（见本文件开头）}"
	: "${R2_SECRET_ACCESS_KEY:?没设 R2_SECRET_ACCESS_KEY（见本文件开头）}"
	curl --help all 2>/dev/null | grep -q -- '--aws-sigv4' || die "这个 curl 不支持 --aws-sigv4（要 7.75 以上）"
	ENDPOINT="https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
}

## 一次 S3 请求，打印 HTTP 状态码。凭证用 curl 的配置格式从标准输入喂（-K -），**不上命令行** ——
## 命令行参数本机别的用户用 ps 看得见。`$2` 是对象键，或以 ? 开头的查询串（对桶本身发请求）
s3() {   # s3 <方法> <键|?查询串> <响应体写到哪> [curl 其余参数…]
	local method="$1" path="$2" out="$3" url verb
	shift 3
	case "$path" in \?*) url="$ENDPOINT/$BUCKET$path" ;; *) url="$ENDPOINT/$BUCKET/$path" ;; esac
	case "$method" in HEAD) verb=(-I) ;; *) verb=(-X "$method") ;; esac
	printf 'user = "%s:%s"\n' "$R2_ACCESS_KEY_ID" "$R2_SECRET_ACCESS_KEY" |
		curl -sS -K - --aws-sigv4 "aws:amz:auto:s3" --max-time 300 \
			"${verb[@]}" -o "$out" -w '%{http_code}' "$@" "$url"
}

## 传一个文件。带上内容的 SHA-256（x-amz-content-sha256）：R2 收完会自己核，传坏了直接拒收
put() {   # put <键> <本地文件> <Content-Type> <Cache-Control>
	local key="$1" f="$2" resp code
	resp="$(mktemp)"
	code="$(s3 PUT "$key" "$resp" -T "$f" -H "Content-Type: $3" -H "Cache-Control: $4" \
		-H "x-amz-content-sha256: $(sha256 "$f")")" || true
	if [ "$code" != "200" ]; then
		cat "$resp" >&2; rm -f "$resp"
		die "上传 ${key} 失败（HTTP ${code}）"
	fi
	rm -f "$resp"
	echo "  ↑ ${key}（$(wc -c <"$f" | tr -d ' ') 字节）"
}

## 走客户端会走的那条路（公网域名、过 Cloudflare、带 ?t=）读回来，和本地逐字节比
public_matches() {   # public_matches <公网地址> <本地文件>
	local got rc=0
	got="$(mktemp)"
	curl -fsS --max-time 120 "$1?t=$(date +%s)" -o "$got" || rc=1
	[ "$rc" = 0 ] && { cmp -s "$got" "$2" || rc=1; }
	rm -f "$got"
	return "$rc"
}

cmd_check() {
	need_creds
	local resp code
	resp="$(mktemp)"
	## 查询串里的 / 先编码好：SigV4 的规范查询串要求编成 %2F，原样发的话两边算出来的签名可能对不上
	code="$(s3 GET "?list-type=2&max-keys=1&prefix=${PREFIX//\//%2F}" "$resp")" || true
	rm -f "$resp"
	[ "$code" = "200" ] || die "R2 连不上或令牌不对（列 ${BUCKET}/${PREFIX} 回 HTTP ${code}）：核对三个环境变量、令牌有没有这个桶的权限"
	echo "✔ R2 凭证可用：${BUCKET}/${PREFIX} → ${BASE_URL}"
}

cmd_selftest() {
	need_creds
	local f key url resp code hdr ok=1
	f="$(mktemp)"
	echo "cellwar r2 selftest $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$f"
	key="${PREFIX}_selftest/$(date +%s).txt"
	url="https://${HOST_AND_PATH%%/*}/${key}"
	put "$key" "$f" "text/plain; charset=utf-8" "no-cache"
	if public_matches "$url" "$f"; then
		echo "✔ 公网读回一致：${url}"
	else
		echo "✘ 公网读不回来或内容不一致：${url}" >&2
		echo "  （自定义域 ${HOST_AND_PATH%%/*} 有没有接到 ${BUCKET}？公共访问开了没有？）" >&2
		ok=0
	fi
	hdr="$(curl -sSI --max-time 30 "$url?t=$(date +%s)" | tr -d '\r' | grep -iE '^(content-type|cache-control|cf-cache-status):' || true)"
	echo "  响应头：${hdr//$'\n'/ | }"
	resp="$(mktemp)"
	code="$(s3 DELETE "$key" "$resp")" || true
	rm -f "$resp" "$f"
	[ "$code" = "204" ] || [ "$code" = "200" ] || die "测试文件删不掉（HTTP ${code}）：去后台手动删 ${key}"
	echo "  ✕ ${key}（已删）"
	## 读不回来也要先把测试文件删掉，再按失败退出 —— 别让「一次验完」的验收步骤带着红字退 0
	[ "$ok" = 1 ] || die "selftest 没过：能写进桶，但公网读不回来（见上面）"
}

cmd_pck() {
	local f="${1:?用法：tools/r2_upload.sh pck <patch-版本号.pck>}" name key resp code
	name="$(basename "$f")"
	[ -f "$f" ] || die "找不到 ${f}"
	case "$name" in patch-[0-9]*.pck) ;; *) die "只传 patch-<版本号>.pck：${name}" ;; esac
	need_creds
	key="${PREFIX}${name}"
	resp="$(mktemp)"
	code="$(s3 HEAD "$key" "$resp")" || true
	rm -f "$resp"
	case "$code" in
		404) ;;
		200) die "R2 上已经有 ${key}：同名绝不覆盖（补丁包缓存一年，覆盖了玩家会拿到旧字节、校验失败）。隔一分钟再打包" ;;
		*) die "查 ${key} 在不在时回 HTTP ${code}（凭证 / 权限？先跑 tools/r2_upload.sh check）" ;;
	esac
	put "$key" "$f" "application/octet-stream" "public, max-age=31536000, immutable"
	public_matches "${BASE_URL}${name}" "$f" \
		|| die "补丁包传上去了，但从 ${BASE_URL}${name} 读回来不一致 —— manifest 还没动，线上没有变化"
	echo "  ✔ 公网读回一致：${BASE_URL}${name}"
}

cmd_manifest() {
	local json="${1:?用法：tools/r2_upload.sh manifest <latest.json> <latest.json.sig>}" sig="${2:?缺 .sig}" pck
	[ -f "$json" ] && [ -f "$sig" ] || die "找不到 manifest 或签名"
	need_creds
	## manifest 指着的那个包必须已经能从公网下到 —— 先发 manifest 的话，玩家会去下一个还不存在的包
	pck="$(tr -d '\r' < "$json" | sed -nE 's/^ *"pck": *"([^"]+)",?$/\1/p')"
	[ -n "$pck" ] || die "manifest 里读不出 pck 地址"
	curl -fsSI --max-time 30 "$pck?t=$(date +%s)" >/dev/null || die "manifest 指的补丁包公网下不到：${pck}"
	put "${PREFIX}latest.json" "$json" "application/json" "no-cache"
	put "${PREFIX}latest.json.sig" "$sig" "application/octet-stream" "no-cache"
	public_matches "${BASE_URL}latest.json" "$json" && public_matches "${BASE_URL}latest.json.sig" "$sig" \
		|| die "manifest / 签名传上去了，但公网读回来不一致（Cloudflare 缓存？）—— 查清楚再告诉人"
	echo "  ✔ 公网读回一致：${BASE_URL}latest.json（+ .sig）"
}

case "${1:-}" in
	check) cmd_check ;;
	selftest) cmd_selftest ;;
	pck) shift; cmd_pck "$@" ;;
	manifest) shift; cmd_manifest "$@" ;;
	*) die "用法：tools/r2_upload.sh check | selftest | pck <文件> | manifest <latest.json> <latest.json.sig>" ;;
esac
