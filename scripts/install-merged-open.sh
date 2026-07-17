#!/usr/bin/env bash
# install-merged-open.sh - install the merged (desktop+vGPU) OPEN driver for the
# RTX 5090 and wire up the runtime vGPU unlock hook.
# Run from a TTY (unloading nvidia freezes a graphical console).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
if [ -z "${MERGED:-}" ]; then
  MERGED="$(ls -d "$REPO"/work/patcher/NVIDIA-Linux-x86_64-*-merged-vgpu-kvm-patched 2>/dev/null | head -1)"
fi
HOOK="$REPO/hook/vgpu_unlock.so"
CONF="$REPO/config.toml"

[ "$(id -u)" = 0 ] || { echo "run as root: sudo $0"; exit 1; }
[ -n "${MERGED:-}" ] && [ -x "$MERGED/nvidia-installer" ] || { echo "MISSING merged driver (build it first: ./setup.sh --build-only). Looked for: $REPO/work/patcher/*-merged-vgpu-kvm-patched"; exit 1; }
[ -e "$HOOK" ] || { echo "MISSING hook (build it: make -C $REPO/hook): $HOOK"; exit 1; }
[ -e "$CONF" ] || { echo "MISSING config: $CONF"; exit 1; }
echo "using merged driver: $MERGED"

echo "== 1. free the GPU + unload nvidia =="
systemctl stop display-manager nvidia-persistenced 2>/dev/null || true
fuser -k /dev/nvidia* 2>/dev/null || true
sleep 1
for m in nvidia_vgpu_vfio nvidia_drm nvidia_modeset nvidia_uvm nvidia; do modprobe -r "$m" 2>/dev/null || true; done
lsmod | grep -q '^nvidia' && { echo "nvidia still loaded (something holds it: lsof /dev/nvidia*)"; exit 1; }

echo "== 2. install merged driver (OPEN module, DKMS) =="
( cd "$MERGED" && ./nvidia-installer --dkms --silent -M open )

echo "== 2b. install GSP firmware for the vgpu RM version =="
# RM looks for GSP firmware under the vgpu version path; the desktop installer only
# lays down its own, so copy the merged tree's blobs across or RmInitAdapter fails.
FW_VER="580.159.01"
FW_SRC="$MERGED/firmware"
if [ -d "$FW_SRC" ]; then
  install -d "/lib/firmware/nvidia/$FW_VER"
  for b in "$FW_SRC"/gsp_*.bin; do [ -e "$b" ] && install -Dm644 "$b" "/lib/firmware/nvidia/$FW_VER/$(basename "$b")"; done
  echo "  installed GSP firmware -> /lib/firmware/nvidia/$FW_VER/"
else
  echo "  WARNING: no firmware dir in merged tree ($FW_SRC)"
fi

echo "== 3. install runtime unlock hook + config =="
install -Dm644 "$CONF" /etc/vgpu_unlock/config.toml
install -Dm755 "$HOOK" /usr/lib/nvidia/vgpu_unlock.so
for svc in nvidia-vgpud nvidia-vgpu-mgr; do
  d="/etc/systemd/system/${svc}.service.d"; install -d "$d"
  printf '[Service]\nEnvironment=LD_PRELOAD=/usr/lib/nvidia/vgpu_unlock.so\n' >"$d/vgpu_unlock.conf"
done
systemctl daemon-reload

echo
echo "DONE. reboot (GRUB needs pci=realloc for the VF; add nvidia-drm.modeset=1 fbdev=1 only if you want a host desktop), then:"
echo "  nvidia-smi              # RTX 5090, driver 580.159.01"
echo "  sudo ./create-vgpu.sh   # enable SR-IOV VF + create the 8GB vGPU"
