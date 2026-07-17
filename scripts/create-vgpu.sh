#!/usr/bin/env bash
# create-vgpu.sh - create a vGPU on the RTX 5090's SR-IOV VF. Idempotent.
#
#   sudo ./create-vgpu.sh          # create 8GB (DC-8Q, type 1525)
#   sudo ./create-vgpu.sh 1534     # another type id (DC-24Q=1534, etc)
#   sudo ./create-vgpu.sh destroy  # tear down
#
# PCI addresses below are for a 5090 at 0000:01:00.0 - override with PF=/VF= if
# yours differs (lspci -Dnn | grep -i nvidia). Enabling SR-IOV briefly drops the
# display to get the RM unbindLock.
set -euo pipefail

PF="${PF:-0000:01:00.0}"
VF="${VF:-0000:01:00.2}"
TYPE="${1:-1525}"

[ "$(id -u)" = 0 ] || { echo "run as root: sudo $0 $*"; exit 1; }

[ -e "/sys/bus/pci/devices/$PF" ] || { echo "ERROR: PF $PF not found. Set PF=<domain:bus:dev.fn> (lspci -Dnn | grep -i nvidia)."; exit 1; }
[ -e "/sys/bus/pci/devices/$PF/sriov_totalvfs" ] || { echo "ERROR: $PF has no SR-IOV (vGPU driver loaded? pci=realloc set?)."; exit 1; }
command -v /usr/lib/nvidia/sriov-manage >/dev/null || { echo "ERROR: /usr/lib/nvidia/sriov-manage missing (vGPU host driver not installed)."; exit 1; }

# Stop GPU clients that can hold the unbindLock during SR-IOV enable.
stop_gpu_clients() {
  fuser -k /dev/nvidia* 2>/dev/null || true
}

if [ "$TYPE" = "destroy" ]; then
  echo "destroying vGPU on $VF"
  echo 0 > "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type" 2>/dev/null || true
  /usr/lib/nvidia/sriov-manage -d "$PF" 2>/dev/null || true
  echo "done"
  exit 0
fi

echo "== 1. vgpu daemons =="
systemctl start nvidia-vgpud nvidia-vgpu-mgr 2>/dev/null || true
systemctl is-active nvidia-vgpu-mgr >/dev/null || { echo "nvidia-vgpu-mgr not active"; exit 1; }

echo "== 2. enable SR-IOV VF =="
if [ "$(cat /sys/bus/pci/devices/$PF/sriov_numvfs)" = 0 ]; then
  # sriov-manage must unbind the PF; it can't while the display stack or vgpu-mgr
  # holds the RM. Drop them, enable the VF, restore.
  RESTORE_DM=0
  systemctl is-active --quiet display-manager && { RESTORE_DM=1; echo "  stopping display-manager (screen blanks briefly)"; systemctl stop display-manager; }
  systemctl stop nvidia-vgpud nvidia-vgpu-mgr nvidia-persistenced 2>/dev/null || true
  stop_gpu_clients; sleep 1
  for m in nvidia_drm nvidia_modeset nvidia_uvm; do modprobe -r "$m" 2>/dev/null || true; done

  if ! /usr/lib/nvidia/sriov-manage -e "$PF" 2>&1 | grep -iv "write error"; then :; fi

  modprobe nvidia_modeset 2>/dev/null || true
  modprobe nvidia_drm 2>/dev/null || true
  modprobe nvidia_uvm 2>/dev/null || true
  systemctl start nvidia-vgpud nvidia-vgpu-mgr 2>/dev/null || true
  [ "$RESTORE_DM" = 1 ] && { echo "  restarting display-manager"; systemctl start display-manager 2>/dev/null || true; }
fi
for _ in $(seq 1 20); do
  [ -e "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type" ] && break
  sleep 0.5
done
[ -e "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type" ] || {
  echo "ERROR: VF $VF not present after SR-IOV enable (a GPU client may have held the unbindLock). Stop all nvidia clients + reboot, then retry."
  exit 1
}
systemctl is-active --quiet nvidia-vgpu-mgr || systemctl start nvidia-vgpu-mgr 2>/dev/null || true

echo "== 3. create vGPU type $TYPE =="
cur="$(cat /sys/bus/pci/devices/$VF/nvidia/current_vgpu_type)"
if [ "$cur" != 0 ] && [ "$cur" != "$TYPE" ]; then
  echo "  VF already has type $cur; destroying first"
  echo 0 > "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type"
fi
if [ "$cur" != "$TYPE" ]; then
  echo "$TYPE" > "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type"
fi

echo "== 3b. set placement_id =="
# The default (0) can collide at VM start (0x51 "Failed to reserve channel");
# a mid-grid slot avoids it. Override with PLACEMENT_ID=<n>, or 0 to skip.
PLACEMENT_ID="${PLACEMENT_ID:-16}"
if [ -w "/sys/bus/pci/devices/$VF/nvidia/placement_id" ] && [ "$PLACEMENT_ID" != 0 ]; then
  if echo "$PLACEMENT_ID" > "/sys/bus/pci/devices/$VF/nvidia/placement_id" 2>/dev/null; then
    echo "  placement_id set to $PLACEMENT_ID"
  else
    echo "  WARNING: could not set placement_id=$PLACEMENT_ID (try a different mid-grid slot)"
  fi
fi

echo
echo "== result =="
echo "  current_vgpu_type: $(cat /sys/bus/pci/devices/$VF/nvidia/current_vgpu_type)"
echo "  placement_id:      $(cat /sys/bus/pci/devices/$VF/nvidia/placement_id 2>/dev/null || echo n/a)"
echo "  vfio node:         $(ls /sys/bus/pci/devices/$VF/vfio-dev/ 2>/dev/null || echo none)"
echo
echo "vGPU ready on VF $VF. Attach to a VM with:"
echo "  -device vfio-pci,sysfsdev=/sys/bus/pci/devices/$VF,display=off"
