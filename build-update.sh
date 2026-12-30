#!/bin/bash

set -xe
WORKDIR=$(pwd)
PACK_TOOL_DIR="${WORKDIR}/RKTools/linux/Linux_Pack_Firmware/"
OUTPUT_DIR="${WORKDIR}/rockdev/"
REPO="${GITHUB_REPOSITORY:-dqsq2e2/rockchip-khadas-android14}"
BASE_URL="https://github.com/yifengyou/rockchip-khadas-android14/releases/download/android14_base_image"

mkdir -p "${OUTPUT_DIR}"
chmod +x "${WORKDIR}/RKTools/linux/Linux_Pack_Firmware/rockdev/afptool"
chmod +x "${WORKDIR}/RKTools/linux/Linux_Pack_Firmware/rockdev/rkImageMaker"
chmod +x "${WORKDIR}/RKTools/linux/Linux_Pack_Firmware/rockdev/mkupdate.sh"
chmod +x "${WORKDIR}/RKTools/linux/Linux_Pack_Firmware/rockdev/gen-package-file.sh"

mkdir -p "${PACK_TOOL_DIR}/rockdev/Image/"
cd "${PACK_TOOL_DIR}/rockdev/Image/"

cp -a "${WORKDIR}/update-template/parameter.txt" .

if [ ! -f uboot.img ]; then
  if [ -f /builder/release/uboot.img ]; then
    cp -a /builder/release/uboot.img .
  else
    wget -q -c "https://github.com/${REPO}/releases/download/tvi2211r_uboot/uboot.img"
  fi
fi

if [ ! -f boot.img ]; then
  if [ -f /builder/release/boot.img ]; then
    cp -a /builder/release/boot.img .
  else
    wget -q -c "https://github.com/${REPO}/releases/download/tvi2211r_kernel/boot.img"
  fi
fi

for part in MiniLoaderAll.bin misc.img dtbo.img vbmeta.img recovery.img custom.img baseparameter.img super.img; do
  if [ ! -f "${part}" ]; then
    wget -q -c "${BASE_URL}/${part}"
  fi
done

ls -alh

echo "-----------------------------------------------------------------------"
echo "Make update.img"
cd "${PACK_TOOL_DIR}/rockdev" && ./mkupdate.sh rk3588 Image

mv "${PACK_TOOL_DIR}/rockdev/update.img" "${OUTPUT_DIR}"
ls -alh "${OUTPUT_DIR}"
