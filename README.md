# akali360-debian-fixes

针对 **Google Akali360（Acer Spin 13）** 刷 [MrChromebox](https://mrchromebox.tech/) coreboot
固件后安装 **Debian** 的一系列驱动与行为修复。

> 机器特征：`/sys/class/dmi/id/product_name` = `Akali360`
> 固件：coreboot / MrChromebox UEFI　·　SoC：Intel Sunrise Point-LP（i5-8350U）
> 已在 Debian 13 (trixie) + 内核 `7.2.6+deb13-amd64` + KDE Plasma 6 (Wayland) 上验证

---

## 为什么需要这些修复

Chromebook 原本运行 ChromeOS，其音频、电源管理大量依赖 Google 自有的 EC / 固件接口。
刷成 coreboot UEFI + 装标准 Debian 内核后，**上游内核配置默认关闭了这台机器所需的若干驱动**，
且 coreboot 的部分 ACPI 实现有缺陷。结果是：系统能启动，但若干关键功能不正常。

本仓库把这些修复整理成**幂等、可重复执行、可回滚**的脚本。

---

## 一键安装

```bash
git clone <本仓库>
cd akali360-debian-fixes

./install.sh --dry-run --all   # 先预览, 不改动系统
sudo ./install.sh --all        # 确认无误后实际执行
```

装完后随时核对各项状态（无需 root）：

```bash
./install.sh --status
```

---

## 修复清单

| 编号 | 脚本 | 问题 | 根因 | 方案 |
|---|---|---|---|---|
| **10** | `fixes/10-avs-sound.sh` | 内置扬声器无声 | Debian 内核未编译 `CONFIG_SND_SOC_INTEL_AVS_MACH_MAX98357A` | 只编译该机器驱动为外部模块 |
| **20** | `fixes/20-hibernate-fan.sh` | 休眠后死机 + **风扇满速狂转** | ①coreboot 的 ACPI `_S4` 有缺陷 ②swap 小于镜像上限 | `HibernateMode=shutdown` 绕开 S4，并自动准备足够大的 swap 区（必要时建 swapfile） |
| **30** | `fixes/30-da7219-headphone.sh` | 重启后耳机输出失效 | WirePlumber 的 `available ~= "no"` 检查导致 profile 回退成纯输入 | 加 `device.profile.priority.rules` 兜底 |
| **40** | `fixes/40-sdcard-automount.sh` | SD 卡每次开机需手动挂载 | 未写入 fstab | 写 fstab（用 UUID，带 `nofail` 防止卡启动） |
| **50** | `fixes/50-smartd.sh` | `smartmontools.service` 开机必失败 | 本机无可监控的 SMART 设备（eMMC 不支持、USB 读卡器不支持 SAT） | 禁用服务，消除假警报 |
| **60** | `fixes/60-discover-kns-crash.sh` | Discover 一打开就闪退 | KNS 后端批量失效触发 PackageKit 结果流 use-after-free | `dpkg-divert` 停用 KNS 后端，保留其他后端 |
| **70** | `fixes/70-sleep-safety.sh` | 合盖只关屏 / 合盖睡死，电池被耗光 | `LidAction=64` + `CriticalPowerAction=HybridSleep`，且 S3 唤醒不可靠 | 合盖=**休眠**（真正断电），低电量=干净关机 |

---

## 各项详解

### 10 · 扬声器无声（MAX98357A）

**症状**：`/proc/asound/cards` 里没有 `MAX98357A` 声卡，只有 DMIC / DA7219 / HDMI 三块卡。

**根因**：Debian 内核配置里：

```
CONFIG_SND_SOC_INTEL_AVS=m                ← AVS 核心已启用
CONFIG_SND_SOC_INTEL_AVS_MACH_DA7219=m    ← 这些机器驱动都编译了
CONFIG_SND_SOC_INTEL_AVS_MACH_DMIC=m
CONFIG_SND_SOC_INTEL_AVS_MACH_HDAUDIO=m
# CONFIG_SND_SOC_INTEL_AVS_MACH_MAX98357A is not set   ← 唯独漏了这个
```

Akali360 的扬声器走 **AVS DSP + MAX98357A I²S 功放**，缺这个 board driver 就注册不出声卡。

**方案**：不重编整个内核，只把 `max98357a.c` 编译成**外部模块**装进
`/lib/modules/$(uname -r)/.../avs/boards/`，再用 `modules-load.d` 保证开机自动加载。
构建时自动探测已安装的 `linux-source-*`，没有就 `apt-get download`。

**内核升级自动重建**：外部模块绑定 vermagic，`linux-image` 一更新就会失效。
脚本会装一个 `/etc/kernel/postinst.d/zz-akali-avs-max98357a` 钩子，每次内核安装后
自动为新内核重编模块（约 30 秒；失败只记日志，不影响内核安装）。
钩子调用的是 `/usr/local/lib/akali360-fixes/` 下的自包含副本——仓库放在移动盘上
也没关系，升级内核时不需要它在线。

脚本幂等：vermagic 已匹配时跳过下载（165 MB）与编译；
`sudo bash fixes/10-avs-sound.sh --force` 可强制重建。
若某次自动重建失败（例如当时缺 `linux-headers-<ver>`），补装后手动执行：

```bash
sudo /usr/local/lib/akali360-fixes/fixes/10-avs-sound.sh --kernel "$(uname -r)"
```

### 20 · 休眠死机 + 风扇狂转（**本仓库的核心修复**）

**症状**：KDE 里点"休眠"或合盖后，屏幕黑掉但不关机，**风扇持续狂转**，只能长按电源键强制断电；
重启后桌面应用全部丢失。

> **风扇狂转不是风扇驱动问题**，而是"固件失联 / 休眠写盘失败"的表象——见下。

**根因有两层，缺一不可：**

**① 固件层的 ACPI S4 缺陷**（不是 Linux 电源管理的问题）

- `/sys/power/disk` 默认为 `[platform]`
- 内核写完休眠镜像后，把控制权交给固件执行 `_S4`（Suspend-To-Disk）恢复流程
- coreboot 的 `_S4` 交接流程不完整 → SoC 挂死
- EC 检测不到系统状态 → 退化为"风扇全速 + 不关机"

**② swap 放不下休眠镜像**

休眠只往 **`resume=` 指定的那一个 swap 区**写镜像，要求它有足够空闲：

```
镜像上限 = /sys/power/image_size   (默认约内存的 40%，本机 3.0 G)
下限     = 当前可换出的匿名页 (AnonPages + Shmem)
```

本机 swap 分区只有 2.9 G，比镜像上限还小 → 写盘阶段失败 → 内核放弃休眠又醒回来，
屏幕黑着、风扇继续转。历史 journal 里 `PM: Image loading done` 出现 **0 次**，
原因就是这个。

**方案**：

1. 绕开固件 S4，改用内核 **shutdown 模式**写盘休眠：

   ```
   HibernateMode=shutdown
   ```

   流程变为：内核把内存镜像写入 swap → **直接断电关机** → 下次按电源键开机 →
   initramfs 的 resume 脚本从 swap 读回镜像继续运行。**全程不经过固件 S4。**

2. 自动保证 swap 够大。脚本会：

   - 扫描已激活的 swap 区，优先级高且容量 ≥ 需求的直接使用；
   - 都不够时，在根文件系统上建一个 swap 文件（默认 `/swapfile.img`，
     容量按镜像上限 +10% 取整到 512 M），写进 `/etc/fstab`（`pri=100`）；
   - 按目标类型写 GRUB 参数：
     - 块设备：`resume=UUID=<swap 的 UUID>`
     - swap 文件：`resume=UUID=<文件所在文件系统的 UUID>` + `resume_offset=<首块物理块号>`
   - 同步 `/etc/initramfs-tools/conf.d/resume`，并重建 grub / initramfs。

> **swap 文件为什么能用、`resume_offset` 是什么**
>
> 内核明确允许休眠镜像放在 swap 文件里，**不要求物理连续**
> （`Documentation/power/swsusp-and-swap-files.rst`）。镜像头写在 swap 文件第一页，
> 所以 `resume=` 指向"文件所在的文件系统"，`resume_offset=` 给该文件第一个 extent
> 的物理块号（4 K 页，与 `filefrag -v` 的 `physical_offset` 同单位）。
> 内核用 swap 区的 extent 表把镜像页映射到真实磁盘扇区，38 个 extents 也没问题。

> ### ⚠️ 行为变化（有意为之）
> 休眠后机器会**完全关机**，而非保持通电待恢复。恢复方式：**按电源键开机**，
> 自动恢复桌面和应用。相比"挂死 + 风扇狂转"，关机重启是可控的。
>
> **改动重启后才生效**。重启后先确认内核拿到了 resume 目标：
>
> ```bash
> cat /sys/power/resume /sys/power/resume_offset
> ```
>
> 然后验证：`sudo systemctl hibernate` → 等完全断电（风扇停转）→ 按电源键开机 →
> 确认窗口都还在（`sudo journalctl -k -b 0 | grep -i 'image loading'`）。


### 30 · 耳机输出重启后失效（DA7219 profile 回退）

**症状**：重启后插耳机没声音。`pactl list cards | grep -A2 avs_da7219` 显示
`Active Profile: input:stereo-fallback`（只剩输入），耳机 sink 不存在。

**根因**：WirePlumber 的 profile 恢复逻辑里有一条可用性检查。
`/usr/share/wireplumber/scripts/device/state-profile.lua` 第 46 行：

```lua
if profile.name == profile_name and profile.available ~= "no" then
```

本机拓扑特殊——扬声器在**独立的 MAX98357A 声卡**上，DA7219 这块卡**只有**耳机/线缆输出，
没有常开的扬声器通路。于是**未插耳机时**：

- `analog-output-headphones` / `analog-output-lineout` 的 availability = not available
- 整个 `output:stereo-fallback` profile 被判 `available: no`
- `state-profile.lua` 跳过你保存的 profile → 回退到 `input:stereo-fallback`
- 结果：耳机 sink 不复存在，插上耳机也无处可播

**方案**：用 WirePlumber 的 `device.profile.priority.rules` 做兜底。关键在于钩子执行顺序：

```
find-stored-profile    (state-profile.lua)          —— 检查 available, 可能跳过
find-preferred-profile (find-preferred-profile.lua) —— **不检查 available**, 只按名字匹配
find-best-profile                                     —— 取可用性最高的
apply-profile
```

`find-preferred-profile` 排在 stored 之后、best 之前，且**完全不看 available**。
所以：存储 profile 可用时 → 用你的显式选择，规则不介入；
存储 profile 不可用时 → 规则强制选 output，避免回退到 input。

**A/B 实测**：

| | Active Profile | DA7219 sink 数 |
|---|---|---|
| 无规则 | `input:stereo-fallback` | 0 |
| 有规则 | `output:stereo-fallback` | 1 |

> 本规则**不会覆盖**你手动设置过的、可用的 profile——它只做"不可用时的兜底"。

### 40 · SD 卡自动挂载

写 `/etc/fstab`，用 **UUID**（盘符 `sdb1` 会随插拔顺序变化，绝不能用）。
带 `nofail` + `x-systemd.device-timeout=15s`，**没插卡时不会卡在 emergency mode**。
`errors=remount-ro` 在卡损坏时降级为只读，保护数据。

```bash
sudo ./install.sh --only 40                # 自动探测当前已挂载的可移动设备
sudo ./fixes/40-sdcard-automount.sh /dev/sdb1 /media/$USER/MYCARD
sudo ./fixes/40-sdcard-automount.sh --by-label SDCARD /media/$USER/SDCARD
```

### 50 · smartd 开机报错

**症状**：每次开机 `smartmontools.service` 都失败（`No devices to monitor`），
让人误以为硬盘坏了。

**根因**：`smartd.conf` 用 `DEVICESCAN`，等价于 `smartctl --scan`。本机**确实没有**可监控设备：

- 内置 eMMC（DA4064）：非 ATA/SCSI，本版 smartctl 未启用 mmc 类型
- USB SD 读卡器：仅支持 SCSI inquiry，**不支持 SAT 直通**，无法读真实 SMART 属性

> 注意：`smartctl -d scsi -i /dev/sda` 会返回序列号，`-d scsi -H` 会返回
> `SMART Health Status: OK`——**这是假阳性**，伴随的
> `query_cmd_support response too short` 说明只是 USB 读卡器的通用回复。
> 本脚本因此改用 smartd 自身做检查（`smartd -q onecheck`），与开机运行同一逻辑。

**结论**：不是磁盘故障，是配置与硬件不匹配。

**查 eMMC 真实健康**（用 mmc-utils 读 EXT_CSD 寄存器）：

```bash
sudo apt install mmc-utils
sudo mmc extcsd read /dev/mmcblk0 | grep -iE 'LIFE_TIME|PRE_EOL'
#   LIFE_TIME_EST_TYP_A/B : 1=0-10% ... 10=90-100%, 值越小越新
#   PRE_EOL_INFO          : 1=正常  2=警告  3=紧急
```

> 将来加装了 SATA/NVMe 硬盘后，恢复服务：`sudo ./install.sh --only 50 --rollback`
> 或 `sudo ./fixes/50-smartd.sh --restore`

### 60 · Discover 一打开就闪退（KNS 后端竞态）

**症状**：打开 KDE Discover 后窗口闪一下就退出，`coredumpctl` 里是 SIGSEGV。

**根因**：Discover 的 KNS（KDE Store）后端批量查询时，PackageKit 结果流被
提前释放，随后 `PKResultsStream::sendResources` 继续访问已释放对象
（gdb 里可以看到 `backend=0x...` 的野指针）。本机网络环境下 KNS 请求会
集中失败，正好触发这条竞态。

**方案**：用 `dpkg-divert` 把 Discover 专用的 `kns-backend.so` 改名停用，
只关掉 KNS 商店后端，PackageKit / Flatpak / fwupd 三个后端照常工作。

```bash
sudo bash fixes/60-discover-kns-crash.sh --test     # 连续启动 5 次验证
sudo bash fixes/60-discover-kns-crash.sh --restore  # 撤销
```

### 70 · 合盖只关屏 / 合盖睡死，低电量不保护（电池被耗光）

**症状**：合上盖子屏幕熄灭，以为机器睡了；几小时后回来机器已经没电关机，
桌面和会话全部丢失。`sudo journalctl -b -1` 里**找不到任何** `PM: suspend entry`、
`PM: hibernation entry` 或 `PM: Image loading` ——说明根本没睡，是硬断电。
另一种表现是：合盖后风扇一直在转、屏幕不亮，机器实际上从未真正断电。

**根因**（三处叠加）：

1. PowerDevil 三个电源配置的合盖动作都是 `LidAction=64`（TurnOffScreen）——
   只关背光，CPU 和无线网卡继续满负荷跑。
2. UPower `CriticalPowerAction=HybridSleep`、`PercentageAction=2.0`——
   电量常常在 3% 停十几分钟后直接掉电，2% 根本来不及触发。
3. 本机的 S3 唤醒链路不可靠（Chromebook + coreboot 的 EC/触摸板常常叫不醒），
   而休眠又因为 swap 太小写不下去（见 20 号）——两条路都走不通。

**方案**：

| 场景 | 动作 |
|---|---|
| AC / 电池 合盖 | **Hibernate（休眠）**，写完镜像真正断电、风扇停转 |
| 低电量 合盖 | Shutdown（干净卸载，避免镜像写到一半电池先没电） |
| UPower 10% / 7% | `PowerOff`（清醒时到点干净关机） |
| 登录界面合盖（无 PowerDevil） | logind 兜底 `HandleLidSwitch=hibernate` |

```bash
sudo bash fixes/20-hibernate-fan.sh --dry-run   # 先确认休眠可用
sudo bash fixes/20-hibernate-fan.sh             # 准备 swap + resume 参数
sudo bash fixes/70-sleep-safety.sh --dry-run    # 预览
sudo bash fixes/70-sleep-safety.sh             # 应用合盖=休眠
sudo bash fixes/70-sleep-safety.sh --restore   # 回到修改前
```

> 70 会先检查休眠是否就绪（`HibernateMode=shutdown`、GRUB `resume=`、
> initramfs `RESUME=`、以及至少一块放得下镜像的 swap 区）。
> **不满足时会退回 S3 并明确警告**，不会把合盖指向一个注定失败的休眠。
> 所以顺序是：先 20，再 70，然后**重启一次**让新的 `resume=` 生效。


---

## 卸载 / 回滚

```bash
sudo ./install.sh --rollback 20    # 查看某项改动了哪些文件及回滚命令
```

各项改动的文件：

| 编号 | 改动的文件 |
|---|---|
| 10 | `/lib/modules/<ver>/.../snd-soc-avs-max98357a.ko`、`/etc/modules-load.d/avs-max98357a.conf`、`/etc/kernel/postinst.d/zz-akali-avs-max98357a`、`/usr/local/lib/akali360-fixes/` |
| 20 | `/etc/systemd/sleep.conf.d/hibernate.conf`、`/etc/default/grub`、`/etc/initramfs-tools/conf.d/resume`、`/etc/fstab`（可能）、`/swapfile.img`（可能新建）、`/usr/lib/systemd/system-sleep/50-akali-hibernate-prep`、`/usr/local/sbin/akali-hibernate-retry`、`/etc/systemd/system/systemd-hibernate.service.d/50-akali-retry.conf` |
| 30 | `/etc/wireplumber/wireplumber.conf.d/50-avs-da7219-profile.conf` |
| 40 | `/etc/fstab` |
| 50 | `smartmontools.service` 启用状态（无文件改动） |
| 60 | `<discover>/kns-backend.so`（`dpkg-divert` 转移到 `.disabled`） |
| 70 | `~/.config/powerdevilrc`、`/etc/UPower/UPower.conf`、`/etc/systemd/logind.conf.d/10-lid-sleep.conf` |

改配置前会自动创建 `.bak.YYYYMMDD-HHMMSS` 备份，可用 `ls /etc/**/*.bak.*` 查看。

---

## 设计原则

- **无硬编码机器信息**：swap UUID、盘符、挂载点、机型等**全部运行时自动探测**，
  便于跨机复用与公开分发。
- **幂等**：可重复运行，重复执行时自动跳过已完成的步骤。
- **可预览**：所有脚本支持 `--dry-run`，先看清楚要做什么再动手。
- **改前备份**：写配置前自动留 `.bak` 快照。
- **改后验证**：每步执行完都做结果校验并明确报告通过/失败。

---

## 故障排查

见 [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)。常见入口：

- 合盖后机器没睡 / 电池被耗光 → `sudo bash fixes/20-hibernate-fan.sh && sudo bash fixes/70-sleep-safety.sh`（合盖走休眠）
- 休眠黑屏假死 / 风扇不停 → 先看 swap 是否放得下镜像，见 [20 章节](docs/TROUBLESHOOTING.md#20--休眠--风扇狂转)
- 重启后没有自动恢复会话 → 检查 `cat /sys/power/resume /sys/power/resume_offset` 与 `resume_offset` 是否过期
- 内核升级后扬声器又没声了 → 先看钩子有没有跑成功（`journalctl -k -b 0 | grep akali-avs`），
  再手动 `sudo /usr/local/lib/akali360-fixes/fixes/10-avs-sound.sh --kernel "$(uname -r)"`
- HDMI 音频异常 → 缺 `hda-8086280b-tplg.bin`，但驱动有内置 fallback，通常无需处理

---

## 许可

脚本部分采用 MIT（见 [LICENSE](LICENSE)）。
`fixes/10-avs-sound.sh` 会在构建时从内核源码包提取 `max98357a.c`（GPL-2.0），
该文件**不在本仓库内**，构建时由 apt 现取，因此本仓库不含内核源码副本。
