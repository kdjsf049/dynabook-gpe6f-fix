# Dynabook GPE 6F 休眠/唤醒修复

针对 Dynabook G83/HU、G83/HS 等使用 A010D 主板的**笔记本固件 BUG** 的一键修复脚本，适用于 Linux + systemd。其他机型只要存在同样的 GPE 6F 中断风暴，也可以使用本脚本。

## 问题现象

- 挂起（suspend）后约 **2 秒就自动唤醒**，机器无法保持睡眠；
- 日常使用时 **CPU0 长期满载**（内核态约 96%），温度明显偏高、耗电增加；
- 部分机器还出现 **关机（S5）后异常掉电**（实测修复前 4 天从 80% 掉到 0%，修复后恢复正常）；
- 部分桌面（如 niri、Hyprland）唤醒后显示输出接不回来，屏幕全黑，被迫重启合成器，导致打开的窗口全部丢失。

根因是 ACPI **GPE 6F 中断风暴**：`/sys/firmware/acpi/interrupts/gpe6F` 以约 300 次/秒持续触发，经 IRQ 9（ACPI）全部压在 CPU0 上。挂起后它约 2 秒就把机器唤醒；醒着时它把 CPU0 焊死在内核态；其背后的 EC 固件异常状态还被认为与关机掉电同源。

这是**固件级 BUG**，同一台机器安装 macOS 时也会出现（macOS 需要 OpenCore SSDT 补丁，本脚本不覆盖）。

## 适用机型

- Dynabook G83/HU（BIOS 8.60，实测）
- Dynabook G83/HS（BIOS 8.90，参考仓库验证）
- Dynabook V83/HS（用户反馈的同板型机型，**未实测**；确认存在 GPE 6F 中断风暴即可使用）
- 其他 A010D 主板、存在 GPE 6F 中断风暴的机型

确认是否命中：

```bash
cat /sys/firmware/acpi/interrupts/gpe6F
# 数值快速增长、状态为 "enabled unmasked" 即命中
```

## 安装

```bash
git clone https://github.com/kdjsf049/dynabook-gpe6f-fix.git
cd dynabook-gpe6f-fix
chmod +x dynabook-fix.sh
./dynabook-fix.sh
# 或显式指定：./dynabook-fix.sh all
```

直接运行（`all`）会安装核心修复与唤醒输出恢复 hook（运行时按登录用户的 compositor socket 自动检测桌面，无需手动配置）。需要 sudo 权限（脚本会自动提权）。

### 模块

| 命令                          | 作用                                            |
| --------------------------- | --------------------------------------------- |
| `./dynabook-fix.sh` / `all` | 安装全部（默认）                                      |
| `./dynabook-fix.sh gpe6f`   | **核心**：永久 mask GPE 6F（开机服务 + 睡眠 hook）         |
| `./dynabook-fix.sh wake`    | 唤醒后恢复显示输出（systemd sleep hook，自动检测桌面）          |
| `./dynabook-fix.sh status`  | 查看当前配置                                        |
| `./dynabook-fix.sh remove`  | 卸载、还原备份并 unmask 恢复固件默认状态                     |

`wake` 模块支持的桌面（运行时按登录用户的 socket 自动检测，无需手动配置）：

- niri → `niri msg action power-on-monitors`
- sway → `swaymsg "output * dpms on"`
- Hyprland → `hyprctl dispatch dpms on`
- X11 → `xset dpms force on`

> 脚本**不修改锁屏、息屏、挂起等空闲设置**——那些是桌面偏好，与本 BUG 无关，且各系统默认值不同。你的现有设置会原样保留。

## 验证

安装后立即生效，无需重启。先看 GPE 6F 是否已 masked、IRQ9 是否不再暴涨：

```bash
cat /sys/firmware/acpi/interrupts/gpe6F
# 应含 "masked"

grep -E '^ *9:' /proc/interrupts; sleep 3; grep -E '^ *9:' /proc/interrupts
# 计数应不再快速增长（正常 ACPI 事件约 35 次/秒；风暴时约 300 次/秒）
```

再测睡眠/唤醒：

```bash
systemctl suspend
```

等一分钟不要碰键鼠。正常的话机器保持睡眠，按电源键唤醒后屏幕亮起、窗口都还在。可查显示恢复 hook 日志：

```bash
journalctl -b -t dynabook-restore-display --no-pager
```

## 卸载

```bash
./dynabook-fix.sh remove
```

会移除所有安装的文件并还原备份到安装前状态（`~/.local/share/dynabook-fix-backups/`）。注意：`remove` 会丢弃备份之后你对这些配置文件的手动改动。

## 测试 / 定制

所有路径可通过环境变量覆盖，便于在副本上测试而不影响真实系统：

```bash
DYNABOOK_BACKUP_DIR=/tmp/backup \
DYNABOOK_WAKE_SCRIPT=/tmp/wake.sh \
DYNABOOK_USER_UNIT=/tmp/wake.service \
./dynabook-fix.sh wake
```

## 原理与致谢

### 原理

GPE 6F 由固件持续触发虚假中断（约 300 次/秒），经 IRQ 9（ACPI）全部落在 CPU0 上。它带来两个后果：挂起后约 2 秒把机器唤醒，无法进入 S0ix；醒着时把 CPU0 泡在内核态，导致满载、发热、耗电增加。主 EC 使用的是 **GPE 6E**（负责电池、风扇、热键等），不能关闭。

因此做法是 **永久 mask 6F**：

1. 开机 oneshot 服务 `dynabook-gpe6f-mask.service` 在系统启动时 mask；
2. 幂等 helper `/usr/local/bin/dynabook-gpe6f-mask.sh` 由所有入口共用；
3. systemd sleep hook 在睡眠周期前后都重新 mask（内核可能在睡眠中重置 GPE 状态），**不再 unmask**；
4. `systemd-suspend.service` 的 drop-in 在挂起失败/取消时也补一次 mask。

每秒 300 次的持续中断必然是固件虚假信号，真实硬件事件不会以此频率触发。而写入的 ACPI GPE mask 位由 EC 备用电源域维持，在 S5 关机下依然保持——这也解释了为何该修复同时让关机异常掉电恢复正常（运行时中断风暴与关机掉电同源，都出自该 EC 固件异常）。

`wake` 模块用 systemd sleep hook 解决少数桌面唤醒后输出接不回来的问题：systemd 在内核唤醒后**同步调用** hook，不依赖 D-Bus 信号时序（早期 gdbus monitor 方案在 s2idle 下会因 D-Bus 未就绪而丢信号，导致黑屏）。hook 遍历登录用户，按 compositor socket 以对应用户身份执行点屏命令。

### 致谢与差异

核心思路来自 [@soimy 的 dynabook-g83hs-acpi-fix](https://github.com/soimy/dynabook-g83hs-acpi-fix)。该仓库经过实机验证，但安装器针对 **G83/HS + BIOS 8.90** 做了硬性检查，并依赖 Python 3、ACPICA 工具（`iasl`/`acpiexec`）和内核 `CONFIG_ACPI_CONFIGFS`；它还包含 CHRG SSDT 补全和醒着时的 GPP_E4 修复（按其验证记录，单独补 CHRG 并不能阻止提前唤醒）。本脚本只取其中**屏蔽 6F**这一点，用纯 shell 的 systemd hook 实现，去掉机型/BIOS 限制和 Python/ACPICA 依赖；并在此基础上把 mask 从"仅睡眠期"扩展为"全程"，同时解决运行时 CPU0 满载与关机掉电；唤醒输出恢复也改为可靠的 systemd sleep hook + 自动检测桌面。

## License

MIT
