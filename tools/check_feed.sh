#!/usr/bin/env bash
# check_feed.sh —— 站在客户端的位置，把一条热更线验一遍（只读，什么都不改）
#
# 用法（仓库根目录）：
#   tools/check_feed.sh                   # 验本树启动器读的那份 manifest
#   tools/check_feed.sh <manifest 地址>    # 验别的地址
#   EXPECT=dist/patch/latest.json tools/check_feed.sh   # 另外核线上那份（连同 .sig）就是本地这一份
#
# 走的步子和客户端一样：
#   1. 取 manifest 与签名（带 ?t= 绕缓存）；
#   2. 用**本树的** boot.gd / patch_state.gd 跑 tests/patch_live.gd 的六条判定
#      （验签、解析、下载地址在白名单里、全新客户端会装、装过不重下、更老的包提示去下完整包）；
#   3. 按 manifest 里的地址把补丁包下下来，核 SHA-256 —— 客户端挂载之前核的就是这个。
#
# 判定用的是本树的启动器，所以**验哪一代客户端，就在哪棵树里跑**（2026-12-14 热更迁 R2 之后两代并行）：
#   · 这一代（R2，https://dl.s2i2.si/cellwar/）：p8 / main 树，不带参数
#   · 上一代 09-19-4（旧服务器 https://cellwar.jiling.chat/cellwar/）：hotfix 树，不带参数
#   · 交叉验：在 hotfix 树里拿 R2 那份地址跑 → 应当在白名单那一条红（旧客户端不会去装 R2 上的补丁，这是预期）
# tools/build_patch.sh 发完会自己调它；平时想确认「线上那份玩家到底会不会装」也直接跑。
set -eu
set -o pipefail
cd "$(dirname "$0")/.."
GODOT="${GODOT:-/d/Godot/Godot_v4.5-stable_win64.exe/Godot_v4.5-stable_win64_console.exe}"

die() { echo "✘ $1" >&2; exit 1; }
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

[ -x "$GODOT" ] || die "找不到 Godot：${GODOT}（用 GODOT=... 指定）"
## 本树启动器写死的那个前缀：这一代叫 UPDATE_BASE，上一代（hotfix 树）叫 SELF_HOST
BASE_URL="$(tr -d '\r' < game/scripts/boot.gd | sed -nE 's/^const (UPDATE_BASE|SELF_HOST) := "([^"]+)"$/\2/p' | head -1)"
[ -n "$BASE_URL" ] || die "读不出 game/scripts/boot.gd 的下载地址常量"
MANIFEST="${1:-${BASE_URL}latest.json}"
MIN_BASE="$(grep -oE '^const BASE_BUILD := [0-9]+' game/scripts/patch_state.gd | grep -oE '[0-9]+$')"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STAMP="$(date +%s)"
echo "取 ${MANIFEST}（本树基线 ${MIN_BASE}）…"
curl -fsS --max-time 30 "$MANIFEST?t=$STAMP" -o "$TMP/latest.json" || die "取不到 manifest：${MANIFEST}"
curl -fsS --max-time 30 "$MANIFEST.sig?t=$STAMP" -o "$TMP/latest.json.sig" || die "取不到签名：${MANIFEST}.sig"
## build_patch.sh 发完调它时传 EXPECT=<刚传上去的 latest.json>：线上那份必须就是它（连同 .sig）。
## 不核的话，上传落到了别处（ssh 别名指错机器 / nginx 换了 root / 中间有缓存），读回来的是上一份、
## 照样合法的 manifest —— 六条全过、报「全部就位」，玩家其实收不到新补丁
if [ -n "${EXPECT:-}" ]; then
	cmp -s "$TMP/latest.json" "$EXPECT" && cmp -s "$TMP/latest.json.sig" "$EXPECT.sig" \
		|| die "线上那份不是刚传上去的这一份（${MANIFEST} ≠ ${EXPECT}）—— 上传落到别处了，或者中间有缓存"
	echo "  线上 manifest 与签名就是刚传的这一份"
fi
"$GODOT" --headless --path game --script res://tests/patch_live.gd -- "$TMP/latest.json" "$TMP/latest.json.sig" "$MIN_BASE" \
	|| die "这一代客户端不认这份 manifest（哪一条不对看上面）—— 玩家收不到这个补丁"

PCK_URL="$(tr -d '\r' < "$TMP/latest.json" | sed -nE 's/^ *"pck": *"([^"]+)",?$/\1/p')"
WANT="$(tr -d '\r' < "$TMP/latest.json" | sed -nE 's/^ *"sha256": *"([0-9a-f]{64})",?$/\1/p')"
[ -n "$PCK_URL" ] && [ -n "$WANT" ] || die "manifest 里读不出 pck / sha256"
echo "下 ${PCK_URL} …"
curl -fsS --max-time 120 "$PCK_URL" -o "$TMP/patch.pck" || die "manifest 指的补丁包下不来：${PCK_URL}"
GOT="$(sha256 "$TMP/patch.pck")"
[ "$GOT" = "$WANT" ] || die "补丁包对不上 manifest 的 SHA-256（下到 ${GOT}）—— 客户端会提示「校验失败」、跳过这次更新"
echo "✔ 这条线是好的：manifest 验签过、这一代客户端会装、补丁包 $(wc -c <"$TMP/patch.pck" | tr -d ' ') 字节、SHA-256 对得上"
