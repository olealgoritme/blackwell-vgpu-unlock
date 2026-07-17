#!/usr/bin/env bash
#
# boot-vgpu-vm.sh  -  EXAMPLE: boot a KVM/QEMU guest with the RTX 5090 vGPU attached.
#
# This is the key example: it shows EXACTLY how the SR-IOV vGPU is passed to a VM.
# The one line that matters is at the bottom:
#
#     -device vfio-pci,sysfsdev=/sys/bus/pci/devices/<VF>,display=off
#
# The VF stays bound to the 'nvidia' driver (NOT vfio-pci host=...; NOT the old
# mdev-UUID path). NVIDIA's vGPU stack exposes a mediated VFIO device under
# <VF>/vfio-dev/, and QEMU attaches it via sysfsdev=. nvidia-vgpu-mgr services the
# guest at runtime, so it must stay running the whole time the VM is up.
#
#  EDIT THESE for your system 
VF="${VF:-auto}"                         # vGPU VF PCI addr; "auto" = first VF of the 5090.
VM_DIR="${VM_DIR:-$HOME/vgpu-vm}"        # where your guest disk + cloud-init seed live
DISK="${DISK:-$VM_DIR/guest-disk.qcow2}" # the guest OS disk image
SEED="${SEED:-$VM_DIR/seed.iso}"         # cloud-init seed ISO (see examples/cloud-init/)
RAM="${RAM:-8192}"                       # guest RAM (MB)
VCPUS="${VCPUS:-4}"                      # guest vCPUs
SSH_PORT="${SSH_PORT:-2222}"             # host port forwarded to guest :22
# 
#
# HOST PREREQ (do this once per boot, or let scripts/create-vgpu.sh do it all):
#   sudo ./scripts/create-vgpu.sh 1525     # enables SR-IOV + creates the DC-8Q vGPU
#
# Log in to the guest over SSH once it boots (user/pass from your cloud-init):
#   ssh -p ${SSH_PORT} ubuntu@localhost 'nvidia-smi'
#
# Run with sudo (needs r/w on /dev/vfio/<group> and /dev/kvm).
set -euo pipefail

# Auto-detect the VF (first virtual function of the 5090) if not pinned.
if [ "$VF" = auto ]; then
  PF="$(lspci -Dn 2>/dev/null | awk 'tolower($0) ~ /10de:2b85|10de:2bb5/{print $1; exit}')"
  [ -n "$PF" ] || { echo "ERROR: no RTX 5090 found; set VF=<domain:bus:dev.fn>" >&2; exit 1; }
  if [ -e "/sys/bus/pci/devices/$PF/virtfn0" ]; then
    VF="$(basename "$(readlink -f "/sys/bus/pci/devices/$PF/virtfn0")")"
  else
    echo "ERROR: SR-IOV not enabled on $PF. Run: sudo ./scripts/create-vgpu.sh 1525" >&2; exit 1
  fi
fi

# --- sanity: vGPU must be created on the VF and the mediated node must exist ---
CVT=$(cat "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type" 2>/dev/null || echo 0)
if [ "$CVT" = 0 ] || [ -z "$CVT" ]; then
  echo "ERROR: no vGPU on $VF (current_vgpu_type=$CVT). Create one first:" >&2
  echo "  sudo ./scripts/create-vgpu.sh 1525" >&2
  exit 1
fi
[ -e "/sys/bus/pci/devices/$VF/vfio-dev/vfio0" ] || { echo "ERROR: mediated vfio-dev node missing on $VF" >&2; exit 1; }
systemctl is-active --quiet nvidia-vgpu-mgr || { echo "ERROR: nvidia-vgpu-mgr is not active" >&2; exit 1; }
[ -e "$DISK" ] || { echo "ERROR: guest disk not found: $DISK (set DISK=... or VM_DIR=...)" >&2; exit 1; }
echo "vGPU OK: $VF type=$CVT, mediated node present, vgpu-mgr active. Booting guest¦"

exec qemu-system-x86_64 \
  -name vgpu-guest \
  -machine q35,accel=kvm \
  -cpu host \
  -smp "$VCPUS" \
  -m "$RAM" \
  -nographic \
  -serial mon:stdio \
  -rtc base=utc \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp::"${SSH_PORT}"-:22 \
  -drive file="$DISK",if=virtio,format=qcow2 \
  ${SEED:+-drive file="$SEED",if=virtio,format=raw,readonly=on} \
  -device vfio-pci,sysfsdev=/sys/bus/pci/devices/"$VF",display=off \
  "$@"
