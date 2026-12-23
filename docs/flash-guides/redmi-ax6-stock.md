# Redmi AX6 · redmi_ax6-stock（原厂 UBI 布局）刷机说明

本固件按 MaoWrt 公开配方，将目标设备设为 `redmi_ax6-stock`（上游 `VIKINGYFY/immortalwrt` 分支 `main`）编译，
与 Redmi AX6 的 immortalwrt `redmi_ax6-stock`（原厂 UBI 布局：UBI 卷 0 = kernel、卷 1 = rootfs，`root=/dev/ubiblock0_1`）保持一致。

## 源码基线（与官方 maowrt v2026.12.22 AX6 包一致）
- 上游：`VIKINGYFY/immortalwrt` 分支 `main` 提交 `f9b0ce7650fdcc7f4793256a3ae43c1132e2bc49`（ImmortalWRT SNAPSHOT `r42672-f9b0ce7650`，2026-10-15）
- 内核：Linux **6.18.55**，apk 包管理体系，307 个包（与官方 AX6 包同一份 apk 清单）
- 差异仅一处：设备目标 `redmi_ax6-stock`（原厂 stock UBI 布局）而非 `redmi_ax6`，以匹配本机 mtd12 102.25MiB 与 `root=/dev/ubiblock0_1`

## 适用前提
- 设备：Redmi 红米路由器 AX6（IPQ8071A · 1GB 内存硬改 · 128MB NAND，无 USB）
- 本机实测布局（2026-12-23）：板名 `redmi,ax6-stock`，mtd12 rootfs 102.25MiB（0x6640000），UBI 卷 kernel+rootfs+rootfs_data，`root=/dev/ubiblock0_1`，U-Boot 为 pepe2k u-boot_mod `U-Boot 2016.01 (Dec 26 2021 - 16:35:38 +0800)`
- 当前系统：同板名 `redmi_ax6-stock` 且同布局的 OpenWrt/immortalwrt（后台或 SSH 可执行 `sysupgrade`）
- **不适用**：小米原厂系统、`redmi_ax6`（标准单大分区扩容布局 / 35.75M ubi_kernel + 82.125M 单卷 rootfs）、ubootmod 或任何第三方改版 U-Boot 布局

## 升级方式
1. 备份当前配置：`sysupgrade -b /tmp/backup.tar.gz`，并确认已有 ART/CAL 等完整分区备份。
2. 进入当前系统后台「系统 → 备份与升级」，上传 `maowrt-*-redmi-ax6-stock-squashfs-sysupgrade.bin`，**首次跨固件切换取消勾选保留配置**。
3. 刷完默认后台 `http://192.168.6.1`，账号 `root`，初始空密码；默认 Wi-Fi `MaoWrt-2.4G` / `MaoWrt-5G`（初始无密码，请尽快设置）。

## 回滚
保留当前 immortalwrt `redmi_ax6-stock` 的 sysupgrade 包，刷完后如异常可在 U-Boot 恢复或重新升级回滚包（不保留配置）。

## 默认配置说明（NAT1 全锥形）
- 官方猫饭默认启用 QCA NSS ECM 硬件加速（`/etc/init.d/qca-nss-ecm`，开机 S26 启动），但 `ecm.ko` 无 fullcone 实现且会绕过 nft fullcone 规则，全锥形 NAT1 会失效（NAT 类型测不出）。
- 本固件对 `redmi-ax6-stock` 默认：ECM 服务启动为空操作（由 `files/etc/init.d/qca-nss-ecm` 按板名门控），`firewall` 设为 `flow_offloading=1`、`flow_offloading_hw=1`、`fullcone=1`（与旧版 ImmortalWRT 可用配置一致）；包清单不变。
- 如需恢复 ECM 加速：`touch /etc/maowrt-enable-nss-ecm && reboot`（会牺牲全锥形 NAT1）。
