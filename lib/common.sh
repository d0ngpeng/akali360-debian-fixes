#!/usr/bin/env bash
# 公共函数库 —— 被 fixes/*.sh 复用
# 设计原则: 不硬编码任何机器相关值 (swap UUID / 盘符 / 挂载点 / 主机名),
#           全部运行时自动探测, 以便公开分发与跨机复用。

set -o pipefail
# 注意: 开启 pipefail 后, "生产者 | head -1" 会因 head 提前关闭管道触发 SIGPIPE,
#       整条管道返回 141 并被 set -e 终止 (例如 tar -tf 156MB 的源码包)。
#       取首行请一律使用:  ... | sed -n '1p'   (sed 会读完输入, 不产生 SIGPIPE)

# ---------- 输出 ----------
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YLW=$'\033[33m'; C_BLU=$'\033[34m'; C_BLD=$'\033[1m'
else
  C_RESET=; C_RED=; C_GRN=; C_YLW=; C_BLU=; C_BLD=
fi

log()   { printf '%s[·]%s %s\n' "$C_BLU" "$C_RESET" "$*"; }
ok()    { printf '%s[✓]%s %s\n' "$C_GRN" "$C_RESET" "$*"; }
warn()  { printf '%s[!]%s %s\n' "$C_YLW" "$C_RESET" "$*" >&2; }
err()   { printf '%s[✗]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
step()  { printf '\n%s== %s ==%s\n' "$C_BLD" "$*" "$C_RESET"; }
die()   { err "$*"; exit 1; }

# ---------- root ----------
require_root() {
  [ "$EUID" -eq 0 ] || die "需要 root 权限, 请用: sudo $0 $*"
}

# ---------- 干跑 ----------
# 用法: if is_dry_run; then log "将执行 ..."; else 真正执行; fi
DRY_RUN=0
# 引导相关文件是否被改动 (供调用方决定要不要重建 grub/initramfs)
BOOT_DIRTY=0
is_dry_run() { [ "$DRY_RUN" -eq 1 ]; }

# 写文件 (自动备份 + 支持干跑)
# write_file <目标路径> <内容通过 stdin>
write_file() {
  local target="$1" tmp
  tmp=$(mktemp)
  cat > "$tmp"
  if is_dry_run; then
    log "[dry-run] 将写入 $target:"
    sed 's/^/        | /' "$tmp"
    rm -f "$tmp"; return 0
  fi
  if [ -f "$target" ] && ! cmp -s "$tmp" "$target"; then
    local bak="${target}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -p "$target" "$bak"
    log "已备份 $target -> ${bak##*/}"
  fi
  local changed=1
  if [ -f "$target" ] && cmp -s "$tmp" "$target"; then changed=0; fi
  mkdir -p "$(dirname "$target")"
  cat "$tmp" > "$target"
  rm -f "$tmp"
  if [ "$changed" -eq 1 ]; then
    BOOT_DIRTY=1
    ok "写入 $target"
  else
    ok "内容已是最新: $target"
  fi
}

# 幂等: 若目标内容与期望一致则跳过
# content_is <目标路径> ; 期望内容走 stdin
content_is() {
  local target="$1" tmp
  tmp=$(mktemp); cat > "$tmp"
  [ -f "$target" ] && cmp -s "$tmp" "$target"
  local r=$?; rm -f "$tmp"; return $r
}

# 在配置文件里确保某行存在 (幂等)
# ensure_line <文件> <行> [在某模式后插入]
ensure_line() {
  local file="$1" line="$2" after="${3:-}"
  if [ -f "$file" ] && grep -qxF "$line" "$file"; then
    ok "已存在 (跳过): $line"
    return 0
  fi
  if is_dry_run; then log "[dry-run] 将向 $file 追加: $line"; return 0; fi
  [ -f "$file" ] || { mkdir -p "$(dirname "$file")"; touch "$file"; }
  local bak="${file}.bak.$(date +%Y%m%d-%H%M%S)"
  [ -f "$file" ] && [ -s "$file" ] && cp -p "$file" "$bak" && log "已备份 ${bak##*/}"
  if [ -n "$after" ] && grep -q "$after" "$file"; then
    # 插到匹配行之后
    awk -v l="$line" -v p="$after" '{print} $0 ~ p && !done {print l; done=1}' "$file" > "$file.tmp"
    mv "$file.tmp" "$file"
  else
    printf '%s\n' "$line" >> "$file"
  fi
  ok "已添加: $line"
}

# 从 GRUB_CMDLINE_LINUX 里删除某个参数 (自动去重)
# remove_kernel_param <参数名>   例如 resume_offset
remove_kernel_param() {
  local key="$1"
  local file=/etc/default/grub
  [ -f "$file" ] || return 0
  local current new
  current=$(grep -E '^GRUB_CMDLINE_LINUX=' "$file" | sed -n '1p' | sed -E 's/^GRUB_CMDLINE_LINUX="(.*)"$/\1/')
  echo " $current " | grep -q " ${key}=" || { ok "内核参数本就不存在: ${key}"; return 0; }
  new=$(echo "$current" | tr ' ' '\n' | grep -v "^${key}=" | tr '\n' ' ' | sed 's/ *$//')
  if is_dry_run; then
    log "[dry-run] GRUB_CMDLINE_LINUX 将变为: \"$new\""
    return 0
  fi
  local bak="${file}.bak.$(date +%Y%m%d-%H%M%S)"
  cp -p "$file" "$bak"; log "已备份 ${bak##*/}"
  sed -i "s|^GRUB_CMDLINE_LINUX=\".*\"|GRUB_CMDLINE_LINUX=\"${new}\"|" "$file"
  BOOT_DIRTY=1
  ok "已移除内核参数 ${key}"
}

# 从 GRUB_CMDLINE_LINUX 里确保某参数存在 (自动去重)
# ensure_kernel_param <参数名> <值>   例如 resume UUID=xxx
ensure_kernel_param() {
  local key="$1" val="$2"
  local file=/etc/default/grub
  [ -f "$file" ] || die "找不到 $file"
  local current new
  current=$(grep -E '^GRUB_CMDLINE_LINUX=' "$file" | sed -n '1p' | sed -E 's/^GRUB_CMDLINE_LINUX="(.*)"$/\1/')
  [ -n "$current" ] || die "无法解析 GRUB_CMDLINE_LINUX"
  # 已含正确值则跳过
  if echo " $current " | grep -q " ${key}=${val} "; then
    ok "内核参数已存在: ${key}=${val}"
    return 0
  fi
  # 同名但值不同 → 移除旧的
  new=$(echo "$current" | tr ' ' '\n' | grep -v "^${key}=" | tr '\n' ' ' | sed 's/ *$//')
  new="$new ${key}=${val}"
  if is_dry_run; then
    log "[dry-run] GRUB_CMDLINE_LINUX 将变为: \"$new\""
    return 0
  fi
  local bak="${file}.bak.$(date +%Y%m%d-%H%M%S)"
  cp -p "$file" "$bak"; log "已备份 ${bak##*/}"
  sed -i "s|^GRUB_CMDLINE_LINUX=\".*\"|GRUB_CMDLINE_LINUX=\"${new}\"|" "$file"
  BOOT_DIRTY=1
  ok "已设置 ${key}=${val}"
}

# ---------- 探测 ----------
KVER="$(uname -r)"

# 找出候选 swap 设备 (已激活的优先)
detect_swap_devs() {
  swapon --show=NAME --noheadings 2>/dev/null
  cat /proc/swaps 2>/dev/null | tail -n +2 | awk '{print $1}'
}

# 输出当前 swap 的 UUID (多块时取第一块非文件型的)
detect_swap_uuid() {
  local dev
  for dev in $(detect_swap_devs | sort -u); do
    [ -b "$dev" ] || continue          # 跳过 swap 文件
    local u
    u=$(blkid -s UUID -o value "$dev" 2>/dev/null)
    [ -n "$u" ] && { echo "$u"; return 0; }
  done
  return 1
}

# 输出 GRUB resume= 现有参数值 (用于校验/回退)
current_grub_resume() {
  [ -f /boot/grub/grub.cfg ] || return 1
  grep -oE 'resume=UUID=[0-9a-f-]+' /boot/grub/grub.cfg 2>/dev/null | sed -n '1p' | cut -d= -f3
}

# ---------- 休眠 / swap ----------
# 列出已激活的 swap 区, 每行: 路径|类型|大小kB|优先级
# 类型: partition (块设备) / file (swap 文件)
swap_area_list() {
  awk 'NR > 1 { printf "%s|%s|%s|%s\n", $1, $2, $3, $5 }' /proc/swaps 2>/dev/null
}

# 内核允许的休眠镜像上限 (字节)
hibernate_image_size() {
  cat /sys/power/image_size 2>/dev/null || echo 0
}

# 休眠所需的 swap 容量 (kB)
# 依据: 镜像上限 (/sys/power/image_size) 再留 10% 余量,
#       且不小于当前可换出的匿名页 (AnonPages+Shmem); 下限 1G。
hibernate_need_kb() {
  local img anon need
  img=$(hibernate_image_size)
  anon=$(awk '/^AnonPages:/{a=$2} /^Shmem:/{s=$2} END{print a+s+0}' /proc/meminfo 2>/dev/null)
  need=$(( ${img:-0} / 1024 * 11 / 10 ))
  [ "$need" -ge 1048576 ] || need=1048576
  [ "$need" -ge "${anon:-0}" ] || need=${anon:-0}
  echo "$need"
}

# 某个路径所在文件系统的 UUID
fs_uuid_of() {
  local src
  src=$(findmnt -no SOURCE --target "$1" 2>/dev/null) || return 1
  [ -n "$src" ] || return 1
  blkid -s UUID -o value "$src" 2>/dev/null
}

# swap 文件第一个 extent 的物理块号 (4K 页; 与内核 resume_offset 同单位)
file_first_extent() {
  local f="$1" v
  v=$(filefrag -v "$f" 2>/dev/null | awk '/^ *[0-9]+:/{print $4; exit}')
  case "$v" in *..*) v=${v%%..*} ;; esac
  echo "$v"
}

# 判断系统是否为本机型 (Google Akali360 / Acer Spin 13)
# 用 /sys/class/dmi/id (无需 root); dmidecode 需 root, 非交互场景不可靠
is_akali360() {
  local prod
  prod=$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo "")
  echo "$prod" | grep -qiE 'akali360|spin ?13'
}

# ---------- 结果校验 ----------
check_root() {
  local mp="$1"
  findmnt -n "$mp" >/dev/null 2>&1
}

summary() {
  printf '\n%s──────────── 执行结果 ────────────%s\n' "$C_BLD" "$C_RESET"
  local s
  for s in "$@"; do printf '  %s\n' "$s"; done
}
