#!/usr/bin/env bash
#
# 修复: 合盖只关屏 / 合盖睡死 / 低电量不保护 → 电池耗尽硬断电
#
# 症状:  三种表现, 同一个根因:
#          · 合上盖子后屏幕熄灭, 机器却一直开着, 风扇转, 电池被耗光
#          · 合盖后回来发现机器已经关机, 桌面 / 会话全部丢失
#          · journal 里找不到 PM: suspend entry / PM: hibernation entry
#            (说明根本没睡), 或 hibernation 写到一半被中止
#        更隐蔽的一点: 电量会一路掉到 0, 而不是在低电量时保护。
#
# 根因:
#
#   1) 合盖动作指向了"睡眠(S3)"或"只关屏"。
#      本机 (Chromebook + coreboot) 的 S3 唤醒链路并不可靠:
#      进入 deep 后 EC / 触摸板常常无法唤醒, 表现为"盖子合着、
#      风扇在转、屏幕不亮", 只能长按电源键。
#      PowerDevil 的合盖动作还可能是 64 (TurnOffScreen) —— 只关屏,
#      系统照常运行, 电池自然被耗光。
#          [AC][SuspendAndShutdown]         LidAction=64
#          [Battery][SuspendAndShutdown]    LidAction=64
#      对照上游 daemon/powerdevilenums.h:
#          NoAction=0  Sleep=1  Hibernate=2  Shutdown=8
#          LockScreen=32  TurnOffScreen=64  ToggleScreenOnOff=128
#
#   2) UPower 的关键电量动作是 HybridSleep, 且阈值定在 2%:
#          CriticalPowerAction=HybridSleep
#          PercentageAction=2.0
#      电量读数常常在 3% 停留十几分钟后直接掉电, 2% 根本来不及触发。
#
# 方案:
#   · 合盖 (AC / 电池) → 休眠 (2)。由 20-hibernate-fan.sh 保证
#     休眠可用: swap 足够大、resume= 已配置、HibernateMode=shutdown
#     绕开 coreboot 的 S4 缺陷。休眠写完镜像会真正断电, 风扇停转。
#   · 低电量合盖 → 关机 (8): 电池快耗尽时再写镜像可能来不及,
#     干净关机比硬断电安全。
#   · UPower 7% → 关机, 10% 进入 critical 提示。
#   · logind 兜底同样设为 hibernate (登录界面 / 无 PowerDevil 场景)。
#
# 前置条件: 先跑 fixes/20-hibernate-fan.sh (--only 20)。
#           若检测到休眠不可用, 本脚本会退回 S3 并在结尾明确警告。
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

UPOWER_CONF="/etc/UPower/UPower.conf"
LOGIND_DIR="/etc/systemd/logind.conf.d"
LOGIND_DROPIN="$LOGIND_DIR/10-lid-sleep.conf"
LOGIND_OLD="$LOGIND_DIR/10-lid-hibernate.conf"
SLEEP_CONF="/etc/systemd/sleep.conf.d/hibernate.conf"
STATE_DIR="/var/lib/akali360-fixes"
STATE_FILE="$STATE_DIR/70-sleep-safety.state"

# 目标合盖动作: AC/电池 → 休眠, 低电量 → 关机
LID_AC=2
LID_BATTERY=2
LID_LOW=8

# 目标用户 = 调用 sudo 的人 (PowerDevil 配置在用户家目录)
TARGET_USER="${SUDO_USER:-${USER}}"
TARGET_HOME=$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)

usage() {
  cat <<EOF
用法: sudo $0 [--dry-run] [--restore]

  --dry-run    只打印将执行的操作, 不改动系统
  --restore    恢复修改前的设置 (合盖动作 / UPower / logind)
  -h, --help   显示本帮助

说明: PowerDevil 配置作用于调用 sudo 的用户 ($TARGET_USER)。
      多用户机器请对每个用户分别执行: sudo -u <用户> ... 或 su - <用户> 后运行。
      · 合盖 → 休眠 (需要先跑 fixes/20-hibernate-fan.sh)
      · 低电量合盖 → 关机, 避免镜像写到一半电池先没电
      · UPower 7% → 关机
      · 登录界面合盖 → 休眠 (logind 兜底)
EOF
}

RESTORE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --restore) RESTORE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

require_root

# ---------------------------------------------------------------- 工具函数
# 以目标用户身份读写 powerdevilrc
kread_pd() { # kread_pd <group> <key>
  sudo -u "$TARGET_USER" env HOME="$TARGET_HOME" \
    kreadconfig6 --file powerdevilrc --group "$1" --group SuspendAndShutdown --key "$2" 2>/dev/null
}
kwrite_pd() { # kwrite_pd <group> <key> <value>
  sudo -u "$TARGET_USER" env HOME="$TARGET_HOME" \
    kwriteconfig6 --file powerdevilrc --group "$1" --group SuspendAndShutdown --key "$2" "$3"
}

restart_powerdevil() {
  local uid rt
  uid=$(id -u "$TARGET_USER" 2>/dev/null || true)
  rt="/run/user/${uid:-0}"
  [ -d "$rt" ] || return 0
  sudo -u "$TARGET_USER" env XDG_RUNTIME_DIR="$rt" \
    systemctl --user restart plasma-powerdevil.service 2>/dev/null \
    || warn "plasma-powerdevil 重启失败 (注销重登后同样生效)"
}

lid_desc() {
  case "$1" in
    0) echo "不做任何事" ;;
    1) echo "睡眠(S3)" ;;
    2) echo "休眠" ;;
    8) echo "关机" ;;
    32) echo "锁屏" ;;
    64) echo "仅关闭屏幕" ;;
    128) echo "切换屏幕开关" ;;
    *) echo "未设置" ;;
  esac
}

# 休眠是否真的可用 (看配置, 不看运行时 —— 新 resume 参数要重启才生效)
HIB_REASON=""
hibernate_ready() {
  if ! grep -qw disk /sys/power/state 2>/dev/null; then
    HIB_REASON="内核未提供 disk 休眠"; return 1
  fi
  if ! grep -q '^HibernateMode=shutdown' "$SLEEP_CONF" 2>/dev/null; then
    HIB_REASON="未设置 HibernateMode=shutdown (先跑 fixes/20-hibernate-fan.sh)"; return 1
  fi
  if ! grep -q 'resume=' /etc/default/grub 2>/dev/null; then
    HIB_REASON="grub 缺少 resume= 参数 (先跑 fixes/20-hibernate-fan.sh)"; return 1
  fi
  if ! grep -q 'RESUME=' /etc/initramfs-tools/conf.d/resume 2>/dev/null; then
    HIB_REASON="/etc/initramfs-tools/conf.d/resume 缺失 (先跑 fixes/20-hibernate-fan.sh)"; return 1
  fi

  # 至少有一块 swap 区放得下镜像上限
  local need need_b
  need=$(hibernate_need_kb)
  need_b=$(( need * 1024 ))
  if ! swapon --show=SIZE --noheadings --bytes 2>/dev/null \
       | awk -v n="$need_b" '$1 + 0 >= n { found = 1 } END { exit !found }'; then
    HIB_REASON="没有 >= $((need / 1024))M 的 swap 区"; return 1
  fi
  return 0
}

# ---------------------------------------------------------------- 诊断
step "诊断"

PD_OK=0
if [ -n "$TARGET_HOME" ] && [ -f "$TARGET_HOME/.config/powerdevilrc" ] \
   && command -v kreadconfig6 >/dev/null 2>&1 && command -v kwriteconfig6 >/dev/null 2>&1; then
  PD_OK=1
fi

if [ "$PD_OK" -eq 1 ]; then
  echo "  PowerDevil ($TARGET_USER):"
  for g in AC Battery LowBattery; do
    v=$(kread_pd "$g" LidAction || true)
    printf '    %-11s LidAction=%-4s (%s)\n' "$g" "${v:-?}" "$(lid_desc "${v:-}")"
  done
else
  warn "未找到 PowerDevil 配置或 kwriteconfig6, 将跳过合盖动作设置"
fi

echo "  UPower:"
if [ -f "$UPOWER_CONF" ]; then
  grep -E '^(PercentageLow|PercentageCritical|PercentageAction|CriticalPowerAction|AllowRiskyCriticalPowerAction)=' \
    "$UPOWER_CONF" | sed 's/^/    /'
else
  warn "  未安装 UPower ($UPOWER_CONF 不存在)"
fi

echo "  logind: $(grep -h '^HandleLidSwitch=' "$LOGIND_DROPIN" 2>/dev/null || echo '未设置')"

echo "  休眠能力:"
printf '    /sys/power/state      = %s\n' "$(cat /sys/power/state 2>/dev/null || echo 未知)"
printf '    /sys/power/mem_sleep  = %s\n' "$(cat /sys/power/mem_sleep 2>/dev/null || echo 未知)"
printf '    需要 swap             = %sM (镜像上限 %sM)\n' "$(( $(hibernate_need_kb) / 1024 ))" "$(( $(hibernate_image_size) / 1048576 ))"
swapon --show=NAME,SIZE,PRIO --noheadings 2>/dev/null | sed 's/^/    swap: /'

HIB_OK=0
if hibernate_ready; then
  HIB_OK=1
  echo "    休眠可用性: ✓ 配置就绪"
else
  echo "    休眠可用性: ✗ $HIB_REASON"
fi

# ---------------------------------------------------------------- 恢复
if [ "$RESTORE" -eq 1 ]; then
  step "恢复修改前的设置"
  if is_dry_run; then
    log "[dry-run] 将恢复 PowerDevil / UPower / logind 设置"
    summary "dry-run 完成, 未改动系统"
    exit 0
  fi

  if [ -f "$STATE_FILE" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        lid_*)
          if [ "$PD_OK" -eq 1 ] && [ -n "$v" ]; then
            kwrite_pd "${k#lid_}" LidAction "$v" && ok "LidAction(${k#lid_})=$v"
          fi ;;
        upower_backup)
          [ -f "$v" ] && cp -p "$v" "$UPOWER_CONF" && ok "已恢复 $UPOWER_CONF" ;;
      esac
    done < "$STATE_FILE"
  else
    warn "没有状态文件 $STATE_FILE, PowerDevil/UPower 无法精确恢复"
  fi

  for f in "$LOGIND_DROPIN" "$LOGIND_OLD"; do
    if [ -f "$f" ]; then
      rm -f "$f"
      ok "已删除 $f"
    fi
  done

  restart_powerdevil
  systemctl restart systemd-logind 2>/dev/null || true
  [ -f "$UPOWER_CONF" ] && systemctl restart upower 2>/dev/null || true
  ok "已恢复 (合盖动作 / 低电量动作回到修改前)"
  summary "恢复完成" "重启或注销后完全生效"
  exit 0
fi

# ---------------------------------------------------------------- 应用
step "应用设置"

is_dry_run || mkdir -p "$STATE_DIR"

# 记录原始值 (只记一次, 供 --restore 使用)
if [ "$PD_OK" -eq 1 ] && [ ! -f "$STATE_FILE" ] && ! is_dry_run; then
  {
    for g in AC Battery LowBattery; do
      printf 'lid_%s=%s\n' "$g" "$(kread_pd "$g" LidAction || echo 1)"
    done
    printf 'upower_backup=%s\n' "$(ls -1t "$UPOWER_CONF".bak.* 2>/dev/null | sed -n '1p' || true)"
  } > "$STATE_FILE"
  log "已记录原始值: $STATE_FILE"
fi

# 1) PowerDevil 合盖: AC/电池 → 休眠, 低电量 → 关机
if [ "$HIB_OK" -eq 1 ]; then
  AC_T=$LID_AC; BAT_T=$LID_BATTERY; LOW_T=$LID_LOW
else
  warn "休眠不可用 ($HIB_REASON)"
  warn "为安全起见退回 S3 睡眠: 请先运行 sudo bash fixes/20-hibernate-fan.sh"
  AC_T=1; BAT_T=1; LOW_T=LID_LOW
fi

if [ "$PD_OK" -eq 1 ]; then
  need=0
  [ "$(kread_pd AC LidAction || true)" = "$AC_T" ] || need=$((need + 1))
  [ "$(kread_pd Battery LidAction || true)" = "$BAT_T" ] || need=$((need + 1))
  [ "$(kread_pd LowBattery LidAction || true)" = "$LOW_T" ] || need=$((need + 1))

  if [ "$need" -eq 0 ]; then
    ok "合盖动作已是目标配置 (AC/Battery=$(lid_desc "$AC_T"), LowBattery=$(lid_desc "$LOW_T")), 跳过"
  elif is_dry_run; then
    for pair in "AC:$AC_T" "Battery:$BAT_T" "LowBattery:$LOW_T"; do
      g=${pair%%:*}; target=${pair##*:}
      cur=$(kread_pd "$g" LidAction || true)
      if [ "$cur" = "$target" ]; then
        log "[dry-run] LidAction($g) 已是 $(lid_desc "$target") (跳过)"
      else
        log "[dry-run] LidAction($g): ${cur:-未设置} → $target ($(lid_desc "$target"))"
      fi
    done
  else
    bk="$TARGET_HOME/.config/powerdevilrc.bak.$(date +%Y%m%d-%H%M%S)"
    cp -p "$TARGET_HOME/.config/powerdevilrc" "$bk" 2>/dev/null || true
    chown "$TARGET_USER:" "$bk" 2>/dev/null || true
    log "已备份 powerdevilrc -> ${bk##*/}"

    for pair in "AC:$AC_T" "Battery:$BAT_T" "LowBattery:$LOW_T"; do
      g=${pair%%:*}; target=${pair##*:}
      cur=$(kread_pd "$g" LidAction || true)
      if [ "$cur" = "$target" ]; then
        ok "LidAction($g) 已是 $(lid_desc "$target") (跳过)"
      else
        kwrite_pd "$g" LidAction "$target"
        ok "LidAction($g): ${cur:-未设置} → $target ($(lid_desc "$target"))"
      fi
    done
    restart_powerdevil
  fi
else
  warn "跳过 PowerDevil (未安装 KDE 或找不到配置)"
fi

# 2) UPower: 低电量 → 干净关机, 阈值提前
if [ -f "$UPOWER_CONF" ]; then
  need=0
  grep -q '^CriticalPowerAction=PowerOff$' "$UPOWER_CONF" || need=1
  grep -q '^PercentageAction=7\.0$' "$UPOWER_CONF" || need=1
  grep -q '^PercentageCritical=10\.0$' "$UPOWER_CONF" || need=1
  if [ "$need" -eq 0 ]; then
    ok "UPower 已是目标配置 (跳过)"
  elif is_dry_run; then
    log "[dry-run] $UPOWER_CONF: CriticalPowerAction=PowerOff, PercentageAction=7.0, PercentageCritical=10.0"
  else
    bk="${UPOWER_CONF}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -p "$UPOWER_CONF" "$bk"
    log "已备份 $UPOWER_CONF -> ${bk##*/}"
    if [ -f "$STATE_FILE" ]; then
      sed -i "s|^upower_backup=.*|upower_backup=$bk|" "$STATE_FILE"
      grep -q '^upower_backup=' "$STATE_FILE" || printf 'upower_backup=%s\n' "$bk" >> "$STATE_FILE"
    else
      printf 'upower_backup=%s\n' "$bk" > "$STATE_FILE"
    fi
    sed -i -e 's/^#\?PercentageCritical=.*/PercentageCritical=10.0/' \
           -e 's/^#\?PercentageAction=.*/PercentageAction=7.0/' \
           -e 's/^#\?CriticalPowerAction=.*/CriticalPowerAction=PowerOff/' \
           "$UPOWER_CONF"
    ok "低电量动作已改为关机 (7% 触发, 10% 进入 critical 提示)"
    systemctl restart upower 2>/dev/null || warn "upower 重启失败, 下次开机生效"
  fi
else
  warn "跳过 UPower (未安装)"
fi

# 3) logind 兜底 (登录界面 / 无 PowerDevil 的场景)
if [ -f "$LOGIND_OLD" ]; then
  if is_dry_run; then
    log "[dry-run] 将删除旧配置 $LOGIND_OLD (历史遗留)"
  else
    rm -f "$LOGIND_OLD"
    ok "已移除旧配置 $LOGIND_OLD"
  fi
fi

LID_ACTION_NAME=$([ "$HIB_OK" -eq 1 ] && echo hibernate || echo suspend)
if [ -f "$LOGIND_DROPIN" ] && grep -q "^HandleLidSwitch=$LID_ACTION_NAME$" "$LOGIND_DROPIN" 2>/dev/null; then
  ok "$LOGIND_DROPIN 已是目标配置 (跳过)"
elif is_dry_run; then
  log "[dry-run] 将写入 $LOGIND_DROPIN (HandleLidSwitch=$LID_ACTION_NAME)"
else
  write_file "$LOGIND_DROPIN" <<EOF
# 合盖动作兜底: Plasma 运行时由 PowerDevil 接管, 这里覆盖登录界面等无抑制剂场景。
# $( [ "$HIB_OK" -eq 1 ] \
      && echo "休眠走 HibernateMode=shutdown, 写完镜像直接断电, 绕开 coreboot 的 S4 缺陷。" \
      || echo "（休眠未就绪，暂时退回 S3；运行 20-hibernate-fan.sh 后重跑本脚本即可切换为休眠。）" )
[Login]
HandleLidSwitch=$LID_ACTION_NAME
HandleLidSwitchExternalPower=$LID_ACTION_NAME
HandleLidSwitchDocked=ignore
EOF
  ok "已写入 $LOGIND_DROPIN (HandleLidSwitch=$LID_ACTION_NAME)"
  systemctl restart systemd-logind 2>/dev/null || warn "systemd-logind 重启失败, 下次开机生效"
fi

# ---------------------------------------------------------------- 验证
step "验证"

if is_dry_run; then
  summary "dry-run 完成, 未改动系统"
  exit 0
fi

if [ "$PD_OK" -eq 1 ]; then
  echo "  合盖动作: AC=$(kread_pd AC LidAction) / Battery=$(kread_pd Battery LidAction) / LowBattery=$(kread_pd LowBattery LidAction)  (1=睡眠, 2=休眠, 8=关机)"
fi
if [ -f "$UPOWER_CONF" ]; then
  echo "  UPower 动作: $(grep '^CriticalPowerAction=' "$UPOWER_CONF" | cut -d= -f2) (阈值 $(grep '^PercentageAction=' "$UPOWER_CONF" | cut -d= -f2)%)"
  echo "  运行时生效: $(upower -d 2>/dev/null | awk '/critical-action/{print $2}' || echo 未知)"
fi
[ -f "$LOGIND_DROPIN" ] && echo "  logind 兜底: $(grep '^HandleLidSwitch=' "$LOGIND_DROPIN")"
echo "  mem_sleep:   $(cat /sys/power/mem_sleep 2>/dev/null || echo 未知)"

echo
if [ "$HIB_OK" -eq 1 ]; then
  summary "合盖 → 休眠 (AC/电池), 机器会真正断电、风扇停转" \
          "低电量合盖 → 干净关机 (PowerDevil LowBattery)" \
          "低电量 7% → 干净关机 (UPower)" \
          "登录界面合盖 → 休眠 (logind 兜底)" \
          "恢复方式: 按电源键开机, 自动从 swap 读回镜像" \
          "回滚: sudo bash fixes/70-sleep-safety.sh --restore"
  warn "记得重启一次, 让新的 resume= / resume_offset= 生效后再测合盖"
else
  summary "休眠未就绪 → 合盖暂时走 S3 睡眠" \
          "先执行: sudo bash fixes/20-hibernate-fan.sh" \
          "再执行: sudo bash fixes/70-sleep-safety.sh" \
          "回滚: sudo bash fixes/70-sleep-safety.sh --restore"
fi
