# Dynabook GPE 6F 休眠/唤醒修复

针对 Dynabook G83/HU、G83/HS（A010D 主板家族）固件 BUG 的一键修复脚本，适用于 Linux + systemd。

## 问题现象

- 挂起（suspend）后约 **2 秒就自动唤醒**，机器无法保持睡眠；
- 部分桌面（如 niri）唤醒后显示输出接不回来，屏幕全黑，被迫重启合成器，导致打开的窗口全部丢失；
- 根因是 ACPI **GPE 6F 中断风暴**：`/sys/firmware/acpi/interrupts/gpe6F` 以约 300 次/秒持续触发，通过 IRQ 9 立即把机器唤醒。

这是**固件级 BUG**，同一台机器安装 macOS 时也会出现（macOS 需要 OpenCore SSDT 补丁，本脚本不覆盖）。

## 适用机型

- Dynabook G83/HU（BIOS 8.60，实测）
- Dynabook G83/HS（BIOS 8.90，参考仓库验证）
- 其他 A010D 主板、存在 GPE 6F 中断风暴的机型

确认是否命中：

```bash
cat /sys/firmware/acpi/interrupts/gpe6F
# 数值快速增长、状态为 "enabled unmasked" 即命中
```

## 安装

```bash
git clone <本仓库地址>
cd dynabook-gpe6f-fix
chmod +x dynabook-fix.sh
./dynabook-fix.sh
```

直接运行（`all`）会安装核心修复并自动检测可选模块。需要 sudo 权限（脚本会自动提权）。

### 模块

| 命令 | 作用 |
|---|---|
| `./dynabook-fix.sh` / `all` | 安装全部（默认） |
| `./dynabook-fix.sh gpe6f` | **核心**：仅在挂起期间 mask GPE 6F，唤醒后 unmask |
| `./dynabook-fix.sh wake` | 唤醒后恢复显示输出（systemd 用户服务，自动检测桌面） |
| `./dynabook-fix.sh idle` | 仅检测到 Noctalia 时配置：5 分钟锁定 → 2 分钟息屏 → 15 分钟挂起 |
| `./dynabook-fix.sh status` | 查看当前配置 |
| `./dynabook-fix.sh remove` | 卸载并还原备份 |

`wake` 模块支持的桌面（自动检测，无需手动配置）：

- niri → `niri msg action power-on-monitors`
- sway → `swaymsg "output * dpms on"`
- Hyprland → `hyprctl dispatch dpms on`
- X11 → `xset dpms force on`
- 都检测不到则跳过（大多数桌面内核自己会恢复输出）

## 验证

```bash
systemctl suspend
```

等一分钟不要碰键鼠。正常的话机器保持睡眠，按电源键唤醒后屏幕亮起、窗口都还在。可查日志：

```bash
journalctl --user -t dynabook-resume-wake --since '10 min ago' --no-pager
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

核心思路来自 [@soimy 的 dynabook-g83hs-acpi-fix](https://github.com/soimy/dynabook-g83hs-acpi-fix)：
**只在睡眠期间屏蔽 GPE 6F，唤醒后恢复**。原仓库的安装器写死了 `G83/HS + BIOS 8.90`，本脚本去掉了机型限制，并把唤醒输出恢复改成了与桌面无关的通用实现。

## License

MIT
