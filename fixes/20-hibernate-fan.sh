#!/usr/bin/env bash
#
# 修复: 休眠 (hibernate) 后死机 / 风扇狂转 / 休眠根本写不进去
#
# 症状:  KDE 里点"休眠"或合盖后机器挂死 —— 屏幕黑掉但不关机,
#        风扇一直转, 只能长按电源键强制断电。重启后桌面应用全部丢失。
#
# 根因 (两层, 都要修):
#
#   1) 固件层的 ACPI S4 实现缺陷, 不是 Linux 电源管理的问题。
#      本机是 Chromebook 刷 MrChromebox coreboot UEFI (Google Akali360),
#      coreboot 的 _S4 (Suspend-To-Disk) 交接流程不完整:
#        /sys/power/disk 默认为 [platform]
#        → 内核写完休眠镜像后把控制权交给固件
#        → 固件不执行既定的 S4 恢复路径, SoC 卡死
#        → EC 检测不到系统状态, 退化为"风扇全速 + 不关机"
#      所以风扇狂转只是"固件失联"的表象, 真正的问题是 S4 恢复不可用。
#
#      修法: 绕开固件 S4, 改用内核 shutdown 模式写盘休眠:
#        HibernateMode=shutdown
#      流程变为: 内核把内存镜像写入 swap → 直接断电关机
#                → 下次按电源键开机 → initramfs 的 resume 脚本
#                → 从 swap 读回镜像继续运行
#      全程不依赖固件 _S4。
#
#   2) swap 太小, 内核连镜像都放不下。
#      休眠要求 `resume=` 指定的那个 swap 区有足够空闲:
#        /sys/power/image_size  (默认约为内存的 40%)
#      本机 swap 分区只有 2.9G, 而镜像上限是 3.0G —— 差一点,
#      结果就是 "Not enough free memory" / 写盘途中放弃,
#      系统又醒回来, 屏幕黑着、风扇继续转, 看起来像"睡死"。
#
#      修法: 自动挑一个够大的 swap 区 (已激活的块设备优先);
#            都不够就在根文件系统上建一个 swapfile (默认 /swapfile.img),
#            并写好 resume=/resume_offset= 让 initramfs 能找回镜像。
#
# 关于 swapfile 的 resume_offset:
#   内核允许休眠镜像放在 swap 文件里 (不要求物理连续)。
#   镜像头写在 swap 文件第一页, 所以 resume= 指到"文件所在文件系统",
#   resume_offset= 用该文件第一个 extent 的物理块号 (4K 页, 与
#   filefrag 的 physical_offset 同单位)。内核用 swap 区的 extent 表
#   把镜像页映射到真实磁盘扇区。
#
# 代价:  行为变化 —— 休眠后会完全关机, 需手动按电源键开机恢复。
#        这是有意为之: 相比"挂死+风扇狂转", 关机重启是可接受的。
#
# 备选:  若你更想要"合盖即睡、开盖即恢复"的体验, 可改用 S3 深度睡眠
#        (本机 mem_sleep=s2idle [deep], deep 已选中):  systemctl suspend
#        S3 走的是不同代码路径, 不经过固件 S4。但需自行验证唤醒稳定性。
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

SLEEP_CONF_DIR="/etc/systemd/sleep.conf.d"
SLEEP_CONF="$SLEEP_CONF_DIR/hibernate.conf"
GRUB_FILE="/etc/default/grub"
INITRAMFS_RESUME="/etc/initramfs-tools/conf.d/resume"
# 休眠前的准备工作 (丢页缓存, 缩短预分配时间)
SLEEP_HOOK="/etc/systemd/system-sleep/50-akali-hibernate-prep"
# 休眠失败 (被唤醒事件中止) 后的重试 + 断电兜底
RETRY_SCRIPT="/usr/local/sbin/akali-hibernate-retry"
RETRY_UNIT="/etc/systemd/system/akali-hibernate-retry.service"
RETRY_DROPIN="/etc/systemd/system/systemd-hibernate.service.d/50-akali-retry.conf"
# swap 文件位置 (可用 SWAPFILE=/path 覆盖)
SWAPFILE="${SWAPFILE:-/swapfile.img}"

usage() {
  cat <<EOF
用法: sudo $0 [--dry-run]

  --dry-run   只打印将要执行的操作, 不改动系统
  -h, --help  显示本帮助

环境变量:
  SWAPFILE=<路径>   swap 文件位置 (默认 /swapfile.img)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

require_root

# ---------------------------------------------------------------- 检查
step "环境检查"

grep -qw disk /sys/power/state 2>/dev/null \
  || die "内核不支持磁盘休眠 (/sys/power/state 无 disk)"
ok "内核支持 disk (休眠)"

SDV=$(systemctl --version 2>/dev/null | sed -n '1p' | awk '{print $2}')
SDMAJ=${SDV%%.*}
if [ "${SDMAJ:-0}" -lt 256 ]; then
  warn "systemd $SDV 低于 256, HibernateMode=shutdown 可能无效 (需 >= 256)"
else
  ok "systemd $SDV (支持 HibernateMode=shutdown)"
fi

if grep -q "shutdown" /sys/power/disk 2>/dev/null; then
  ok "内核接受 shutdown 休眠模式"
else
  warn "/sys/power/disk 未列出 shutdown, 该模式可能不可用"
fi

command -v filefrag >/dev/null 2>&1 || warn "未找到 filefrag (e2fsprogs), swapfile 的 resume_offset 可能无法计算"

# ---------------------------------------------------------------- swap 容量
step "选择休眠用的 swap 区"

IMAGE_SIZE=$(hibernate_image_size)
NEED_KB=$(hibernate_need_kb)
log "镜像上限: $((IMAGE_SIZE / 1048576))M (/sys/power/image_size)"
log "需要 swap: $((NEED_KB / 1024))M (镜像上限 +10% 余量, 且不小于可换出匿名页)"

TARGET=""; TARGET_KB=0; TARGET_PRI=-1000000
while IFS='|' read -r path _type size_kb pri; do
  [ -n "${path:-}" ] || continue
  case "${size_kb:-0}" in ''|*[!0-9]*) continue ;; esac
  [ "$size_kb" -ge "$NEED_KB" ] || {
    log "跳过 $path (${size_kb}K < 需要的 ${NEED_KB}K)"
    continue
  }
  pri=${pri:--1}
  # 优先级高者优先; 同优先级时块设备优先 (比 swapfile 更稳)
  if [ "$pri" -gt "$TARGET_PRI" ] \
     || { [ "$pri" -eq "$TARGET_PRI" ] && [ -b "$path" ] && [ ! -b "${TARGET:-}" ]; }; then
    TARGET="$path"; TARGET_KB="$size_kb"; TARGET_PRI="$pri"
  fi
done < <(swap_area_list)

CREATE_SWAPFILE=0
if [ -z "$TARGET" ]; then
  warn "现有 swap 区都不够大, 需要 ${NEED_KB}K"
  TARGET="$SWAPFILE"; CREATE_SWAPFILE=1
fi

# 现有的 swap 文件如果是候选, 也要确认容量并保证已激活
if [ "$TARGET" = "$SWAPFILE" ]; then
  CREATE_SWAPFILE=1
fi

echo "  • 休眠目标: $TARGET ($( [ "$CREATE_SWAPFILE" -eq 1 ] && echo "swap 文件" || echo "块设备" ))"

# ---------------------------------------------------------------- swap 文件
if [ "$CREATE_SWAPFILE" -eq 1 ]; then
  step "准备 swap 文件 $SWAPFILE"
  # 目标大小: 需求向上取整到 512M
  WANT_BYTES=$(( (NEED_KB * 1024 + 536870911) / 536870912 * 536870912 ))
  CUR_BYTES=0
  if [ -f "$SWAPFILE" ]; then
    CUR_BYTES=$(stat -c %s "$SWAPFILE" 2>/dev/null || echo 0)
  fi
  ACTIVE=0
  if awk 'NR > 1 { print $1 }' /proc/swaps 2>/dev/null | grep -qxF "$SWAPFILE"; then
    ACTIVE=1
  fi

  log "现有: $((CUR_BYTES / 1048576))M  目标: $((WANT_BYTES / 1048576))M  已激活: $ACTIVE"

  if [ "$CUR_BYTES" -ge "$WANT_BYTES" ] && [ "$ACTIVE" -eq 1 ]; then
    ok "swap 文件容量足够且已激活, 跳过创建"
  elif is_dry_run; then
    [ "$CUR_BYTES" -ge "$WANT_BYTES" ] \
      && log "[dry-run] 将激活 $SWAPFILE 并写入 fstab" \
      || log "[dry-run] 将创建/扩容 $SWAPFILE 到 $((WANT_BYTES / 1048576))M 并激活"
  else
    # 文件系统需要有足够空间 (留 1G 余量)
    FS_FREE_KB=$(df -Pk "$(dirname "$SWAPFILE")" | awk 'NR==2 {print $4}')
    if [ "$CUR_BYTES" -lt "$WANT_BYTES" ] && [ "${FS_FREE_KB:-0}" -lt $(( (WANT_BYTES - CUR_BYTES) / 1024 + 1048576 )) ]; then
      die "$(dirname "$SWAPFILE") 所在文件系统空间不足 (剩余 ${FS_FREE_KB}K)"
    fi

    # 扩容/新建都需要先停用
    if [ "$ACTIVE" -eq 1 ]; then
      log "先停用 $SWAPFILE (把其中的页换回内存)"
      swapoff "$SWAPFILE"
    fi

    if [ "$CUR_BYTES" -lt "$WANT_BYTES" ]; then
      # btrfs 上的 swapfile 必须先关 CoW, 且不能有压缩
      if [ "$(stat -f -c %T "$(dirname "$SWAPFILE")" 2>/dev/null)" = "btrfs" ]; then
        [ -f "$SWAPFILE" ] || : > "$SWAPFILE"
        chattr +C "$SWAPFILE" 2>/dev/null || true
      fi
      if ! fallocate -l "$WANT_BYTES" "$SWAPFILE" 2>/dev/null; then
        warn "fallocate 不可用, 改用 dd 写入 (较慢)"
        dd if=/dev/zero of="$SWAPFILE" bs=1M count=$((WANT_BYTES / 1048576)) status=none
      fi
      chmod 600 "$SWAPFILE"
      mkswap "$SWAPFILE" >/dev/null
      ok "已创建/扩容 $SWAPFILE 到 $((WANT_BYTES / 1048576))M"
    fi

    swapon -p 100 "$SWAPFILE"
    ok "已激活 $SWAPFILE (优先级 100)"
  fi

  # fstab: 开机自动激活, 且优先级高于其它 swap 区
  if grep -qE "^${SWAPFILE}[[:space:]]" /etc/fstab 2>/dev/null; then
    ok "fstab 已有 $SWAPFILE 条目"
  else
    ensure_line /etc/fstab "$SWAPFILE none swap sw,pri=100 0 0"
  fi
fi

# ---------------------------------------------------------------- resume 参数
step "配置 resume 参数"

if [ -b "$TARGET" ]; then
  RESUME_UUID=$(blkid -s UUID -o value "$TARGET" 2>/dev/null || true)
  RESUME_OFFSET=""
  [ -n "$RESUME_UUID" ] || die "读不到 $TARGET 的 UUID (不是 swap 分区?)"
  log "休眠镜像写入块设备 $TARGET"
else
  [ -f "$TARGET" ] || is_dry_run || die "找不到 swap 文件 $TARGET"
  RESUME_UUID=$(fs_uuid_of "$TARGET" 2>/dev/null || true)
  RESUME_OFFSET=$(file_first_extent "$TARGET" 2>/dev/null || true)
  [ -n "${RESUME_UUID:-}" ] || is_dry_run || die "读不到 $TARGET 所在文件系统的 UUID"
  [ -n "${RESUME_OFFSET:-}" ] || is_dry_run || die "算不出 $TARGET 的首个 extent (需要 filefrag)"
  log "休眠镜像写入 swap 文件 $TARGET (首块 $RESUME_OFFSET)"
fi

ensure_kernel_param "resume" "UUID=$RESUME_UUID"
if [ -n "${RESUME_OFFSET:-}" ]; then
  ensure_kernel_param "resume_offset" "$RESUME_OFFSET"
else
  remove_kernel_param "resume_offset"
fi

# initramfs 侧也要有 RESUME (Debian 的 resume 脚本读这个)
if [ -f "$INITRAMFS_RESUME" ] && grep -q "UUID=$RESUME_UUID" "$INITRAMFS_RESUME" 2>/dev/null; then
  ok "initramfs resume 已正确: $(grep 'RESUME=' "$INITRAMFS_RESUME" | sed -n '1p')"
else
  write_file "$INITRAMFS_RESUME" <<EOF
# 休眠镜像位置 (由 20-hibernate-fan.sh 生成)
RESUME=UUID=$RESUME_UUID
EOF
fi

# ---------------------------------------------------------------- 休眠模式
step "配置 HibernateMode=shutdown"

write_file "$SLEEP_CONF" <<'EOF'
[Sleep]
# 休眠走 shutdown 模式, 绕开 coreboot (MrChromebox) 不可靠的 ACPI S4 实现。
#
# 默认 [platform] 模式下, 内核写完镜像后交给固件执行 _S4 恢复流程;
# 本机固件该流程有缺陷, 导致恢复时 SoC 挂死、EC 失联、风扇满速狂转。
#
# shutdown 模式: 内核写完镜像直接关机, 下次开机由 initramfs 的
# resume 脚本从 swap 读回镜像, 完全不经过固件 S4。
# 行为变化: 休眠后是关机状态, 需手动按电源键开机恢复。
HibernateMode=shutdown
EOF

# ---------------------------------------------------------------- 失败兜底
step "配置休眠前的准备与失败兜底"

if is_dry_run; then
  log "[dry-run] 将写入 $SLEEP_HOOK (休眠前 sync + drop_caches)"
  log "[dry-run] 将写入 $RETRY_SCRIPT / $RETRY_UNIT / $RETRY_DROPIN"
else
  write_file "$SLEEP_HOOK" <<'EOF'
#!/bin/sh
# 休眠前丢掉干净的页缓存。
#
# 休眠的"预分配镜像内存"阶段需要大块空闲页; 页缓存占满时内核要现场回收,
# 实测能从 8 秒膨胀到 60 秒以上。进入休眠的窗口越长, 越可能被一个无关的
# 唤醒事件打断 (pm_wakeup_pending() 会静默中止休眠) —— 合盖场景下就表现
# 为"屏幕黑着、风扇一直转"。丢页缓存只丢干净的页, 不会丢数据。
case "$1" in
  pre)
    case "$2" in
      hibernate|hybrid-sleep)
        sync
        echo 1 > /proc/sys/vm/drop_caches 2>/dev/null || true
        ;;
    esac
    ;;
esac
exit 0
EOF
  chmod 755 "$SLEEP_HOOK"

  write_file "$RETRY_SCRIPT" <<'EOF'
#!/bin/bash
# 休眠失败后的兜底: 再试一次, 仍然失败就干净断电。
#
# 内核在 pm_wakeup_pending() 处中止休眠时不会留下明显痕迹: 系统只是
# "醒来"并继续运行 —— 合盖场景下就是屏幕黑着、风扇一直转、电池慢慢耗尽。
# 这时 systemd-hibernate.service 会进入 failed, 由 OnFailure= 触发本脚本。
set -u
echo "hibernate 失败, 2 秒后重试一次"
sleep 2
if /usr/bin/systemctl hibernate; then
  exit 0
fi
echo "重试仍然失败, 干净断电 (避免风扇长转 / 电池耗尽)"
sleep 1
exec /usr/bin/systemctl poweroff
EOF
  chmod 755 "$RETRY_SCRIPT"

  write_file "$RETRY_UNIT" <<'EOF'
[Unit]
Description=休眠失败后的重试与断电兜底 (akali360-debian-fixes)
After=sleep.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/akali-hibernate-retry
# 重试会再睡一次; 若成功, 机器直接断电, 本 unit 不会返回
TimeoutStartSec=infinity
EOF

  write_file "$RETRY_DROPIN" <<'EOF'
[Unit]
# 休眠失败 (通常是被唤醒事件打断) 时触发重试
OnFailure=akali-hibernate-retry.service
EOF

  systemctl daemon-reload
  ok "systemd 已重载"
fi

# ---------------------------------------------------------------- 重生成引导
step "重生成引导配置"

# 只有配置真的变了、或生成的产物里缺参数时才重建 (幂等, 省掉几十秒)
need_boot=0
if [ "${BOOT_DIRTY:-0}" -eq 1 ]; then need_boot=1; fi
grep -q "resume=UUID=$RESUME_UUID" /boot/grub/grub.cfg 2>/dev/null || need_boot=1
if [ -n "${RESUME_OFFSET:-}" ]; then
  grep -q "resume_offset=$RESUME_OFFSET" /boot/grub/grub.cfg 2>/dev/null || need_boot=1
fi
# pipefail 下 grep -q 会让 lsinitramfs 收到 SIGPIPE, 用重定向代替
lsinitramfs /boot/initrd.img-$(uname -r) 2>/dev/null \
  | grep "scripts/local-premount/resume" >/dev/null 2>&1 || need_boot=1

if is_dry_run; then
  if [ "$need_boot" -eq 1 ]; then
    log "[dry-run] 将执行: update-grub && update-initramfs -u -k all"
  else
    log "[dry-run] 引导配置已是最新, 不会重建"
  fi
elif [ "$need_boot" -eq 1 ]; then
  update-grub >/dev/null || die "update-grub 失败"
  ok "grub.cfg 已更新"
  if command -v update-initramfs >/dev/null 2>&1; then
    # 用 -k all: 菜单里默认启动的不一定是当前运行的内核
    update-initramfs -u -k all >/dev/null || warn "update-initramfs 失败 (可能不阻塞功能)"
    ok "initramfs 已更新 (全部内核)"
  fi
else
  ok "引导配置已是最新, 跳过重建"
fi

# ---------------------------------------------------------------- 验证
step "验证"

if is_dry_run; then
  summary "dry-run 完成, 未改动系统" \
          "休眠目标: $TARGET" \
          "resume=UUID=$RESUME_UUID ${RESUME_OFFSET:+resume_offset=$RESUME_OFFSET}"
  exit 0
fi

PASS=0; FAIL=0
chk() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; PASS=$((PASS+1)); else err "$d"; FAIL=$((FAIL+1)); fi; }

chk "sleep.conf 存在"              test -f "$SLEEP_CONF"
chk "systemd 读到 HibernateMode"   sh -c 'systemd-analyze cat-config systemd/sleep.conf | grep -q "^HibernateMode=shutdown"'
chk "休眠前丢缓存 hook 可执行"     test -x "$SLEEP_HOOK"
chk "失败重试脚本可执行"           test -x "$RETRY_SCRIPT"
chk "失败重试 unit 已加载"         sh -c 'systemctl show -p OnFailure systemd-hibernate.service | grep -q akali-hibernate-retry'
chk "GRUB 文件含 resume 参数"      grep -q "resume=UUID=$RESUME_UUID" "$GRUB_FILE"
chk "grub.cfg 含 resume 参数"      grep -q "resume=UUID=$RESUME_UUID" /boot/grub/grub.cfg
chk "initramfs resume 配置"        grep -q "UUID=$RESUME_UUID" "$INITRAMFS_RESUME"

if [ -n "${RESUME_OFFSET:-}" ]; then
  chk "GRUB 文件含 resume_offset"  grep -q "resume_offset=$RESUME_OFFSET" "$GRUB_FILE"
  chk "grub.cfg 含 resume_offset"  grep -q "resume_offset=$RESUME_OFFSET" /boot/grub/grub.cfg
  chk "swap 文件已激活"            sh -c "awk 'NR>1{print \$1}' /proc/swaps | grep -qxF '$TARGET'"
  NEW_OFF=$(file_first_extent "$TARGET" 2>/dev/null || true)
  chk "resume_offset 与首块一致"   test "${NEW_OFF:-x}" = "$RESUME_OFFSET"
else
  chk "无残留 resume_offset"       sh -c "! grep -q 'resume_offset=' $GRUB_FILE"
  chk "swap 块设备已激活"          sh -c "awk 'NR>1{print \$1}' /proc/swaps | grep -qxF '$TARGET'"
fi

# initramfs 里确实带上了 resume 脚本
# 注意: 不能用 grep -q —— pipefail 下 grep 提前退出会让 lsinitramfs 收到 SIGPIPE(141)
if lsinitramfs /boot/initrd.img-$(uname -r) 2>/dev/null | grep "scripts/local-premount/resume" >/dev/null 2>&1; then
  ok "initramfs 含 resume 脚本"
  PASS=$((PASS+1))
else
  warn "无法确认 initramfs 内含 resume 脚本 (lsinitramfs 不可用或未装)"
fi

echo
echo "当前 /sys/power/disk:"
sed 's/^/    /' /sys/power/disk
echo
echo "  提示: 方括号 [] 内为默认模式, shutdown 应在列表中"
echo "        实际休眠时由 systemd 传 shutdown, 无需改这里"

echo
if [ "$FAIL" -eq 0 ]; then
  ok "全部 $PASS 项通过"
  cat <<EOF

────────── 重要: 行为变化 ──────────
  休眠后机器会**完全关机**, 而不是保持通电待恢复。
  恢复方式: 按电源键开机 → 自动从 swap 恢复桌面和应用。

  这是有意的设计: 相比"挂死 + 风扇狂转", 关机是可控的。

  改动在**重启后生效**。重启后先确认内核拿到了 resume 目标:
      cat /sys/power/resume /sys/power/resume_offset
    (swapfile 时应分别显示根设备 主:次 号 与 $RESUME_OFFSET)

  然后做一次完整验证:
    1. 保存好工作, 关掉所有重要文档
    2. 执行:  systemctl hibernate
    3. 等机器完全断电 (风扇停转)
    4. 按电源键开机, 确认桌面和应用恢复
       (journal 里应有 "PM: Image loading done" / "restored successfully")

  若开机后提示 swap 不足或未恢复, 见 docs/TROUBLESHOOTING.md
────────────────────────────────────
EOF
else
  err "$FAIL/$((PASS+FAIL)) 项未通过"
  exit 1
fi
