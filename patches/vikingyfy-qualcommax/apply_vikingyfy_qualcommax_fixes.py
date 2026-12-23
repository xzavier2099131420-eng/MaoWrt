#!/usr/bin/env python3
"""
Apply MaoWrt targeted fixes onto VIKINGYFY/immortalwrt (main / qualcommax):
1. Install 999-935-ath11k-nss-authorize-peer-on-sta-state.patch into
   package/kernel/mac80211/patches/nss/ath11k/ so open Wi-Fi networks
   (encryption='none', e.g. out-of-the-box MaoWrt-2.4G / MaoWrt-5G and
   guest open SSIDs) properly authorize peers in Qualcomm NSS wifili
   (fixing RX=0 / DHCP failure when nss_offload=1).
2. Backport the upstream VIKINGYFY SONiC fullcone inbound tuple fix
   (commit 3b619d935a "fix: correct SONiC fullcone inbound tuple direction",
   fullconenat-sonic 20261116-r1) onto the v2026.12.22 base (f9b0ce7650):
   - replace target/linux/generic/hack-6.18/984-add-sonic-fullcone-support.patch
   - replace package/network/utils/fullconenat-sonic/Makefile (version 20261116)
   Without the fix the inbound DNAT lookup keeps a reversed tuple direction,
   so external peers cannot reach the fullcone mapping (NAT1 fails).
3. If a patch file changed or was newly added while an older build_dir exists,
   remove the stale build_dir (mac80211-* / linux-*) so OpenWrt cleanly
   re-prepares and rebuilds the affected kernel modules.
"""
import shutil
import sys
from pathlib import Path


def sync_file(src: Path, dst: Path, label: str) -> bool:
    src_bytes = src.read_bytes()
    changed = (not dst.is_file()) or (dst.read_bytes() != src_bytes)
    if changed:
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        print(f"[PATCH] Installed {label}: {dst}")
    return changed


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: apply_vikingyfy_qualcommax_fixes.py <MAOWRT_ROOT>", file=sys.stderr)
        return 1

    maowrt_root = Path(sys.argv[1]).resolve()
    patch_dir = maowrt_root / "patches" / "vikingyfy-qualcommax"

    # --- 1) ath11k NSS peer authorization patch -------------------------------
    src_patch = patch_dir / "999-935-ath11k-nss-authorize-peer-on-sta-state.patch"
    if not src_patch.is_file():
        print(f"[FATAL] Missing patch file: {src_patch}", file=sys.stderr)
        return 1

    dst_dir = Path("package/kernel/mac80211/patches/nss/ath11k")
    if not dst_dir.is_dir():
        print(f"[FATAL] Expected mac80211 NSS patch directory not found: {dst_dir}", file=sys.stderr)
        return 1

    changed = sync_file(src_patch, dst_dir / src_patch.name, "ath11k NSS authorize patch")

    # Also check if an existing mac80211 build_dir lacks the patched string
    needs_mac80211_rebuild = changed
    for mac_c in Path("build_dir").glob("target-*/linux-*/mac80211-*/backports-*/drivers/net/wireless/ath/ath11k/mac.c"):
        txt = mac_c.read_text(encoding="utf-8", errors="replace")
        if "Unable to authorize NSS peer" not in txt:
            needs_mac80211_rebuild = True

    if needs_mac80211_rebuild:
        for mac_build in Path("build_dir").glob("target-*/linux-*/mac80211-*"):
            if mac_build.is_dir():
                print(f"[PATCH] Removing stale mac80211 build dir to force clean patch apply: {mac_build}")
                shutil.rmtree(mac_build)

    # --- 2) SONiC fullcone inbound tuple direction fix (20261116-r1) ----------
    hack_dst = Path("target/linux/generic/hack-6.18/984-add-sonic-fullcone-support.patch")
    if not hack_dst.parent.is_dir():
        print(f"[FATAL] Expected kernel hack dir not found: {hack_dst.parent}", file=sys.stderr)
        return 1
    fc_hack_src = patch_dir / "984-add-sonic-fullcone-support.patch"
    if not fc_hack_src.is_file():
        print(f"[FATAL] Missing fullcone kernel patch: {fc_hack_src}", file=sys.stderr)
        return 1
    fc_changed = sync_file(fc_hack_src, hack_dst, "SONiC fullcone 984 kernel patch")

    mk_dst = Path("package/network/utils/fullconenat-sonic/Makefile")
    if not mk_dst.parent.is_dir():
        print(f"[FATAL] Expected fullconenat-sonic package dir not found: {mk_dst.parent}", file=sys.stderr)
        return 1
    fc_mk_src = patch_dir / "fullconenat-sonic.Makefile"
    if not fc_mk_src.is_file():
        print(f"[FATAL] Missing fullconenat-sonic Makefile: {fc_mk_src}", file=sys.stderr)
        return 1
    fc_changed = sync_file(fc_mk_src, mk_dst, "fullconenat-sonic 20261116 Makefile") or fc_changed

    if fc_changed:
        # Kernel must re-prepare with the updated hack patch; drop stale linux build dirs.
        for linux_build in Path("build_dir").glob("target-*/linux-*"):
            if linux_build.is_dir() and linux_build.name != "linux-headers":
                print(f"[PATCH] Removing stale kernel build dir to force clean hack apply: {linux_build}")
                shutil.rmtree(linux_build)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
