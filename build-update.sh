#!/bin/bash
set -euo pipefail

WORKDIR=$(pwd)
OUTPUT_DIR="${WORKDIR}/rockdev"
REPO="${GITHUB_REPOSITORY:-dqsq2e2/rockchip-khadas-android14}"
BASE_URL="https://github.com/yifengyou/rockchip-khadas-android14/releases/download/android14_base_image"
RKDEV_URL="https://github.com/dqsq2e2/RKdev-boards/releases/download/seavo-cb-a01-a-emmc-2026-v12.30-r1/seavo-cb-a01-a-v1-emmc-12.30-r1.zip"

mkdir -p "${OUTPUT_DIR}"
WORK=$(mktemp -d /builder/dualmode.XXXXXXXX 2>/dev/null || mktemp -d /var/tmp/dualmode.XXXXXXXX)
LOOPS=()
cleanup() {
    for m in "${WORK}/mnt"/*; do
        if [ -d "$m" ] && mountpoint -q "$m"; then umount "$m" || true; fi
    done
    for lp in "${LOOPS[@]}"; do
        losetup -d "$lp" 2>/dev/null || true
    done
    rm -rf -- "${WORK}"
}
trap cleanup EXIT

mkdir -p "${WORK}/dl" "${WORK}/ramdisk" "${WORK}/mnt"

echo "=== 1. Gather CB-A01-A kernel, DTB, RKdev mainline U-Boot, and Khadas Android 14 base partitions ==="
if [ -f /builder/release/Image ] && [ -f /builder/release/rk3588-seavo-cb-a01-a.dtb ]; then
    cp -a /builder/release/Image "${WORK}/dl/Image"
    cp -a /builder/release/rk3588-seavo-cb-a01-a.dtb "${WORK}/dl/rk3588-seavo-cb-a01-a.dtb"
    cp -a /builder/release/boot.img "${WORK}/dl/boot.img"
else
    wget -q -c -O "${WORK}/dl/Image" "https://github.com/${REPO}/releases/download/seavo-cb-a01-a_kernel/Image"
    wget -q -c -O "${WORK}/dl/rk3588-seavo-cb-a01-a.dtb" "https://github.com/${REPO}/releases/download/seavo-cb-a01-a_kernel/rk3588-seavo-cb-a01-a.dtb"
    wget -q -c -O "${WORK}/dl/boot.img" "https://github.com/${REPO}/releases/download/seavo-cb-a01-a_kernel/boot.img"
fi

wget -q -c -O "${WORK}/dl/rkdev.zip" "${RKDEV_URL}"

for part in misc.img dtbo.img vbmeta.img recovery.img custom.img baseparameter.img super.img; do
    wget -q -c -O "${WORK}/dl/${part}" "${BASE_URL}/${part}"
done

echo "=== 2. Build static ARM64 userdata GPT auto-expander & patch Khadas ramdisk ==="
aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror -static -o "${WORK}/grow-userdata" "${WORKDIR}/update-template/grow-userdata.c"
aarch64-linux-gnu-strip "${WORK}/grow-userdata"

(cd "${WORK}/ramdisk" && gzip -dc "${WORKDIR}/kernel-6.1/ramdisk.img" | cpio -idmu --quiet)
test -x "${WORK}/ramdisk/init"
mv "${WORK}/ramdisk/init" "${WORK}/ramdisk/init.real"
install -m 0750 "${WORK}/grow-userdata" "${WORK}/ramdisk/init"

python3 - "${WORK}/ramdisk/fstab.rk30board" "${WORK}/ramdisk/system/etc/ramdisk/build.prop" <<'PY'
from pathlib import Path
import re, sys

p = Path(sys.argv[1])
s = p.read_text()
s = re.sub(r",inlinecrypt\b", "", s)
s = re.sub(r",fileencryption=[^,\s]+", "", s)
s = re.sub(r",keydirectory=[^,\s]+", "", s)
p.write_text(s)

rp = Path(sys.argv[2])
if rp.is_file():
    rs = rp.read_text()
    rs = re.sub(r"^ro\.product\.bootimage\.brand=.*$", "ro.product.bootimage.brand=SEAVO", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.manufacturer=.*$", "ro.product.bootimage.manufacturer=SEAVO", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.model=.*$", "ro.product.bootimage.model=CB-A01-A", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.device=.*$", "ro.product.bootimage.device=cb_a01_a", rs, flags=re.M)
    rs = re.sub(r"^ro\.product\.bootimage\.name=.*$", "ro.product.bootimage.name=cb_a01_a", rs, flags=re.M)
    for src_tok, dst_tok in (
        ("BDY-G98", "CB-A01-A"), ("BDY_G98", "CB_A01_A"),
        ("bdy-g98", "cb-a01-a"), ("bdy_g98", "cb_a01_a"),
        ("TVI2211R", "CB-A01-A"), ("tvi2211r", "cb_a01_a"),
        ("Khadas", "SEAVO"), ("khadas", "seavo"), ("kedge2", "cb_a01_a"),
    ):
        rs = rs.replace(src_tok, dst_tok)
    rp.write_text(rs)
    print("Updated ramdisk build.prop identity to SEAVO CB-A01-A")
PY

(cd "${WORK}/ramdisk" && find . | sort | cpio -o -H newc --quiet | gzip -n -9 > "${WORK}/ramdisk.img")
ls -lh "${WORK}/ramdisk.img"

echo "=== 3. Unsparse super.img & custom.img, patch branding, firmware, HWC, and Realtek BT HAL ==="
simg2img "${WORK}/dl/super.img" "${WORK}/super.raw"
if file "${WORK}/dl/custom.img" | grep -qi "Android sparse"; then
    simg2img "${WORK}/dl/custom.img" "${WORK}/custom.raw"
else
    cp -a "${WORK}/dl/custom.img" "${WORK}/custom.raw"
fi
if [ "$(blkid -o value -s TYPE "${WORK}/custom.raw" || true)" = "ext4" ]; then
    e2fsck -fy "${WORK}/custom.raw" || [ "$?" = 1 ]
fi

python3 - "${WORK}/super.raw" "${WORK}/lp.env" <<'PY'
import struct, sys
from pathlib import Path
with open(sys.argv[1], "rb") as f:
    f.seek(12288)
    m = f.read(65536)
    _, _, _, hdr_sz = struct.unpack_from("<IHHI", m, 0)
    p_off, p_cnt, p_esz = struct.unpack_from("<III", m, 80)
    e_off, e_cnt, e_esz = struct.unpack_from("<III", m, 92)
    extents = [struct.unpack_from("<QIQI", m, hdr_sz + e_off + i * e_esz) for i in range(e_cnt)]
    lines = []
    targets = ("system", "system_dlkm", "system_ext", "vendor", "vendor_dlkm", "odm", "odm_dlkm", "product")
    for i in range(p_cnt):
        pb = hdr_sz + p_off + i * p_esz
        name = m[pb:pb+36].split(b"\0", 1)[0].decode("ascii", "replace")
        _, first_ext, num_ext, _ = struct.unpack_from("<IIII", m, pb+36)
        if name in targets and num_ext == 1:
            sec_cnt, _, start_sec, _ = extents[first_ext]
            lines.append(f"LP_{name}_OFF={start_sec * 512}")
            lines.append(f"LP_{name}_SZ={sec_cnt * 512}")
    Path(sys.argv[2]).write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
PY
source "${WORK}/lp.env"

BUILD_YMD=$(date +%Y%m%d)

# Patch device identity across system/system_dlkm/system_ext/odm/odm_dlkm/product/vendor_dlkm (zero-block-growth in-place)
for lp_part in system system_dlkm system_ext odm odm_dlkm product vendor_dlkm; do
    off_var="LP_${lp_part}_OFF"
    sz_var="LP_${lp_part}_SZ"
    if [ -z "${!off_var:-}" ]; then continue; fi
    ploop=$(losetup --find --show --offset "${!off_var}" --sizelimit "${!sz_var}" "${WORK}/super.raw")
    LOOPS+=("$ploop")
    pfs=$(blkid -o value -s TYPE "$ploop" || true)
    if [ "$pfs" = "ext4" ]; then
        mkdir -p "${WORK}/mnt/${lp_part}"
        mount -o rw "$ploop" "${WORK}/mnt/${lp_part}"
        python3 - "${WORK}/mnt/${lp_part}" "${lp_part}" "${BUILD_YMD}" <<'PY'
import re, sys
from pathlib import Path

root = Path(sys.argv[1])
part = sys.argv[2]
ymd = sys.argv[3]

def write_no_grow(path: Path, new_text: str):
    old_bytes = path.read_bytes()
    max_bytes = ((len(old_bytes) + 4095) // 4096) * 4096
    data = new_text.encode()
    if len(data) > max_bytes:
        lines = new_text.splitlines(keepends=True)
        out = []
        excess = len(data) - max_bytes
        for ln in lines:
            if excess > 0 and ln.lstrip().startswith("#"):
                excess -= len(ln.encode())
                continue
            out.append(ln)
        data = "".join(out).encode()
        assert len(data) <= max_bytes, f"{path}: grew past block boundary {len(data)} > {max_bytes}"
    with path.open("r+b") as f:
        f.write(data)
        f.truncate(len(data))

for rel in ("build.prop", "etc/build.prop", "system/build.prop"):
    bp = root / rel
    if not bp.is_file():
        continue
    s = bp.read_text()
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.brand)=.*$", r"\1=SEAVO", s, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.manufacturer)=.*$", r"\1=SEAVO", s2, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.model)=.*$", r"\1=CB-A01-A", s2, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.device)=.*$", r"\1=cb_a01_a", s2, flags=re.M)
    s2 = re.sub(r"^(ro\.product\.[a-z_]+\.name)=.*$", r"\1=cb_a01_a", s2, flags=re.M)
    s2 = re.sub(r"^(ro\.build\.product)=.*$", r"\1=cb_a01_a", s2, flags=re.M)
    s2 = re.sub(r"^(ro\.build\.display\.id)=.*$", rf"\1=CB-A01-A-android-14-v{ymd}", s2, flags=re.M)
    for src_tok, dst_tok in (
        ("BDY-G98", "CB-A01-A"), ("BDY_G98", "CB_A01_A"),
        ("bdy-g98", "cb-a01-a"), ("bdy_g98", "cb_a01_a"),
        ("TVI2211R", "CB-A01-A"), ("tvi2211r", "cb_a01_a"),
        ("Khadas", "SEAVO"), ("khadas", "seavo"), ("kedge2", "cb_a01_a"),
    ):
        s2 = s2.replace(src_tok, dst_tok)
    if s2 != s:
        write_no_grow(bp, s2)
        print(f"Patched {part}/{rel} in-place ({len(s)} -> {len(bp.read_bytes())} B)")
PY
        if [ "$lp_part" = "vendor_dlkm" ] && [ -f "${WORK}/mnt/${lp_part}/lib/modules/modules.load" ]; then
            : > "${WORK}/mnt/${lp_part}/lib/modules/modules.load"
        fi
        sync
        umount "${WORK}/mnt/${lp_part}"
        e2fsck -fy "$ploop" || [ "$?" = 1 ]
    fi
    losetup -d "$ploop"
    LOOPS=()
done

if [ -n "${LP_vendor_OFF:-}" ]; then
    vloop=$(losetup --find --show --offset "${LP_vendor_OFF}" --sizelimit "${LP_vendor_SZ}" "${WORK}/super.raw")
    LOOPS+=("$vloop")
    vfs=$(blkid -o value -s TYPE "$vloop" || true)
    echo "Khadas vendor filesystem: ${vfs}"
    if [ "$vfs" = "ext4" ]; then
        mkdir -p "${WORK}/mnt/vendor"
        mount -o rw "$vloop" "${WORK}/mnt/vendor"
        df -h "${WORK}/mnt/vendor"
        ls -la "${WORK}/mnt/vendor/lib/libbt-vendor"* "${WORK}/mnt/vendor/lib64/libbt-vendor"* "${WORK}/mnt/vendor/bin/hw/"*bluetooth* 2>/dev/null || true

        # Free unused Broadcom/Cypress PCIe Wi-Fi firmware blobs so Realtek firmware & BT HAL fit cleanly
        python3 - "${WORK}/mnt/vendor" <<'PY'
import os, sys
from pathlib import Path

vendor = Path(sys.argv[1])
def free_bytes(path: Path) -> int:
    st = os.statvfs(path)
    return st.f_bavail * st.f_frsize

fw_dir = vendor / "etc/firmware"
if fw_dir.is_dir() and free_bytes(vendor) < 1024 * 1024:
    for pattern in ("fw_bcm43752*", "fw_bcm4359*", "fw_bcm4356*", "fw_bcm43456*", "fw_bcm43455*", "fw_bcm43438*", "fw_cyw*", "rtl8852*"):
        for cand in sorted(fw_dir.glob(pattern)):
            if cand.is_file():
                sz = cand.stat().st_size
                cand.unlink()
                print(f"Freed unused firmware {cand.name} ({sz} B)")
                if free_bytes(vendor) >= 1024 * 1024:
                    break
        if free_bytes(vendor) >= 1024 * 1024:
            break
print(f"Vendor free space: {free_bytes(vendor) // 1024} KiB")
PY

        # Build & install libbt-vendor-realtek.so if android14_base_image omitted it
        NEED_RTK_BT_LIB=0
        if [ -f "${WORK}/mnt/vendor/lib/libbt-vendor.so" ] && [ ! -f "${WORK}/mnt/vendor/lib/libbt-vendor-realtek.so" ]; then
            NEED_RTK_BT_LIB=1
        fi
        if [ -f "${WORK}/mnt/vendor/lib64/libbt-vendor.so" ] && [ ! -f "${WORK}/mnt/vendor/lib64/libbt-vendor-realtek.so" ]; then
            NEED_RTK_BT_LIB=1
        fi
        if [ "${NEED_RTK_BT_LIB}" = "1" ]; then
            echo "libbt-vendor-realtek.so missing from base vendor; building from khadas/android_hardware_realtek via Android NDK"
            NDK_ROOT="${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_HOME:-}}"
            if [ -z "${NDK_ROOT}" ] || [ ! -d "${NDK_ROOT}" ]; then
                NDK_ROOT=$(ls -d /usr/local/lib/android/sdk/ndk/* 2>/dev/null | sort -V | tail -n1 || true)
            fi
            if [ -n "${NDK_ROOT}" ] && [ -d "${NDK_ROOT}" ]; then
                TOOLCHAIN="${NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64/bin"
                RTK_BUILD="${WORK}/rtk_bt_build"
                mkdir -p "${RTK_BUILD}/shim/cutils" "${RTK_BUILD}/shim/utils" "${RTK_BUILD}/shim/hardware"
                git clone --depth 1 -b khadas-edge2-android14 https://github.com/khadas/android_hardware_realtek.git "${RTK_BUILD}/hw_realtek"
                curl -fsSL "https://raw.githubusercontent.com/khadas/android_hardware_interfaces/khadas-edge2-android14/bluetooth/1.0/default/bt_vendor_lib.h" -o "${RTK_BUILD}/shim/bt_vendor_lib.h"

                cat > "${RTK_BUILD}/shim/cutils/properties.h" <<'H'
#ifndef _SHIM_CUTILS_PROPERTIES_H
#define _SHIM_CUTILS_PROPERTIES_H
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/system_properties.h>
#define PROPERTY_VALUE_MAX PROP_VALUE_MAX
#define PROPERTY_KEY_MAX   PROP_NAME_MAX
static inline int property_get(const char *key, char *value, const char *default_value) {
    int len = __system_property_get(key, value);
    if (len > 0) return len;
    if (default_value) {
        size_t n = strlen(default_value);
        if (n >= PROPERTY_VALUE_MAX) n = PROPERTY_VALUE_MAX - 1;
        memcpy(value, default_value, n);
        value[n] = '\0';
        return (int)n;
    }
    value[0] = '\0';
    return 0;
}
static inline int32_t property_get_int32(const char *key, int32_t default_value) {
    char value[PROPERTY_VALUE_MAX] = {0};
    if (__system_property_get(key, value) <= 0) return default_value;
    char *end = NULL;
    long v = strtol(value, &end, 0);
    if (end == value || *end != '\0' || v < INT32_MIN || v > INT32_MAX) return default_value;
    return (int32_t)v;
}
static inline int property_set(const char *key, const char *value) {
    (void)key; (void)value;
    return 0;
}
#endif
H
                cat > "${RTK_BUILD}/shim/utils/Log.h" <<'H'
#ifndef _SHIM_UTILS_LOG_H
#define _SHIM_UTILS_LOG_H
#include <android/log.h>
#include <stdarg.h>
#include <stdint.h>
#include <sys/time.h>
#ifndef LOG_TAG
#define LOG_TAG "bt_vendor_rtk"
#endif
#define ALOGV(...) __android_log_print(ANDROID_LOG_VERBOSE, LOG_TAG, __VA_ARGS__)
#define ALOGD(...) __android_log_print(ANDROID_LOG_DEBUG,   LOG_TAG, __VA_ARGS__)
#define ALOGI(...) __android_log_print(ANDROID_LOG_INFO,    LOG_TAG, __VA_ARGS__)
#define ALOGW(...) __android_log_print(ANDROID_LOG_WARN,    LOG_TAG, __VA_ARGS__)
#define ALOGE(...) __android_log_print(ANDROID_LOG_ERROR,   LOG_TAG, __VA_ARGS__)
#endif
H
                cat > "${RTK_BUILD}/shim/cutils/log.h" <<'H'
#ifndef _SHIM_CUTILS_LOG_H
#define _SHIM_CUTILS_LOG_H
#include <utils/Log.h>
#endif
H
                cat > "${RTK_BUILD}/shim/cutils/sockets.h" <<'H'
#ifndef _SHIM_CUTILS_SOCKETS_H
#define _SHIM_CUTILS_SOCKETS_H
#include <errno.h>
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#define ANDROID_SOCKET_NAMESPACE_ABSTRACT   0
#define ANDROID_SOCKET_NAMESPACE_RESERVED   1
#define ANDROID_SOCKET_NAMESPACE_FILESYSTEM 2
static inline int socket_local_server_bind(int s, const char *name, int namespaceId) {
    struct sockaddr_un addr;
    socklen_t alen;
    size_t namelen;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_LOCAL;
    if (!name) { errno = EINVAL; return -1; }
    namelen = strlen(name);
    if (namespaceId == ANDROID_SOCKET_NAMESPACE_ABSTRACT) {
        if (namelen + 1 > sizeof(addr.sun_path)) { errno = ENAMETOOLONG; return -1; }
        addr.sun_path[0] = '\0';
        memcpy(addr.sun_path + 1, name, namelen);
        alen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + namelen);
    } else {
        const char *prefix = (namespaceId == ANDROID_SOCKET_NAMESPACE_RESERVED) ? "/dev/socket/" : "";
        size_t plen = strlen(prefix);
        if (plen + namelen + 1 > sizeof(addr.sun_path)) { errno = ENAMETOOLONG; return -1; }
        memcpy(addr.sun_path, prefix, plen);
        memcpy(addr.sun_path + plen, name, namelen + 1);
        unlink(addr.sun_path);
        alen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + plen + namelen + 1);
    }
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    return bind(s, (struct sockaddr *)&addr, alen);
}
#endif
H
                RTK_DIR="${RTK_BUILD}/hw_realtek/rtkbt/code/libbt-vendor"
                python3 - "${RTK_DIR}" <<'PY'
from pathlib import Path
import sys
rtk_dir = Path(sys.argv[1])
hdr = rtk_dir / "include/bt_vendor_rtk.h"
hs = hdr.read_text()
for old_def, new_def in (
    ("#define DOWN_FW_CFG             _IOW('E', 176, int)", "#define DOWN_FW_CFG             _IOW('H', 201, int)"),
    ("#define SET_ISO_CFG             _IOW('E', 177, int)", "#define SET_ISO_CFG             _IOW('H', 202, int)"),
    ("#define RESET_CONTROLLER        _IOW('E', 178, int)", "#define RESET_CONTROLLER        _IOW('H', 204, int)"),
    ("#define DWFW_CMPLT              _IOW('E', 179, int)", "#define DWFW_CMPLT              _IOW('H', 205, int)"),
    ("#define GET_USB_INFO            _IOR('E', 180, int)", "#define GET_USB_INFO            _IOW('H', 203, int)"),
):
    assert old_def in hs, f"missing {old_def}"
    hs = hs.replace(old_def, new_def, 1)
hdr.write_text(hs)

src = rtk_dir / "src/bt_vendor_rtk.c"
cs = src.read_text()
old_call = "                retval = userial_vendor_usb_ioctl(GET_USB_INFO, &usb_info);"
new_call = "                retval = userial_vendor_usb_ioctl(GET_USB_INFO, &usb_info);\n                if (retval > 0 && usb_info == 0) { usb_info = retval; }"
assert old_call in cs, "missing GET_USB_INFO call"
cs = cs.replace(old_call, new_call, 1)
src.write_text(cs)
print("Aligned libbt-vendor-realtek USB ioctls with kernel rtk_btusb ('H' 201..205 + GET_USB_INFO retval)")
PY
                RTK_SRCS=(
                    "${RTK_DIR}/src/rtk_socket.c"
                    "${RTK_DIR}/src/bt_vendor_rtk.c"
                    "${RTK_DIR}/src/hardware.c"
                    "${RTK_DIR}/src/userial_vendor.c"
                    "${RTK_DIR}/src/upio.c"
                    "${RTK_DIR}/src/bt_list.c"
                    "${RTK_DIR}/src/bt_skbuff.c"
                    "${RTK_DIR}/src/hci_h5.c"
                    "${RTK_DIR}/src/rtk_parse.c"
                    "${RTK_DIR}/src/rtk_btservice.c"
                    "${RTK_DIR}/src/hardware_uart.c"
                    "${RTK_DIR}/src/hardware_usb.c"
                    "${RTK_DIR}/src/rtk_heartbeat.c"
                    "${RTK_DIR}/src/rtk_poll.c"
                    "${RTK_DIR}/src/hci_h5_snoop.c"
                    "${RTK_DIR}/src/rtk_btsnoop_net.c"
                    "${RTK_DIR}/codec/plc/sbcplc.c"
                    "${RTK_DIR}/codec/sbc/sbc.c"
                    "${RTK_DIR}/codec/sbc/sbc_primitives.c"
                    "${RTK_DIR}/codec/sbc/sbc_primitives_neon.c"
                    "${RTK_DIR}/codec/sbc/sbc_primitives_armv6.c"
                )
                RTK_INCS=(
                    "-I${RTK_BUILD}/shim"
                    "-I${RTK_DIR}/include"
                    "-I${RTK_DIR}/codec/sbc"
                    "-I${RTK_DIR}/codec/plc"
                )
                RTK_CFLAGS=(-O2 -fPIC -shared -Wno-everything -D_GNU_SOURCE -DANDROID -DHAS_NO_BDROID_BUILDCFG -Wl,--no-undefined -Wl,-soname,libbt-vendor-realtek.so)

                build_and_install_bt_lib() {
                    local abi_dir=$1 cc=$2
                    shift 2
                    local ref="${WORK}/mnt/vendor/${abi_dir}/libbt-vendor.so"
                    local dst="${WORK}/mnt/vendor/${abi_dir}/libbt-vendor-realtek.so"
                    if [ ! -f "$ref" ] || [ -f "$dst" ]; then return 0; fi
                    "$cc" "$@" "${RTK_CFLAGS[@]}" "${RTK_INCS[@]}" "${RTK_SRCS[@]}" -llog -lm -o "${RTK_BUILD}/libbt-vendor-realtek-${abi_dir}.so"
                    "${TOOLCHAIN}/llvm-strip" --strip-unneeded "${RTK_BUILD}/libbt-vendor-realtek-${abi_dir}.so"
                    install -m 0644 "${RTK_BUILD}/libbt-vendor-realtek-${abi_dir}.so" "$dst"
                    # Copy SELinux file context from libbt-vendor.so
                    local ctx
                    ctx=$(getfattr --only-values -n security.selinux "$ref" 2>/dev/null | tr -d "\0" || true)
                    if [ -n "$ctx" ]; then
                        setfattr -n security.selinux -v "$ctx" "$dst" || true
                    fi
                    echo "Installed built ${abi_dir}/libbt-vendor-realtek.so ($(stat -c%s "$dst") B)"
                    readelf -d "$dst" | grep NEEDED || true
                    readelf -Ws "$dst" | grep BLUETOOTH_VENDOR_LIB_INTERFACE
                }

                build_and_install_bt_lib lib64 "${TOOLCHAIN}/aarch64-linux-android34-clang"
                build_and_install_bt_lib lib   "${TOOLCHAIN}/armv7a-linux-androideabi34-clang" -marm
            else
                echo "WARNING: Android NDK not found; skipping libbt-vendor-realtek.so build"
            fi
        fi

        python3 - "${WORK}/mnt/vendor" "${WORKDIR}/update-template/firmware" "${BUILD_YMD}" <<'PY'
import os, re, subprocess, sys
from pathlib import Path

vendor = Path(sys.argv[1])
fw_src = Path(sys.argv[2])
ymd = sys.argv[3]

def write_inplace(path: Path, data: bytes):
    with path.open("r+b") as f:
        f.write(data)
        f.truncate(len(data))

def copy_selinux_from(ref: Path, dst: Path):
    try:
        ctx = subprocess.check_output(
            ["getfattr", "--only-values", "-n", "security.selinux", str(ref)],
            stderr=subprocess.DEVNULL,
        )
        if ctx:
            subprocess.run(
                ["setfattr", "-n", "security.selinux", "-v", ctx.decode("utf-8", "ignore").rstrip("\x00"), str(dst)],
                check=False,
            )
    except Exception:
        pass

def install_file(src: Path, dst: Path, ref_ctx: Path = None):
    data = src.read_bytes()
    if dst.is_file():
        write_inplace(dst, data)
    else:
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(data)
        os.chmod(dst, 0o644)
        if ref_ctx and ref_ctx.is_file():
            copy_selinux_from(ref_ctx, dst)
    print(f"Installed {dst.relative_to(vendor)} ({len(data)} B)")

fw_ref = next((p for p in (vendor / "etc/firmware").glob("*") if p.is_file()), None)
install_file(fw_src / "rtl8821c_fw", vendor / "etc/firmware/rtl8821c_fw", fw_ref)
install_file(fw_src / "rtl8821c_config", vendor / "etc/firmware/rtl8821c_config", fw_ref)
install_file(fw_src / "rtl8168h-2.fw", vendor / "etc/firmware/rtl_nic/rtl8168h-2.fw", fw_ref)

# Patch librkwifi-ctrl.so USB VID:PID table in-place so RTL8821CU (0bda:c820) is recognized natively
for abi in ("lib", "lib64"):
    ctrl_so = vendor / abi / "librkwifi-ctrl.so"
    if ctrl_so.is_file():
        raw = ctrl_so.read_bytes()
        if b"0bda:c82c" in raw and b"RTL8822CU" in raw:
            patched = raw.replace(b"0bda:c82c", b"0bda:c820").replace(b"RTL8822CU", b"RTL8821CU")
            assert len(patched) == len(raw)
            write_inplace(ctrl_so, patched)
            print(f"Patched {abi}/librkwifi-ctrl.so in-place for RTL8821CU (0bda:c820)")

bt_ref = vendor / "etc/bluetooth/bt_vendor.conf"
install_file(fw_src / "rtkbt.conf", vendor / "etc/bluetooth/rtkbt.conf", bt_ref)

mount_rc = vendor / "etc/init/hw/init.mount_all.rc"
if mount_rc.is_file():
    s = mount_rc.read_text()
    s2 = re.sub(r"^([ \t]*exec_start wait_for_optee)", r"#\1", s, flags=re.M)
    s2 = re.sub(r"^([ \t]*start tee-supplicant)", r"#\1", s2, flags=re.M)
    if s2 != s:
        write_inplace(mount_rc, s2.encode())
        print("Commented out wait_for_optee and tee-supplicant in init.mount_all.rc")

tee_rc = vendor / "etc/init/init.tee-supplicant.rc"
if tee_rc.is_file():
    s = tee_rc.read_text()
    s2 = re.sub(r"^([ \t]*start tee-supplicant)", r"#\1", s, flags=re.M)
    if "disabled" not in s2:
        s2 = re.sub(r"^(service tee-supplicant .*)$", r"\1\n    disabled", s2, flags=re.M)
    if s2 != s:
        write_inplace(tee_rc, s2.encode())
        print("Disabled tee-supplicant respawn in init.tee-supplicant.rc")

fstab = vendor / "etc/fstab.rk30board"
if fstab.is_file():
    s = fstab.read_text()
    s2 = re.sub(r",inlinecrypt\b", "", s)
    s2 = re.sub(r",fileencryption=[^,\s]+", "", s2)
    s2 = re.sub(r",keydirectory=[^,\s]+", "", s2)
    if s2 != s:
        write_inplace(fstab, s2.encode())
        print("Removed FBE/inlinecrypt flags from vendor fstab.rk30board")

bprop = vendor / "build.prop"
if bprop.is_file():
    s = bprop.read_text()
    for key, val in [
        ("ro.product.vendor.brand", "SEAVO"),
        ("ro.product.vendor.manufacturer", "SEAVO"),
        ("ro.product.vendor.model", "CB-A01-A"),
        ("ro.product.vendor.device", "cb_a01_a"),
        ("ro.product.vendor.name", "cb_a01_a"),
        ("ro.build.display.id", f"CB-A01-A-android-14-v{ymd}"),
        ("vendor.hwc.device.primary", "HDMI-A,DSI,eDP"),
        ("vendor.hwc.device.extend", "DSI,eDP,HDMI-A"),
    ]:
        if re.search(rf"^{re.escape(key)}=", s, flags=re.M):
            s = re.sub(rf"^{re.escape(key)}=.*$", f"{key}={val}", s, flags=re.M)
        else:
            if "# end of file" in s:
                s = s.replace("# end of file", f"{key}={val}\n# end of file", 1)
            else:
                s = s.rstrip("\n") + f"\n{key}={val}\n"
    for src_tok, dst_tok in (
        ("BDY-G98", "CB-A01-A"), ("BDY_G98", "CB_A01_A"),
        ("bdy-g98", "cb-a01-a"), ("bdy_g98", "cb_a01_a"),
        ("TVI2211R", "CB-A01-A"), ("tvi2211r", "cb_a01_a"),
        ("Khadas", "SEAVO"), ("khadas", "seavo"), ("kedge2", "cb_a01_a"),
    ):
        s = s.replace(src_tok, dst_tok)
    write_inplace(bprop, s.encode())
    print("Updated vendor build.prop identity (SEAVO CB-A01-A) and HWC display priority")
    for ln in s.splitlines():
        if re.match(r"^(ro\.product\.vendor\.|ro\.build\.display\.id=|vendor\.hwc\.)", ln):
            print("  vendor:", ln)
PY
        sync
        umount "${WORK}/mnt/vendor"
        e2fsck -fy "$vloop" || [ "$?" = 1 ]
    fi
    losetup -d "$vloop"
    LOOPS=()
fi

echo "=== 4. Create dual-mode GPT layout (no RKdev recovery partition) ==="
SUPER_MIB=$(( ($(stat -c '%s' "${WORK}/super.raw") + 1048575) / 1048576 ))
CUSTOM_MIB=$(( ($(stat -c '%s' "${WORK}/custom.raw") + 1048575) / 1048576 ))
if [ "$CUSTOM_MIB" -lt 100 ]; then CUSTOM_MIB=100; fi

OUT_IMG="${OUTPUT_DIR}/CB-A01-A-Khadas-Android14.img"
DRAFT="${OUT_IMG}.building"
rm -f "${DRAFT}" "${OUT_IMG}"

python3 - "${DRAFT}" "${WORK}/part_map.env" "${SUPER_MIB}" "${CUSTOM_MIB}" <<'PY'
import subprocess, sys
from pathlib import Path

draft, map_out = map(Path, sys.argv[1:3])
super_mib, custom_mib = int(sys.argv[3]), int(sys.argv[4])

parts = [
    ("android_boot",   64),
    ("security",        4),
    ("uboot",           4),
    ("trust",           4),
    ("misc",            4),
    ("dtbo",            4),
    ("vbmeta",          1),
    ("boot",           64),
    ("recovery",       96),
    ("custom",  custom_mib),
    ("backup",          4),
    ("cache",         128),
    ("metadata",       64),
    ("frp",             1),
    ("baseparameter",   1),
    ("super",    super_mib),
    ("userdata",       64),
]
cur = 65536  # 32 MiB
layout = []
for idx, (name, mib) in enumerate(parts, 1):
    sectors = mib * 2048
    start = cur
    end = cur + sectors - 1
    layout.append((idx, name, start, end, sectors))
    cur = end + 1

total_sectors = cur + 2048
subprocess.run(["truncate", "-s", str(total_sectors * 512), str(draft)], check=True)
cmd = ["sgdisk", "-o"]
for idx, name, start, end, _ in layout:
    cmd += ["-n", f"{idx}:{start}:{end}", "-t", f"{idx}:8300", "-c", f"{idx}:{name}"]
cmd.append(str(draft))
subprocess.run(cmd, check=True)

lines = []
for idx, name, start, end, sectors in layout:
    lines.append(f"PART_{name}_START={start}")
    lines.append(f"PART_{name}_SECTORS={sectors}")
map_out.write_text("\n".join(lines) + "\n")
print(f"Created GPT layout: {len(layout)} partitions, total {total_sectors*512/1048576:.1f} MiB")
PY
source "${WORK}/part_map.env"

echo "=== 5. Embed SEAVO CB-A01-A RKdev mainline U-Boot [0x8000, 16 MiB) + redundant env ==="
python3 - "${WORK}/dl/rkdev.zip" "${DRAFT}" <<'PY'
import hashlib, json, struct, sys, zipfile, zlib
from pathlib import Path

zip_path, img_path = map(Path, sys.argv[1:3])
with zipfile.ZipFile(zip_path) as zf:
    json_names = [n for n in zf.namelist() if n.endswith(".json")]
    img_names = [n for n in zf.namelist() if n.endswith(".img")]
    assert len(json_names) == 1 and len(img_names) == 1
    manifest = json.loads(zf.read(json_names[0]))
    assert manifest["layout"]["board_id"] == "seavo-cb-a01-a", manifest["layout"]
    extent = next(e for e in manifest["extents"] if e.get("kind", e.get("name")) == "loader")
    loader_start = int(extent["offset"])
    loader_len = int(extent["length"])
    with zf.open(img_names[0]) as src:
        src.seek(loader_start)
        loader = src.read(loader_len)
    assert hashlib.sha256(loader).hexdigest() == extent["sha256"], "loader sha256 mismatch"
    env_cfg = manifest["layout"]["environment"]
    env_size = int(env_cfg["size"])
    env_offsets = [int(o) for o in env_cfg["offsets"]]

env_lines = [
    "boot_order=usb sd nvme emmc",
    "boot_targets=usb sd nvme emmc",
    "rkdev_version=1",
]
payload = ("\0".join(env_lines) + "\0\0").encode("ascii")
body = payload + b"\0" * (env_size - 5 - len(payload))
crc = zlib.crc32(body) & 0xFFFFFFFF
bank = struct.pack("<I", crc) + b"\x01" + body
assert len(bank) == env_size

with img_path.open("r+b") as target:
    target.seek(loader_start)
    target.write(loader)
    for off in env_offsets:
        target.seek(off)
        target.write(bank)
    target.flush()
print(f"Embedded verified SEAVO CB-A01-A RKdev {manifest['sources']['version']} mainline U-Boot {extent['sha256']}")
PY

echo "=== 6. Populate android_boot (p1) with Image, ramdisk.img, DTB, extlinux.conf, boot.scr ==="
CMDLINE="console=ttyFIQ0 earlycon=uart8250,mmio32,0xfeb50000 firmware_class.path=/vendor/etc/firmware init=/init rootwait ro loop.max_part=7 printk.devkmsg=on kvm-arm.mode=none androidboot.console=ttyFIQ0 androidboot.wificountrycode=CN androidboot.hardware=rk30board androidboot.boot_devices=fe2e0000.mmc androidboot.selinux=permissive androidboot.verifiedbootstate=orange androidboot.storagemedia=emmc androidboot.mode=normal androidboot.serialno=CBA01A0001"
boot_partuuid=$(sgdisk -i 1 "${DRAFT}" | awk '/Partition unique GUID:/ {print tolower($4)}')

ab_loop=$(losetup --find --show --offset $((PART_android_boot_START*512)) --sizelimit $((PART_android_boot_SECTORS*512)) "${DRAFT}")
LOOPS+=("$ab_loop")
mkfs.ext4 -q -F -L CBA01A_ABOOT "$ab_loop"
mkdir -p "${WORK}/mnt/aboot"
mount "$ab_loop" "${WORK}/mnt/aboot"

install -m 0644 "${WORK}/dl/Image" "${WORK}/mnt/aboot/Image"
install -m 0644 "${WORK}/ramdisk.img" "${WORK}/mnt/aboot/ramdisk.img"
install -m 0644 "${WORK}/dl/rk3588-seavo-cb-a01-a.dtb" "${WORK}/mnt/aboot/rk3588-seavo-cb-a01-a.dtb"

mkdir -p "${WORK}/mnt/aboot/extlinux"
cat > "${WORK}/mnt/aboot/extlinux/extlinux.conf" <<EOF
TIMEOUT 10
DEFAULT cb-a01-a-android14
LABEL cb-a01-a-android14
  MENU LABEL SEAVO CB-A01-A Android 14
  LINUX /Image
  INITRD /ramdisk.img
  FDT /rk3588-seavo-cb-a01-a.dtb
  APPEND ${CMDLINE}
EOF

cat > "${WORK}/mnt/aboot/boot.cmd" <<EOF
# SEAVO CB-A01-A dual-mode Android 14 boot script (direct LBA0 p1 or RKdev-mapped p2)
setenv aboot_part
part list \${devtype} \${devnum} cb_parts || exit 1
for p in \${cb_parts}; do
    if part uuid \${devtype} \${devnum}:\${p} cb_cand; then
        if test "\${cb_cand}" = "${boot_partuuid}"; then
            setenv aboot_part \${p}
        fi
    fi
done
if test -z "\${aboot_part}"; then
    echo "SEAVO CB-A01-A android_boot partition not found"
    exit 1
fi
setenv bootargs "${CMDLINE}"
load \${devtype} \${devnum}:\${aboot_part} \${kernel_addr_r} /Image || exit 1
load \${devtype} \${devnum}:\${aboot_part} \${ramdisk_addr_r} /ramdisk.img || exit 1
setenv initrd_sz \${filesize}
load \${devtype} \${devnum}:\${aboot_part} \${fdt_addr_r} /rk3588-seavo-cb-a01-a.dtb || exit 1
booti \${kernel_addr_r} \${ramdisk_addr_r}:\${initrd_sz} \${fdt_addr_r}
EOF
mkimage -C none -A arm -T script -d "${WORK}/mnt/aboot/boot.cmd" "${WORK}/mnt/aboot/boot.scr" >/dev/null
sync
umount "${WORK}/mnt/aboot"
e2fsck -fn "$ab_loop"
losetup -d "$ab_loop"
LOOPS=()

echo "=== 7. Write Android partition payloads ==="
write_raw() {
    local src=$1 start=$2 max_sec=$3
    local sz
    sz=$(stat -c '%s' "$src")
    test "$sz" -le "$((max_sec * 512))"
    dd if="$src" of="${DRAFT}" bs=4M oflag=seek_bytes seek="$((start * 512))" conv=notrunc status=none
}
write_raw "${WORK}/dl/misc.img"          "$PART_misc_START"          "$PART_misc_SECTORS"
write_raw "${WORK}/dl/dtbo.img"          "$PART_dtbo_START"          "$PART_dtbo_SECTORS"
write_raw "${WORK}/dl/vbmeta.img"        "$PART_vbmeta_START"        "$PART_vbmeta_SECTORS"
write_raw "${WORK}/dl/boot.img"          "$PART_boot_START"          "$PART_boot_SECTORS"
write_raw "${WORK}/dl/recovery.img"      "$PART_recovery_START"      "$PART_recovery_SECTORS"
write_raw "${WORK}/custom.raw"           "$PART_custom_START"        "$PART_custom_SECTORS"
write_raw "${WORK}/dl/baseparameter.img" "$PART_baseparameter_START" "$PART_baseparameter_SECTORS"
write_raw "${WORK}/super.raw"            "$PART_super_START"         "$PART_super_SECTORS"

cloop=$(losetup --find --show --offset $((PART_cache_START*512)) --sizelimit $((PART_cache_SECTORS*512)) "${DRAFT}")
LOOPS+=("$cloop")
mkfs.ext4 -q -F -L cache "$cloop"
losetup -d "$cloop"
LOOPS=()

sgdisk -v "${DRAFT}"
mv -f -- "${DRAFT}" "${OUT_IMG}"
ls -lh "${OUT_IMG}"
