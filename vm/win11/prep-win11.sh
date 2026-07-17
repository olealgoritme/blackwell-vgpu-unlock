#!/usr/bin/env bash
# prep-win11.sh  -  create + define the Windows 11 vGPU VM (does NOT start it,
# does NOT touch the running Linux VM or the VF).
#
# BEFORE running: place the Windows 11 ISO here as Win11.iso (see notes below),
# and let virtio-win.iso finish downloading. Then:
#   ./prep-win11.sh            # create disk + tpm nvram + define domain
# To actually run it LATER (after you stop the Linux VM to free the VF):
#   sudo virsh start win11-vgpu   &&   remote-viewer spice://localhost:5931
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DISK="$HERE/win11-disk.qcow2"
ISO="$HERE/Win11.iso"
VIRTIO="$HERE/virtio-win.iso"

echo "== checks =="
[ -e "$ISO" ]    || { echo "MISSING $ISO"; echo "  Get the Windows 11 ISO (see notes at bottom) and save it as: $ISO"; MISS=1; }
[ -e "$VIRTIO" ] || { echo "MISSING $VIRTIO (virtio-win download not finished?)"; MISS=1; }
[ "${MISS:-0}" = 1 ] && { echo "resolve the above, then re-run."; exit 1; }

echo "== create 64G system disk =="
[ -e "$DISK" ] || qemu-img create -f qcow2 "$DISK" 64G

echo "== prep OVMF nvram (UEFI vars) =="
sudo install -d /var/lib/libvirt/qemu/nvram
sudo test -e /var/lib/libvirt/qemu/nvram/win11-vgpu_VARS.fd || \
  sudo cp /usr/share/OVMF/OVMF_VARS_4M.fd /var/lib/libvirt/qemu/nvram/win11-vgpu_VARS.fd

echo "== let libvirt-qemu read the assets =="
sudo setfacl -m u:libvirt-qemu:rx "$HERE" 2>/dev/null || true
sudo setfacl -R -m u:libvirt-qemu:rw "$DISK" "$ISO" "$VIRTIO" 2>/dev/null || sudo chmod o+r "$ISO" "$VIRTIO"

echo "== define the domain =="
sudo virsh define "$HERE/win11-vgpu.xml"

echo "Defined 'win11-vgpu'."
