# 故障排查

本文覆盖各修复项可能遇到的问题。先看通用排查手段，再看具体项。

---

## 通用排查

```bash
./install.sh --status                    # 各项当前状态 (无需 root)
sudo ./install.sh --dry-run --only <编号>  # 重新预览某项将做什么

journalctl -b -p err                     # 本次启动的错误日志
systemctl --failed                       # 失败的 systemd 单元
dmesg | grep -iE 'error|fail|avs|hda'    # 内核相关消息
```

---

## 10 · 扬声器

### 内核升级后扬声器又没声了

外部模块绑定 vermagic，`linux-image` 更新后必须为新内核重建。正常情况下不用管：
`fixes/10-avs-sound.sh` 会安装 `/etc/kernel/postinst.d/zz-akali-avs-max98357a`，
每次内核安装后自动重建（调用的自包含副本在 `/usr/local/lib/akali360-fixes/`，
不依赖仓库所在磁盘是否挂载）。

先确认钩子有没有跑成功：

```bash
sudo journalctl -k -b 0 | grep -i 'akali-avs\|max98357'
ls /lib/modules/$(uname -r)/kernel/sound/soc/intel/avs/boards/
```

若缺模块，最常见原因是升级时还没装 `linux-headers-$(uname -r)` 或当时没网。
补装后手动补建（`--kernel` 可以指定任意内核，不必重启）：

```bash
sudo /usr/local/lib/akali360-fixes/fixes/10-avs-sound.sh --kernel "$(uname -r)"
```

仍无声时检查默认输出设备——本机有三块“内置音频”，选错会静音：

```bash
pactl get-default-sink      # 应为 alsa_output.platform-avs_max98357a...
wpctl status | sed -n '/Sinks:/,/Sources:/p'
```

判断当前状态：

```bash
uname -r                                                    # 当前内核
ls /lib/modules/$(uname -r)/kernel/sound/soc/intel/avs/boards/
modinfo snd-soc-avs-max98357a | grep vermagic               # 应匹配 uname -r
grep MAX98357A /proc/asound/cards                           # 应有输出
lsmod | grep snd_soc_avs_max98357a                          # 应已加载
```

### 构建失败

常见原因与处理：

| 报错 | 原因 | 处理 |
|---|---|---|
| `找不到内核 headers` | 未装 headers | `sudo apt install linux-headers-$(uname -r)` |
| `取不到内核源码` | 未装源码包且无网络 | `sudo apt install linux-source-7.2` 后重跑 |
| `vermagic 不匹配` | headers 与运行内核版本不一致 | 确认 `linux-headers-$(uname -r)` 与 `uname -r` 完全相同 |
| `undefined reference to ...` | 源码与 headers 的 AVS API 不一致 | 用与内核**同版本**的源码包 |

保留完整构建输出排查：

```bash
sudo bash -x ./fixes/10-avs-sound.sh --force 2>&1 | tee /tmp/build.log
```

### 声卡出现了但仍无声

驱动已加载、声卡已注册，但默认输出设备不对：

```bash
pactl info | grep 'Default Sink'        # 应为 avs_max98357a
pactl list short sinks
pactl set-default-sink <max98357a 的 sink 名>
```

若仍无声，检查 PipeWire 是否真的连上了这块卡：

```bash
pw-dump | grep -A3 max98357a
wpctl status
```

---

## 20 · 休眠 / 风扇

### 休眠失败 / 合盖后风扇满速（本机的根本原因）

本机有两个叠加的问题，缺一不可：

1. **swap 装不下休眠镜像** —— 2.9 G 的 swap LV 小于镜像所需，写盘阶段失败，
   黑屏假死，`PM: Image loading done` 一次都不出现。
2. **S3 (`deep`) 在本机不可用** —— 内核进入 `PM: suspend entry (deep)` 后
   **永远没有 `suspend exit`**，EC 没有真正断电，于是屏幕黑着、风扇满速转、
   电池继续掉。这是 2026-11-22 那次合盖留下的现场。

判定是不是 S3 挂死：

```bash
sudo journalctl -b -1 -k | grep -E 'PM: suspend entry|PM: suspend exit'
# 只有 entry、没有 exit = S3 挂死，不是"睡得好好的"
```

所以合盖不能再走 S3，必须走**休眠（hibernate → 写盘 → 关机）**。

### swap 文件为什么可以用（"必须物理连续"是错的）

旧版文档说"swap 文件必须物理连续，否则 resume 必然失败"，这个结论是错的。
内核在 `mm/swapfile.c` 里为 swap 文件建立了 **extent 表**
（`swap_alloc_hibernation_slot()`），`swapdev_block()` 会把镜像的逻辑页
映射成真实扇区；`kernel/power/swap.c` 按这张表逐 extent 读写，不要求连续。

本机实测：`/swapfile.img` 6 G、**38 个 extent**、首块 `10547456`，
`test_resume` 连续 4 次成功，真实休眠恢复也成功。

单位说明（容易踩坑）：`resume_offset` 用的是 **4 KiB 页号**，
正好等于 `filefrag -v` 输出的 `physical_offset`：

```bash
sudo filefrag -v /swapfile.img | sed -n '4p'
#  0:        0..    2047:  10547456..  10549503:  2048: last,eof
#                          ^^^^^^^^^ resume_offset 取这个
```

### 手工配置的三个要点

脚本（`fixes/20-hibernate-fan.sh`）会自动完成，这里只记原因：

- **swap 容量**：要 ≥ `max(image_size × 1.1, AnonPages + Shmem)`。
  `image_size` 默认约为内存的 40%（本机 ≈ 3058 M），压缩后镜像通常只有几百 M，
  但上限必须装得下。`/etc/fstab` 里给 swap 文件 `pri=100`，优先于 swap LV。
- **两个 resume 参数**：内核命令行
  `resume=UUID=<根文件系统 UUID> resume_offset=<首块>`；
  initramfs 里 `RESUME=UUID=<根文件系统 UUID>`。
  注意 `resume=` 指向的是**存放镜像的文件所在文件系统**，不是 swap LV。
- **写入顺序**：`resume_offset` 必须**先**写好，再写 `resume=`。
  因为 `resume_store()` 写完 `/sys/power/resume` 会立即调用 `software_resume()`。
  Debian 的 initramfs `resume DEV OFFSET` 参数就是这个顺序。

### 验证：不用断电的 test_resume

```bash
echo test_resume | sudo tee /sys/power/disk
echo 1           | sudo tee /sys/power/pm_debug_messages   # 失败时打印原因
echo disk        | sudo tee /sys/power/state               # 写盘 → 立即读回

sudo journalctl -b -k | grep -E 'restored successfully|Timekeeping suspended'
```

本机约 17–20 秒一次。**先丢页缓存再测**：页缓存占满时，内核"预分配镜像内存"
要现场回收，实测能从 8 秒膨胀到 60 秒以上（本机出现过 60.22 秒）。
窗口越长，越容易被一个无关唤醒事件通过 `pm_wakeup_pending()` **静默中止** ——
日志里只留下 `hibernation entry` 和 `hibernation exit`，没有报错。合盖场景下
这就表现为"风扇一直转、机器像没睡"。

脚本已针对这点加了两道保险：

- `/usr/lib/systemd/system-sleep/50-akali-hibernate-prep`：
  休眠前 `sync` + `drop_caches`（只丢干净页，不丢数据）。
- `systemd-hibernate.service` 的 `OnFailure=akali-hibernate-retry.service`：
  失败后重试一次，仍失败就 `poweroff`。宁可干净关机，也不留风扇长转。

### 本次开机日志里的 `PM: Image not found (code -22)` 是正常的

它说明 initramfs 的 `resume` 脚本**跑过了**：成功把 `UUID=` 解析成
`254:0`，带着 `resume_offset` 去读镜像头，只是这次是冷启动、没有镜像。
换句话说，恢复链路是通的。

### 合盖后风扇仍在转 —— 按顺序排查

```bash
# 1. 合盖动作必须是 2 (休眠)，不是 1 (S3)
for g in AC Battery; do
  printf '  %s=%s\n' "$g" "$(kreadconfig6 --file powerdevilrc --group "$g" \
    --group SuspendAndShutdown --key LidAction)"
done
grep HandleLidSwitch /etc/systemd/logind.conf.d/*.conf

# 2. 上一次启动到底走到哪一步
sudo journalctl -b -1 -k | grep -iE 'hibernation entry|hibernation exit|Image saving|Image loading|restored successfully|Wakeup pending'

# 3. 运行时 resume 目标是否正确
cat /sys/power/resume /sys/power/resume_offset    # 应为 254:0 与 10547456

# 4. 手动测一次，看是否真的断电、风扇停转
systemctl hibernate
```

判读：

- 有 `hibernation entry`、没有 `Image saving` → 卡在预分配阶段，通常是 swap
  不够或内存压力大，先 `sudo swapoff /swapfile.img && sudo swapon -a` 重置后重测。
- 有 `Image saving`、没有 `restored successfully`，开机后是全新桌面 → 镜像写了
  但恢复没读到，检查 `resume_offset` 是否与 `filefrag` 首块一致。
- 两者都没有、机器黑屏亮着 → 合盖动作还是 S3，回第 1 步。

### 按电源键开机后没有恢复桌面，直接进了新桌面

说明 resume 没生效。检查：

```bash
sudo grep -m3 resume /boot/grub/grub.cfg            # 内核参数
cat /etc/initramfs-tools/conf.d/resume              # RESUME=UUID=...
sudo lsinitramfs /boot/initrd.img-$(uname -r) | grep -E 'bin/resume|local-premount/resume'
sudo filefrag -v /swapfile.img | sed -n '4p'        # 首块 vs resume_offset
```

`resume_offset` 与首块不一致是最常见的原因（swap 文件被重建、或根文件系统
整理过块）。重跑 `sudo bash fixes/20-hibernate-fan.sh` 会自动修正，然后重启。

---

## 30 · 耳机

### 规则已装但 profile 仍是 input

```bash
# 1. 确认配置文件存在且语法平衡
ls -l /etc/wireplumber/wireplumber.conf.d/50-avs-da7219-profile.conf

# 2. 确认 wireplumber 读到了规则
wireplumber --dump-config | grep -B2 -A6 da7219

# 3. 确认声卡名能被规则匹配 (设备名应匹配 alsa_card.platform-avs_da7219.*)
pactl list cards | grep 'alsa_card.platform-avs'

# 4. 看日志
journalctl --user -u wireplumber -n 100 | grep -iE 'preferred|profile|da7219'
```

### WirePlumber 版本太旧

`device.profile.priority.rules` 机制在 WirePlumber **0.5** 引入。确认版本：

```bash
wireplumber --version
```

Debian 13 自带 0.5.8，正常。若为 0.4.x，需升级或改用其它途径（如源码补丁，本仓库不涉及）。

### 插上耳机了但自动切换不生效

profile 已是 output 时，插入耳机的自动切换由 ALSA 控制的 jack 检测 + PipeWire 路由处理，
与本修复项无关。检查 jack 状态：

```bash
# 需 root 读取输入设备
sudo evtest /dev/input/event12     # 插拔耳机观察事件
wpctl status                        # 查看默认节点
```

---

## 40 · SD 卡

### 开机卡在 emergency mode / 等待设备 90 秒

fstab 里缺 `nofail` 或 `x-systemd.device-timeout`。确认：

```bash
grep SDCARD /etc/fstab     # 或 grep UUID= /etc/fstab
```

应含 `nofail,x-systemd.device-timeout=15s`。补上后：

```bash
sudo systemctl daemon-reload
```

### 挂载了但权限不对（无法写入）

exfat/vfat 需要在 fstab 里用 `uid=`/`gid=` 指定属主。确认：

```bash
id -u $USER; id -g $USER          # 应与 fstab 里的 uid/gid 一致
ls -ld /media/$USER/SDCARD
```

若用 ext4/btrfs 等原生 Linux 文件系统，则**不应**写 `uid=`/`gid=`（由文件权限控制），
脚本会自动区分。

### 插多张卡时挂载点冲突

用 `--by-label` 区分：

```bash
sudo ./fixes/40-sdcard-automount.sh --by-label CARD_A /media/$USER/CARD_A
```

---

## 50 · smartd

### 禁用后想恢复（加装了硬盘）

```bash
sudo ./fixes/50-smartd.sh --restore
# 或
sudo systemctl enable --now smartmontools.service
```

恢复后若仍报 `No devices to monitor`，说明确实还是没有可监控设备，
可改 `/etc/smartd.conf`，把 `DEVICESCAN` 换成显式设备：

```bash
sudoedit /etc/smartd.conf
# 例如:
# /dev/nvme0 -d nvme -a -m root -M exec /usr/share/smartmontools/smartd-runner
```

### 查 eMMC 寿命（smartd 管不到，需单独装 mmc-utils）

```bash
sudo apt install mmc-utils
sudo mmc extcsd read /dev/mmcblk0 | grep -iE 'LIFE_TIME|PRE_EOL'
```

- `LIFE_TIME_EST_TYP_A` / `_B`：1=0-10% … 10=90-100%，**值越小越新**
- `PRE_EOL_INFO`：1=正常　2=警告　3=紧急

---

## 70 · 合盖 / 低电量

### 默认行为：合盖 = 休眠，低电量 = 关机

- AC / 电池合盖 → `LidAction=2`（休眠），logind 兜底 `HandleLidSwitch=hibernate`
- LowBattery 合盖 → `LidAction=8`（关机）
- UPower 7% → `CriticalPowerAction=PowerOff`

为什么不是 S3：本机的 S3 (`deep`) 进入后不会退出（见 20 项），EC 不断电、
风扇满速转。休眠会把内存写盘后**完全关机**，是唯一可控的路径。

### 70 号脚本自己会判断休眠是否就绪

`hibernate_ready()` 检查 swap 容量、`resume` / `resume_offset`、initramfs 配置。
只要其中一项不满足，脚本就**退回 S3 并在结尾警告**，不会把合盖指向注定失败的
休眠：

```bash
sudo bash fixes/70-sleep-safety.sh --dry-run   # 先看诊断里的"休眠可用性"
sudo bash fixes/70-sleep-safety.sh
```

修复顺序必须是先 20 再 70：

```bash
sudo bash fixes/20-hibernate-fan.sh    # 先把休眠链路配好
sudo bash fixes/70-sleep-safety.sh     # 再把合盖指向休眠
```

### 合盖后机器没睡，几小时后电池耗尽关机

判断是不是"只关屏"：

```bash
# 1. 合盖动作（1=睡眠 2=休眠 8=关机 64=仅关屏）
for g in AC Battery LowBattery; do
  printf '%s=%s\n' "$g" "$(kreadconfig6 --file powerdevilrc --group "$g" \
    --group SuspendAndShutdown --key LidAction)"
done

# 2. 上一次启动到底有没有睡
sudo journalctl -b -1 | grep -E 'PM: suspend entry|PM: hibernation entry|PM: Image loading'
#    什么都没有 = 根本没睡, 是硬断电
```

### 低电量阈值怎么定的

- `PercentageLow=20`：Plasma 切到"低电量"配置 → 此时合盖会**关机**
- `PercentageCritical=10` / `PercentageAction=7`：UPower 在 7% 触发动作
- `CriticalPowerAction=PowerOff`：干净卸载后关机

电量读数在 3% 附近可能停留十几分钟再直接掉电，所以动作阈值必须提前到 7%。

### 合盖后黑屏很久、按电源键才回来

优先看是不是**休眠被唤醒事件中止**：日志里有 `PM: hibernation: hibernation entry`
却没有 `PM: hibernation: hibernation exit` 之后的 `restored successfully`，
或者干脆只有 `hibernation entry` + `hibernation exit` 一对、没有任何镜像读写记录。

```bash
sudo journalctl -b -1 -k | grep -iE 'hibernation|Image saving|Image loading|Wakeup pending'
```

常见原因与对策：

- 内存压力大 → 预分配耗时长，窗口变宽。脚本的 `50-akali-hibernate-prep`
  会在睡前丢页缓存，手动测时也可先 `sync; echo 1 | sudo tee /proc/sys/vm/drop_caches`。
- 某个设备频繁上报唤醒事件 → 看 `/sys/kernel/debug/wakeup_sources` 里
  `event_count` / `wakeup_count` 异常增大的项，必要时临时
  `echo disabled > /sys/.../power/wakeup`。
- 无论什么原因，`OnFailure` 兜底会重试一次、仍失败就干净断电，
  不会留下风扇长转。

### 想彻底恢复原状

```bash
sudo bash fixes/70-sleep-safety.sh --restore
```

原始值记录在 `/var/lib/akali360-fixes/70-sleep-safety.state`，
UPower 原始配置在 `/etc/UPower/UPower.conf.bak.*`。

---

## 残留的内核告警（通常无需处理）

排查时可能在 `dmesg` 里看到以下消息，**经确认为良性噪音**：

| 消息 | 说明 |
|---|---|
| `EC failed to respond in time` / `cannot register EC` | cros-ec-spi 试图声明 ACPI 里已声明的 EC；真实 EC 走 LPC（`GOOG0004:00` 已绑定，`/dev/cros_ec` 存在） |
| `Direct firmware load for intel/avs/hda-8086280b-tplg.bin failed with error -2` | 该型号拓扑文件未打包，驱动自动回退到 `hda-8086-generic-tplg.bin`，HDMI 音频正常 |
| `Endpoint format configuration not found.` | 同上，回退路径的正常输出 |
| DA7219 `Invalid jack detect rate` / `Invalid VDDIO voltage` | 机器驱动用了非默认参数表，DA7219 按实际配置工作 |
| `i8042: Warning: Keylock active` | PS/2 键盘锁状态检测，Chromebook 常见 |
| `MDS/MMIO: SMT vulnerable` | CPU 微码侧信道缓解状态，与本机功能无关 |

3 个未绑定的 PCI 设备（`9d4e` LPC、`9d21` PMC、`9d24` unclassified）也无需处理：
`lpc_ich` 对 9d4e 无匹配 alias，且功能上无缺口（SMBus→`i801_smbus`、EC→`cros_ec_lpcs`、
gpiochip0 均已就位）。
