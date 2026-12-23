#!/usr/bin/env bash
# =====================================================================
# MaoWrt Unified Build & Verification Script (scripts/build.sh)
# Runs inside Ubuntu 24.04 environment (local Lima VM or GitHub Actions)
# =====================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAOWRT_ROOT="${MAOWRT_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
DEVICES_JSON="$MAOWRT_ROOT/devices.json"
WORKDIR="${WORKDIR:-/workdir}"
DL_CACHE_DIR="${DL_CACHE_DIR:-$MAOWRT_ROOT/cache/dl}"
CCACHE_DIR="${CCACHE_DIR:-$WORKDIR/.ccache}"

SLUG="${1:-}"
CLEAN_OTHER="${CLEAN_OTHER:-0}"
SKIP_FEEDS="${SKIP_FEEDS:-0}"
export GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"

if [ -z "$SLUG" ]; then
  echo "Usage: $0 <device-slug>   (e.g. cudy-tr3000 | oray-x1pro | 7dr7299 | netcore-n30-pro | netcore-n60-pro | tenda-be7200-ultra)" >&2
  exit 1
fi

export TZ="Asia/Shanghai"
mkdir -p "$WORKDIR" "$DL_CACHE_DIR" "$CCACHE_DIR" "$MAOWRT_ROOT/output"

# Parse device metadata from devices.json
eval "$(python3 - "$DEVICES_JSON" "$SLUG" <<'PY'
import json, shlex, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
dev = next((d for d in data["devices"] if d["slug"] == sys.argv[2]), None)
if not dev:
    sys.exit(f"Device slug not found: {sys.argv[2]}")
for k, v in dev.items():
    if isinstance(v, bool):
        v_str = "1" if v else "0"
    else:
        v_str = str(v)
    print(f"DEV_{k.upper()}={shlex.quote(v_str)}")
PY
)"

SRC_DIR="$WORKDIR/src-${DEV_SOURCE_GROUP}"
OUT_DIR="$MAOWRT_ROOT/output/${DEV_SLUG}"
BUILD_DATE="$(date +'%Y.%m.%d')"
BUILD_STAMP="$(date +'%Y.%m.%d-%H%M')"
MAOWRT_VER="${MAOWRT_VER:-v${BUILD_DATE}}"

echo "=================================================================="
echo " MaoWrt Builder :: ${DEV_NAME} (${DEV_SLUG})"
echo " Source Group   :: ${DEV_SOURCE_GROUP} -> ${SRC_DIR}"
echo " Repo / Branch  :: ${DEV_REPO} @ ${DEV_BRANCH} (${DEV_COMMIT:-HEAD})"
echo " Profile        :: ${DEV_TARGET}/${DEV_SUBTARGET} :: ${DEV_DEVICE_PROFILE}"
echo " USB Lite       :: ${DEV_USB_LITE}"
echo "=================================================================="

# Optional disk cleanup of other source groups when free space on WORKDIR < 38 GiB
FREE_KB="$(df -Pk "$WORKDIR" | awk 'NR==2 {print $4}')"
FREE_GIB="$((FREE_KB / 1024 / 1024))"
echo "[DISK] Available on $WORKDIR: ${FREE_GIB} GiB"
if [ "$CLEAN_OTHER" = "1" ] || [ "$FREE_GIB" -lt 26 ]; then
  for d in "$WORKDIR"/src-*; do
    [ -d "$d" ] || continue
    if [ "$d" != "$SRC_DIR" ]; then
      echo "[DISK] Freeing space from inactive source tree: $d"
      rm -rf "$d"
    fi
  done
  FREE_KB="$(df -Pk "$WORKDIR" | awk 'NR==2 {print $4}')"
  echo "[DISK] Available after cleanup: $((FREE_KB / 1024 / 1024)) GiB"
fi

# 1. Clone or update upstream OpenWrt/ImmortalWrt source tree
if [ ! -d "$SRC_DIR/.git" ]; then
  echo "[1/7] Cloning ${DEV_REPO} (${DEV_BRANCH})..."
  git clone --branch "$DEV_BRANCH" --single-branch --filter=blob:none "$DEV_REPO" "$SRC_DIR"
else
  echo "[1/7] Reusing existing source tree ${SRC_DIR}..."
  git -C "$SRC_DIR" checkout -- target/linux package/emortal package/boot package/mtk package/kernel/linux feeds.conf.default include/ 2>/dev/null || true
fi

if [ -n "$DEV_COMMIT" ]; then
  CURRENT_HEAD="$(git -C "$SRC_DIR" rev-parse HEAD)"
  if [ "$CURRENT_HEAD" != "$DEV_COMMIT" ]; then
    git -C "$SRC_DIR" fetch --filter=blob:none origin "$DEV_COMMIT"
    git -C "$SRC_DIR" checkout --detach "$DEV_COMMIT"
  fi
fi
SRC_REV="$(git -C "$SRC_DIR" rev-parse --short=9 HEAD)"
echo "[SOURCE] Checked out revision: ${SRC_REV}"

# Link shared persistent dl/ directory AFTER preserving any git-tracked proprietary SDK tarballs in dl/
if [ -d "$SRC_DIR/dl" ] && [ ! -L "$SRC_DIR/dl" ]; then
  cp -a "$SRC_DIR/dl/." "$DL_CACHE_DIR/" 2>/dev/null || true
  rm -rf "$SRC_DIR/dl"
fi
if [ ! -L "$SRC_DIR/dl" ]; then
  ln -s "$DL_CACHE_DIR" "$SRC_DIR/dl"
fi
if git -C "$SRC_DIR" ls-tree -d HEAD dl >/dev/null 2>&1; then
  rm -rf /tmp/maowrt-git-dl
  mkdir -p /tmp/maowrt-git-dl
  if git -C "$SRC_DIR" archive HEAD dl 2>/dev/null | tar -x -C /tmp/maowrt-git-dl 2>/dev/null; then
    [ -d /tmp/maowrt-git-dl/dl ] && cp -an /tmp/maowrt-git-dl/dl/. "$DL_CACHE_DIR/" 2>/dev/null || true
  fi
  rm -rf /tmp/maowrt-git-dl
fi

# 2. Configure feeds (add official iStore feed) & update/install feeds
cd "$SRC_DIR"
if [ "$SKIP_FEEDS" = "1" ] && [ -d "$SRC_DIR/feeds/packages" ] && [ -d "$SRC_DIR/package/maofan/luci-theme-maofan" ]; then
  echo "[2/7 & 3/7] SKIP_FEEDS=1: Reusing already-prepared feeds & MaoFan packages..."
else
  echo "[2/7] Updating & installing feeds (including iStore)..."
  grep -q '^src-git istore ' feeds.conf.default || \
    echo 'src-git istore https://github.com/linkease/istore.git;main' >> feeds.conf.default

  ./scripts/feeds update -a

  # Optional exact feed pinning: reproduce the official build's feed commit for luci/packages
  # (feeds are otherwise rolling HEAD; e.g. luci 26.349~5ee584a / tailscale 1.106.4-r1)
  for _fed in luci packages; do
    _pin_name="$(echo "$_fed" | tr 'a-z' 'A-Z')"
    _pin_var="DEV_FEED_PIN_${_pin_name}"
    _pin="${!_pin_var:-}"
    if [ -n "$_pin" ] && [ -d "feeds/$_fed/.git" ]; then
      echo "[FEEDS] Pinning feeds/$_fed -> $_pin"
      git -C "feeds/$_fed" fetch --depth=1 origin "$_pin" 2>/dev/null || git -C "feeds/$_fed" fetch origin "$_pin" 2>/dev/null || true
      if [ "$_fed" = "luci" ]; then
        # keep a local branch named master at the pinned commit so LuCI reports "LuCI Master"
        git -C "feeds/$_fed" checkout --quiet -B master "$_pin"
      else
        git -C "feeds/$_fed" checkout --quiet --detach "$_pin"
      fi
      _got="$(git -C "feeds/$_fed" rev-parse HEAD)"
      if [ "$_got" != "$_pin" ]; then
        echo "[FATAL] feeds/$_fed pin mismatch: want=$_pin got=$_got" >&2
        exit 1
      fi
      echo "[FEEDS] feeds/$_fed pinned @ $(git -C "feeds/$_fed" rev-parse --short=9 HEAD) ($(git -C "feeds/$_fed" log -1 --format=%cs))"
    fi
  done

  # Optional per-path overlay from another commit of a pinned feed:
  # format "<commit-sha>:<path1> <path2>" (e.g. newer net/miniupnpd packaging on top of an older packages pin)
  if [ -n "${DEV_FEED_PACKAGES_OVERLAY:-}" ] && [ -d feeds/packages/.git ]; then
    _ov_ref="${DEV_FEED_PACKAGES_OVERLAY%%:*}"
    _ov_paths="${DEV_FEED_PACKAGES_OVERLAY#*:}"
    echo "[FEEDS] Overlaying feeds/packages paths from $_ov_ref: $_ov_paths"
    git -C feeds/packages fetch --depth=1 origin "$_ov_ref" 2>/dev/null || git -C feeds/packages fetch origin "$_ov_ref" 2>/dev/null || true
    # shellcheck disable=SC2086
    git -C feeds/packages checkout "$_ov_ref" -- $_ov_paths
    echo "[FEEDS] Overlay applied: $(git -C feeds/packages diff --stat "$DEV_FEED_PIN_PACKAGES" -- $_ov_paths | tail -1)"
    git -C feeds/packages reset --quiet
  fi

  if [ -f feeds/packages/lang/rust/Makefile ]; then
    sed -i 's/ci-llvm=true/ci-llvm=false/g' feeds/packages/lang/rust/Makefile || true
  fi
  if [ -f feeds/packages/libs/gnutls/Makefile ] && ! grep -q -- '--without-tpm2' feeds/packages/libs/gnutls/Makefile; then
    sed -i '/package.mk/a CONFIGURE_ARGS += --without-tpm2' feeds/packages/libs/gnutls/Makefile || true
  fi
  if [ -d feeds/luci/collections ]; then
    find feeds/luci/collections -type f -name "Makefile" -exec sed -i "/attendedsysupgrade/d" {} + 2>/dev/null || true
  fi
  ./scripts/feeds install -a

  # Backport luci-app-filemanager from upstream LuCI if missing in current branch's LuCI feed
  if [ ! -d feeds/luci/applications/luci-app-filemanager ] && [ ! -d package/luci-app-filemanager ]; then
    echo "[FEEDS] Fetching lightweight luci-app-filemanager from upstream openwrt/luci..."
    rm -rf /tmp/luci-filemanager-sparse
    git clone --depth=1 --filter=blob:none --sparse https://github.com/openwrt/luci.git /tmp/luci-filemanager-sparse
    git -C /tmp/luci-filemanager-sparse sparse-checkout set applications/luci-app-filemanager
    cp -a /tmp/luci-filemanager-sparse/applications/luci-app-filemanager package/luci-app-filemanager
    rm -rf /tmp/luci-filemanager-sparse
  fi

  # 3. Integrate latest MaoFan Core Ecosystem (Theme + Dashboard + STUN + Gateway + Quark Lite)
  echo "[3/7] Pulling latest MaoFan Core Ecosystem packages..."
  rm -rf package/maofan /tmp/maofan-pkgs
  mkdir -p package/maofan /tmp/maofan-pkgs

  maofan_clone() {  # $1=url $2=dest $3=optional commit pin
    local _url="$1" _dest="$2" _pin="${3:-}"
    git clone --depth=1 "$_url" "$_dest"
    if [ -n "$_pin" ]; then
      git -C "$_dest" fetch --depth=1 origin "$_pin" 2>/dev/null || git -C "$_dest" fetch origin "$_pin" 2>/dev/null || true
      git -C "$_dest" checkout --quiet --detach "$_pin"
      if [ "$(git -C "$_dest" rev-parse HEAD)" != "$_pin" ]; then
        echo "[FATAL] maofan pin mismatch: $_url@$_pin" >&2
        exit 1
      fi
      echo "[MAOFAN] $_url pinned @ $(git -C "$_dest" rev-parse --short=9 HEAD)"
    fi
  }

  maofan_clone https://github.com/huladabang/luci-theme-maofan.git /tmp/maofan-pkgs/luci-theme-maofan "${DEV_MAOFAN_THEME_COMMIT:-}"
  cp -a /tmp/maofan-pkgs/luci-theme-maofan/packages/luci-theme-maofan package/maofan/
  cp -a /tmp/maofan-pkgs/luci-theme-maofan/packages/luci-app-maofan package/maofan/
  cp -a /tmp/maofan-pkgs/luci-theme-maofan/packages/maofan-data package/maofan/
  cp -a /tmp/maofan-pkgs/luci-theme-maofan/packages/maofan-stun package/maofan/

  maofan_clone https://github.com/huladabang/luci-app-device-gateway.git /tmp/maofan-pkgs/luci-app-device-gateway "${DEV_MAOFAN_GATEWAY_COMMIT:-}"
  cp -a /tmp/maofan-pkgs/luci-app-device-gateway package/maofan/luci-app-device-gateway

  maofan_clone https://github.com/huladabang/openlist-quark-lite.git /tmp/maofan-pkgs/openlist-quark-lite "${DEV_MAOFAN_QUARK_COMMIT:-}"
  cp -a /tmp/maofan-pkgs/openlist-quark-lite/quark-webdav-lite package/maofan/quark-webdav-lite

  rm -rf /tmp/maofan-pkgs
fi

# Ensure Tokisaki-Galaxy/luci-app-tailscale-community is integrated without colliding with upstream feeds
if [ -d feeds/luci/applications/luci-app-tailscale-community ]; then
  echo "[FEEDS] Using upstream feeds/luci/applications/luci-app-tailscale-community..."
  rm -rf package/custom/luci-app-tailscale-community
  [ -L package/feeds/luci/luci-app-tailscale-community ] || ./scripts/feeds install luci-app-tailscale-community
elif [ ! -d package/custom/luci-app-tailscale-community ] || ! grep -q '^PKG_VERSION:=' package/custom/luci-app-tailscale-community/Makefile; then
  echo "[FEEDS] Cloning Tokisaki-Galaxy/luci-app-tailscale-community (master) -> package/custom/luci-app-tailscale-community..."
  rm -rf /tmp/luci-tailscale-community package/custom/luci-app-tailscale-community
  git clone --depth=1 --branch master https://github.com/Tokisaki-Galaxy/luci-app-tailscale-community.git /tmp/luci-tailscale-community
  TS_EPOCH="$(git -C /tmp/luci-tailscale-community log -1 --format=%ct)"
  TS_SHA="$(git -C /tmp/luci-tailscale-community rev-parse --short=7 HEAD)"
  TS_VER="$(date -u -d "@${TS_EPOCH}" +'%Y.%m.%d')~${TS_SHA}"
  mkdir -p package/custom
  cp -a /tmp/luci-tailscale-community/luci-app-tailscale-community package/custom/luci-app-tailscale-community
  sed -i "/^LUCI_PKGARCH:=all/a PKG_VERSION:=${TS_VER}\nPKG_RELEASE:=1\nPKG_BUILD_DEPENDS:=luci-base/host" package/custom/luci-app-tailscale-community/Makefile
  rm -rf /tmp/luci-tailscale-community
fi

# Ensure package/emortal/autosamba is present (for forks like VIKINGYFY that omit autosamba from package/emortal)
if [ ! -d package/emortal/autosamba ]; then
  echo "[FEEDS] Fetching lightweight package/emortal/autosamba from official immortalwrt/immortalwrt..."
  mkdir -p package/emortal/autosamba/files
  curl -fsSL "https://raw.githubusercontent.com/immortalwrt/immortalwrt/master/package/emortal/autosamba/Makefile" -o package/emortal/autosamba/Makefile
  curl -fsSL "https://raw.githubusercontent.com/immortalwrt/immortalwrt/master/package/emortal/autosamba/files/20-smb" -o package/emortal/autosamba/files/20-smb
  chmod 0755 package/emortal/autosamba/files/20-smb
fi
# Prevent upstream autosamba 20-smb from blocking procd hotplug queue (26 x 30s sleep on internal eMMC mmcblk* partitions!)
if [ -f package/emortal/autosamba/files/20-smb ]; then
  sed -i '/mmcblk\*);;/d; /^[[:space:]]*wait_for_init[[:space:]]*$/d' package/emortal/autosamba/files/20-smb
fi

# 4. Apply targeted upstream slimming & device cleanups
echo "[4/7] Applying MaoWrt slimming & platform fixups..."
# Remove dead +e2fsprogs and +kmod-usb-storage-extras dependencies from emortal/automount (and migrate +kmod-fs-ntfs -> +kmod-fs-ntfs3 for Linux 6.18+)
if [ -f package/emortal/automount/Makefile ]; then
  sed -i '/+e2fsprogs/d; /kmod-usb-storage-extras/d; s/+kmod-fs-ntfs$/+kmod-fs-ntfs3/' package/emortal/automount/Makefile
fi

# Remove unnecessary +kmod-fs-btrfs dependency from 237's luci-app-turboacc-mtk (~1MB saved)
if [ -f package/mtk/applications/luci-app-turboacc-mtk/Makefile ]; then
  sed -i 's/+kmod-fs-btrfs //g' package/mtk/applications/luci-app-turboacc-mtk/Makefile
fi

# On 237 openwrt-24.10-6.6, apply Oray X1 Pro board support, clean conflicting open-source mt76 packages,
# and fix TR3000/X1Pro nand_do_upgrade in platform.sh
if [ "$DEV_SOURCE_GROUP" = "237-2410-6.6" ] && [ -f target/linux/mediatek/image/filogic.mk ]; then
  python3 "$MAOWRT_ROOT/patches/237-2410-6.6/apply_237_fixes.py" "$MAOWRT_ROOT"
fi

# On 237 mt798x-mt799x-6.6-mtwifi, add Tenda BE7200 Ultra / BE12 Pro (MT7987A + MT7992E closed-source Wi-Fi 7)
if [ "$DEV_SOURCE_GROUP" = "237-mtwifi7-6.6" ] && [ -f target/linux/mediatek/image/filogic.mk ]; then
  python3 "$MAOWRT_ROOT/patches/237-mtwifi7-6.6/apply_237_mtwifi7_fixes.py" "$MAOWRT_ROOT"
fi

# On VIKINGYFY qualcommax (IPQ60xx / IPQ807x / IPQ50xx ath11k + nss_offload=1), fix open Wi-Fi
# (encryption='none') peer authorization in NSS wifili on IEEE80211_STA_AUTHORIZED transitions
if [ "$DEV_SOURCE_GROUP" = "vikingyfy-qualcommax" ] && [ -d package/kernel/mac80211/patches/nss/ath11k ]; then
  python3 "$MAOWRT_ROOT/patches/vikingyfy-qualcommax/apply_vikingyfy_qualcommax_fixes.py" "$MAOWRT_ROOT"
fi

# 7DR7299 CPU frequency display polish
if [ "$DEV_SLUG" = "7dr7299" ] && [ -f package/emortal/autocore/files/generic/cpuinfo ]; then
  grep -q 'filogic_a73' package/emortal/autocore/files/generic/cpuinfo || \
    sed -i '/"mediatek"\/\*|"mvebu"\/\*)/i "mediatek/filogic_a73")\n\tcpu_freq="1.8GHz" ;;' \
      package/emortal/autocore/files/generic/cpuinfo
fi

# Base-files LAN IP 192.168.6.1 & empty initial root password
sed -i 's/192\.168\.[0-9]*\.[0-9]*/192.168.6.1/g' package/base-files/files/bin/config_generate
sed -i -E 's|^root:[^:]*:|root::|' package/base-files/files/etc/shadow

# Default Wi-Fi SSIDs -> MaoWrt-2.4G / MaoWrt-5G (/ MaoWrt-6G), open by default:
# 1) 237 proprietary mtwifi-cfg (MT7981 / MT7986 / MT7988+MT7992)
if [ -f package/mtk/applications/mtwifi-cfg/files/mtwifi.sh ]; then
  sed -i \
    -e 's/ImmortalWrt-2\.4G/MaoWrt-2.4G/g' \
    -e 's/ImmortalWrt-5G/MaoWrt-5G/g' \
    -e 's/ImmortalWrt-6G/MaoWrt-6G/g' \
    -e 's/OpenWrt-2\.4G/MaoWrt-2.4G/g' \
    -e 's/OpenWrt-5G/MaoWrt-5G/g' \
    package/mtk/applications/mtwifi-cfg/files/mtwifi.sh
fi
# On VIKINGYFY qualcommbe/ipq95xx, auto-detect active UBI MTD slot (rootfs vs rootfs_1)
# so in-system LuCI sysupgrade works on BOTH stock Xiaomi dual-slot NAND and expanded single-slot U-Boot
if [ "$DEV_SOURCE_GROUP" = "vikingyfy-qualcommbe" ] && [ -f target/linux/qualcommbe/ipq95xx/base-files/lib/upgrade/platform.sh ]; then
  python3 - <<'PY'
from pathlib import Path
p = Path("target/linux/qualcommbe/ipq95xx/base-files/lib/upgrade/platform.sh")
txt = p.read_text(encoding="utf-8")
old_blk = "\txiaomi,be10000|\\\n\txiaomi,be10000-es)\n\t\tnand_do_upgrade \"$1\"\n\t\t;;"
new_blk = (
    "\txiaomi,be10000|\\\n\txiaomi,be10000-es)\n"
    "\t\tif [ -e /sys/class/ubi/ubi0/mtd_num ]; then\n"
    "\t\t\tactive_mtd=\"$(cat /sys/class/ubi/ubi0/mtd_num 2>/dev/null)\"\n"
    "\t\t\tactive_name=\"$(cat /sys/class/mtd/mtd${active_mtd}/name 2>/dev/null)\"\n"
    "\t\t\tcase \"$active_name\" in\n"
    "\t\t\t\trootfs|rootfs_1) CI_UBIPART=\"$active_name\" ;;\n"
    "\t\t\tesac\n"
    "\t\tfi\n"
    "\t\tnand_do_upgrade \"$1\"\n\t\t;;"
)
if "active_mtd=" not in txt and old_blk in txt:
    p.write_text(txt.replace(old_blk, new_blk), encoding="utf-8")
PY
fi

# 2) Mainline mac80211 wifi-scripts (immortalwrt/master & VIKINGYFY qualcommax/qualcommbe)
if [ -f package/network/config/wifi-scripts/files/lib/wifi/mac80211.uc ]; then
  python3 - <<'PY'
from pathlib import Path
p = Path("package/network/config/wifi-scripts/files/lib/wifi/mac80211.uc")
txt = p.read_text(encoding="utf-8")
# 2a) Legacy stdout-UCI mac80211.uc (immortalwrt/master & VIKINGYFY main)
# SSID policy identical to official MaoWrt AX6 image: 2.4G -> MaoWrt-2.4G; 5G VHT -> MaoWrt-IoT (disabled),
# first non-VHT 5G -> MaoWrt-5G, second -> MaoWrt-5.8G; 6G -> MaoWrt-6G
if "let idx = 0;\nlet commit;" in txt:
    txt = txt.replace("let idx = 0;\nlet commit;", "let idx = 0;\nlet seen_5g_main = 0;\nlet commit;", 1)
for old_lit in ['"ImmortalWrt"', '"OpenWrt"', "'ImmortalWrt'", "'OpenWrt'", "'OWRT'", '"OWRT"']:
    target = f"defaults?.ssid || {old_lit}"
    if target in txt:
        txt = txt.replace(
            target,
            'defaults?.ssid || (band_name == "2g" ? "MaoWrt-2.4G" : (band_name == "5g" ? ((true && substr(htmode, 0, 3) == "VHT") ? "MaoWrt-IoT" : (seen_5g_main++ == 0 ? "MaoWrt-5G" : "MaoWrt-5.8G")) : (band_name == "6g" ? "MaoWrt-6G" : "MaoWrt")))',
        )
if "set ${si}.disabled='0'" in txt:
    txt = txt.replace(
        "set ${si}.disabled='0'",
        'set ${si}.disabled=\'${(band_name == "5g" && substr(htmode, 0, 3) == "VHT") ? "1" : "0"}\'',
    )
old_enc_block = "set ${si}.encryption='${defaults?.encryption || 'psk2+ccmp'}'\nset ${si}.key='${defaults?.key || '12345678'}'"
if old_enc_block in txt:
    txt = txt.replace(old_enc_block, "set ${si}.encryption='${defaults?.encryption || encryption}'\nset ${si}.key='${defaults?.key || ''}'")
# 2b) Direct-ucode-UCI mac80211.uc (VIKINGYFY owrt / OpenWrt 2026+, including Tri-band 2.4G + 5.2G + 5.8G/6G)
if "function default_ssid(band, first_channel)" in txt:
    if "MaoWrt-2.4G" not in txt:
        txt = txt.replace(
            "function default_ssid(band, first_channel) {\n",
            "function default_ssid(band, first_channel) {\n"
            "\t\tif (!preset)\n"
            "\t\t\treturn band == '2G' ? 'MaoWrt-2.4G' : (band == '5G' ? 'MaoWrt-5G' : (band == '6G' ? 'MaoWrt-6G' : 'MaoWrt'));\n",
        )
    txt = txt.replace("uc(configured_country || 'US')", "uc(configured_country || 'CN')")
    txt = txt.replace(
        "encryption: defaults?.encryption || (sae ? 'sae+ccmp' : 'psk2+ccmp'),",
        "encryption: defaults?.encryption || (sae ? (preset?.key ? 'sae+ccmp' : 'owe') : (preset?.key ? 'psk2+ccmp' : 'none')),",
    )
    txt = txt.replace(
        "key: defaults?.key || (ap_defaults && preset ? preset.key : '12345678'),",
        "key: defaults?.key || (ap_defaults && preset?.key ? preset.key : null),",
    )
    txt = txt.replace("'OWRT'", "'MaoWrt'").replace('"OWRT"', '"MaoWrt"')
p.write_text(txt, encoding="utf-8")
PY
fi

# Inject custom files/ (99-maowrt-defaults, banner, release branding, USB WAN hotplug)
rm -rf "$SRC_DIR/files"
mkdir -p "$SRC_DIR/files/etc/uci-defaults"
cp -a "$MAOWRT_ROOT/files/etc/uci-defaults/99-maowrt-defaults" "$SRC_DIR/files/etc/uci-defaults/99-maowrt-defaults"
chmod 0755 "$SRC_DIR/files/etc/uci-defaults/99-maowrt-defaults"

# AX6 stock (1GB / stock layout): QCA NSS ECM has no fullcone support and bypasses
# the nft fullcone rules (NAT1 detection fails). Disable ECM on this device only,
# keep NSS WiFi offload + pbuf, and use fw4 flow offloading instead.
if [ "$DEV_SLUG" = "redmi-ax6-stock" ]; then
  mkdir -p "$SRC_DIR/files/etc/init.d"
  cp -a "$MAOWRT_ROOT/files/etc/init.d/qca-nss-ecm" "$SRC_DIR/files/etc/init.d/qca-nss-ecm"
  chmod 0755 "$SRC_DIR/files/etc/init.d/qca-nss-ecm"
  cp -a "$MAOWRT_ROOT/files/etc/uci-defaults/97-ax6-stock-nat1" "$SRC_DIR/files/etc/uci-defaults/97-ax6-stock-nat1"
  chmod 0755 "$SRC_DIR/files/etc/uci-defaults/97-ax6-stock-nat1"
fi

if [ "$DEV_USB_LITE" = "1" ]; then
  mkdir -p "$SRC_DIR/files/etc/hotplug.d/net"
  cp -a "$MAOWRT_ROOT/files/etc/hotplug.d/net/99-maowrt-usbwan" "$SRC_DIR/files/etc/hotplug.d/net/99-maowrt-usbwan"
  chmod 0755 "$SRC_DIR/files/etc/hotplug.d/net/99-maowrt-usbwan"
fi

# Align Tenda BE7200 Ultra closed-source MT7992 init dat with verified stable profile (no experimental MloSyncTx/RED flags)
if [ "$DEV_SLUG" = "tenda-be7200-ultra" ]; then
  mkdir -p "$SRC_DIR/files/etc/wireless/mediatek"
  cat > "$SRC_DIR/files/etc/wireless/mediatek/mt7992.1.dat" <<'EOF'
#The word of "Default" must not be removed
Default
BN0_profile_path=/etc/wireless/mediatek/mt7992.b0.dat
BN1_profile_path=/etc/wireless/mediatek/mt7992.b1.dat
E2pAccessMode=2
TestModeEn=0
WHNAT=1
EOF
fi

cat > "$SRC_DIR/files/etc/banner" <<EOF
  __  __             __        __     _
 |  \/  | __ _  ___  \ \      / /_ __| |_
 | |\/| |/ _\` |/ _ \  \ \ /\ / /| '__| __|
 | |  | | (_| | (_) |  \ V  V / | |  | |_
 |_|  |_|\__,_|\___/    \_/\_/  |_|   \__|
 -----------------------------------------------------
  MaoWrt ${MAOWRT_VER} (${DEV_NAME} · ${SRC_REV})
  Build Date : ${BUILD_STAMP} (Asia/Shanghai)
  Powered by : 猫点饭 https://mao.fan
 -----------------------------------------------------
EOF

cat > "$SRC_DIR/files/etc/uci-defaults/98-maowrt-release" <<EOF
#!/bin/sh
if [ -f /etc/openwrt_release ]; then
	sed -i "s|^DISTRIB_ID=.*|DISTRIB_ID='MaoWrt'|" /etc/openwrt_release
	sed -i "s|^DISTRIB_DESCRIPTION=.*|DISTRIB_DESCRIPTION='MaoWrt ${MAOWRT_VER} (${SRC_REV} · mao.fan)'|" /etc/openwrt_release
fi
if [ -f /usr/lib/os-release ]; then
	sed -i 's|^NAME=.*|NAME="MaoWrt"|' /usr/lib/os-release
	sed -i 's|^PRETTY_NAME=.*|PRETTY_NAME="MaoWrt ${MAOWRT_VER} (mao.fan)"|' /usr/lib/os-release
fi
exit 0
EOF
chmod 0755 "$SRC_DIR/files/etc/uci-defaults/98-maowrt-release"

# 5. Compose layered .config
echo "[5/7] Composing layered .config..."
rm -f .config
if [ -n "$DEV_BASE_DEFCONFIG" ] && [ -f "$DEV_BASE_DEFCONFIG" ]; then
  # Strip multi-profile target lines, proxy bloat, and ip-tiny from upstream defconfig before applying single-device layers
  grep -vE '^(CONFIG_TARGET_mediatek|CONFIG_TARGET_MULTI_PROFILE|CONFIG_TARGET_PER_DEVICE_ROOTFS|CONFIG_TARGET_DEVICE_|CONFIG_PACKAGE_luci-app-ssr-plus|CONFIG_PACKAGE_luci-app-passwall|CONFIG_PACKAGE_luci-app-vssr|CONFIG_PACKAGE_luci-app-wrtbwmon|CONFIG_PACKAGE_tcpdump|CONFIG_PACKAGE_ip-tiny)' \
    "$DEV_BASE_DEFCONFIG" > .config
else
  touch .config
fi

cat "$MAOWRT_ROOT/$DEV_DEVICE_CONFIG" >> .config
cat "$MAOWRT_ROOT/$DEV_PLATFORM_CONFIG" >> .config
cat "$MAOWRT_ROOT/configs/common.config" >> .config
if [ "$DEV_USB_LITE" = "1" ]; then
  cat "$MAOWRT_ROOT/configs/usb-lite.config" >> .config
else
  cat "$MAOWRT_ROOT/configs/no-usb.config" >> .config
fi
# Re-apply device config after usb-lite/no-usb so per-device requirements (e.g. eMMC mkf2fs/f2fsck) win
cat "$MAOWRT_ROOT/$DEV_DEVICE_CONFIG" >> .config

# Enable host ccache, external Go bootstrap (required on linux/arm64 & speeds up x86_64 CI), & fast CDN localmirror
mkdir -p "$WORKDIR/.gocache"
cat >> .config <<EOF
CONFIG_CCACHE=y
CONFIG_CCACHE_DIR="${CCACHE_DIR}"
CONFIG_DEVEL=y
CONFIG_LOCALMIRROR="https://sources.cdn.openwrt.org"
CONFIG_GOLANG_BUILD_CACHE_DIR="${WORKDIR}/.gocache"
EOF
if [ -x /usr/local/go/bin/go ]; then
  echo 'CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="/usr/local/go"' >> .config
elif command -v go >/dev/null 2>&1; then
  echo "CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT=\"$(go env GOROOT)\"" >> .config
fi

make defconfig

# Re-apply explicit exclusions once more in case any default dependency selected an unwanted tool,
# followed by device-specific overrides (highest precedence), then finalize defconfig
cat "$MAOWRT_ROOT/configs/common.config" >> .config
if [ "$DEV_USB_LITE" = "1" ]; then
  cat "$MAOWRT_ROOT/configs/usb-lite.config" >> .config
else
  cat "$MAOWRT_ROOT/configs/no-usb.config" >> .config
fi
cat "$MAOWRT_ROOT/$DEV_DEVICE_CONFIG" >> .config
make defconfig

echo "[PRE-CHECK] Verifying target & key packages in resolved .config..."
grep -E "^CONFIG_TARGET_.*DEVICE_${DEV_DEVICE_PROFILE}=y$" .config
REQUIRED_PKGS=(luci-theme-maofan luci-app-maofan maofan-data maofan-stun luci-app-device-gateway quark-webdav-lite luci-app-store tailscale luci-app-tailscale-community luci-i18n-tailscale-community-zh-cn ip-full kmod-tun)
if [ "${DEV_STORAGE_TYPE:-nand}" = "emmc" ]; then
  REQUIRED_PKGS+=(kmod-fs-f2fs mkf2fs f2fsck)
  if [ "$DEV_TARGET" = "mediatek" ]; then
    REQUIRED_PKGS+=(kmod-mmc)
  fi
fi
for req in "${REQUIRED_PKGS[@]}"; do
  if ! grep -q "^CONFIG_PACKAGE_${req}=y$" .config; then
    echo "[FATAL] Required package CONFIG_PACKAGE_${req}=y was not resolved in .config!" >&2
    exit 1
  fi
done
for ban in luci-app-openclash luci-app-passwall luci-app-homeproxy luci-app-ssr-plus luci-app-daed ruby ip-tiny; do
  if grep -q "^CONFIG_PACKAGE_${ban}=y$" .config; then
    echo "[FATAL] Banned/conflicting package CONFIG_PACKAGE_${ban}=y found in .config!" >&2
    exit 1
  fi
done
if grep -qE '^CONFIG_FEED_istore=[ym]$' .config; then
  echo "[FATAL] CONFIG_FEED_istore must be disabled in .config so distfeeds.conf/distfeeds.list contains no 404 /istore URL!" >&2
  exit 1
fi
if grep -q '^CONFIG_PACKAGE_kmod-ath11k=y$' .config && { grep -qE '^CONFIG_ATH11K_NSS_SUPPORT=y$' .config || grep -q 'MODPARAMS\.ath11k:=.*nss_offload=1' package/kernel/mac80211/ath.mk 2>/dev/null; }; then
  if ! grep -rqE 'ath11k_nss_set_peer_auth_flag|nss_wifi_peer_authorize' package/kernel/mac80211/patches/ 2>/dev/null; then
    echo "[FATAL] ath11k NSS offload is enabled, but mac80211 patches lack STA_AUTHORIZED NSS peer authorization (open Wi-Fi encryption='none' will drop 100% RX/DHCP packets)!" >&2
    exit 1
  fi
fi

# 6. Download sources & compile firmware
echo "[6/7] Downloading package tarballs to persistent dl/..."
make download -j8
find "$DL_CACHE_DIR" -maxdepth 1 -type f -size 0 -print -delete || true

echo "[6/7] Cleaning target rootfs staging & MTK chipset drivers for clean profile switch..."
rm -rf "$SRC_DIR"/staging_dir/target-*/root-* "$SRC_DIR"/build_dir/target-*/root-* "$SRC_DIR"/bin/targets/*
if [ -d "$SRC_DIR/package/mtk/drivers" ]; then
  for mtk_drv in mt_wifi mt_hwifi mt_wifi7 warp conninfra wifi-profile; do
    [ -d "$SRC_DIR/package/mtk/drivers/$mtk_drv" ] && make "package/mtk/drivers/$mtk_drv/clean" >/dev/null 2>&1 || true
  done
fi
[ -d "$SRC_DIR/package/mtk/applications/mtwifi-cfg" ] && make "package/mtk/applications/mtwifi-cfg/clean" >/dev/null 2>&1 || true
[ -d "$SRC_DIR/package/network/config/wifi-scripts" ] && make "package/network/config/wifi-scripts/clean" >/dev/null 2>&1 || true
[ -d "$SRC_DIR/package/base-files" ] && make "package/base-files/clean" >/dev/null 2>&1 || true
[ -d "$SRC_DIR/package/boot/uboot-envtools" ] && make "package/boot/uboot-envtools/clean" >/dev/null 2>&1 || true

echo "[6/7] Compiling MaoWrt for ${DEV_NAME} with $(nproc) threads..."
export CCACHE_DIR
export PATH="$SRC_DIR/staging_dir/hostpkg/bin:$SRC_DIR/staging_dir/host/bin:$PATH"
if ! make -j"$(nproc)"; then
  echo "[RETRY] Multi-threaded compile hit an error; retrying single-threaded with V=s..."
  make -j1 V=s
fi

# 7. Collect artifacts, normalize filenames to maowrt-*, & run strict self-check report
echo "[7/7] Collecting firmware artifacts, normalizing to maowrt-* naming & running self-check..."
BIN_DIR="$SRC_DIR/bin/targets/${DEV_TARGET}/${DEV_SUBTARGET}"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

cp -f "$SRC_DIR/.config" "$OUT_DIR/build.config"
for meta_f in profiles.json version.buildinfo; do
  [ -f "$BIN_DIR/$meta_f" ] && cp -f "$BIN_DIR/$meta_f" "$OUT_DIR/$meta_f"
done

# Copy & rename sysupgrade / factory / initramfs / manifest so zero "immortalwrt-*" filenames remain
SYSUPG_RAW="$(find "$BIN_DIR" -maxdepth 1 -type f \( -name "*${DEV_DEVICE_PROFILE}-squashfs-sysupgrade.bin" -o -name "*${DEV_DEVICE_PROFILE}-squashfs-sysupgrade.itb" \) | sort | head -n1 || true)"
if [ -z "$SYSUPG_RAW" ]; then
  echo "[FATAL] Expected sysupgrade image for ${DEV_DEVICE_PROFILE} not found in ${BIN_DIR}!" >&2
  ls -la "$BIN_DIR" >&2 || true
  exit 1
fi
SYSUPG_EXT=".bin"
[[ "$SYSUPG_RAW" == *.itb ]] && SYSUPG_EXT=".itb"
cp -f "$SYSUPG_RAW" "$OUT_DIR/maowrt-${MAOWRT_VER}-${DEV_SLUG}-squashfs-sysupgrade${SYSUPG_EXT}"

FACTORY_RAW="$(find "$BIN_DIR" -maxdepth 1 -type f \( -name "*${DEV_DEVICE_PROFILE}-squashfs-factory.bin" -o -name "*${DEV_DEVICE_PROFILE}-factory.bin" \) | sort | head -n1 || true)"
if [ -n "$FACTORY_RAW" ]; then
  cp -f "$FACTORY_RAW" "$OUT_DIR/maowrt-${MAOWRT_VER}-${DEV_SLUG}-squashfs-factory.bin"
fi

FACTORY_UBI_RAW="$(find "$BIN_DIR" -maxdepth 1 -type f \( -name "*${DEV_DEVICE_PROFILE}-squashfs-factory.ubi" -o -name "*${DEV_DEVICE_PROFILE}-factory.ubi" \) | sort | head -n1 || true)"
if [ -n "$FACTORY_UBI_RAW" ]; then
  cp -f "$FACTORY_UBI_RAW" "$OUT_DIR/maowrt-${MAOWRT_VER}-${DEV_SLUG}-squashfs-factory.ubi"
fi

INITRAMFS_RAW="$(find "$BIN_DIR" -maxdepth 1 -type f \( -name "*${DEV_DEVICE_PROFILE}-initramfs-*" \) | sort | head -n1 || true)"
if [ -n "$INITRAMFS_RAW" ]; then
  INIT_SUFFIX="${INITRAMFS_RAW##*${DEV_DEVICE_PROFILE}-}"
  cp -f "$INITRAMFS_RAW" "$OUT_DIR/maowrt-${MAOWRT_VER}-${DEV_SLUG}-${INIT_SUFFIX}"
fi

MANIFEST_RAW="$(find "$BIN_DIR" -maxdepth 1 -type f -name "*${DEV_DEVICE_PROFILE}.manifest" | sort | head -n1 || true)"
if [ -z "$MANIFEST_RAW" ]; then
  MANIFEST_RAW="$(find "$BIN_DIR" -maxdepth 1 -type f -name "*.manifest" | sort | head -n1 || true)"
fi
if [ -n "$MANIFEST_RAW" ]; then
  cp -f "$MANIFEST_RAW" "$OUT_DIR/maowrt-${MAOWRT_VER}-${DEV_SLUG}.manifest"
fi

# Locate raw rootfs squashfs & kernel image in build_dir for exact partition sizing
KDIR="$(find "$SRC_DIR/build_dir/target-"* -maxdepth 2 -type d -name "linux-${DEV_TARGET}_${DEV_SUBTARGET}" | head -n1 || true)"
ROOTFS_SQFS=""
KERNEL_BIN=""
if [ -n "$KDIR" ]; then
  ROOTFS_SQFS="$(find "$KDIR" -maxdepth 2 -name "root.squashfs*" | sort | head -n1 || true)"
  KERNEL_BIN="$(find "$KDIR" -maxdepth 1 \( -name "*${DEV_DEVICE_PROFILE}*-kernel.bin" -o -name "*${DEV_DEVICE_PROFILE}*-uImage.itb" \) ! -name "*initramfs*" | sort | head -n1 || true)"
fi

python3 "$MAOWRT_ROOT/scripts/verify_build.py" \
  --devices-json "$DEVICES_JSON" \
  --slug "$DEV_SLUG" \
  --output-dir "$OUT_DIR" \
  --rootfs-squashfs "$ROOTFS_SQFS" \
  --kernel-bin "$KERNEL_BIN"

(cd "$OUT_DIR" && shasum -a 256 maowrt-* REPORT.md manifest-entry.json > SHA256SUMS.txt 2>/dev/null || sha256sum maowrt-* REPORT.md manifest-entry.json > SHA256SUMS.txt)
echo "[DONE] MaoWrt-named artifacts & self-check report saved to: $OUT_DIR"
