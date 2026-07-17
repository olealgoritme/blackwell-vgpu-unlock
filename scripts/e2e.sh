#!/usr/bin/env bash
# ============================================================================
#  e2e.sh  -  reproducible end-to-end test for RTX 5090 (GB202) compute vGPU.
# ============================================================================
#  Runs the WHOLE pipeline and verifies it, idempotently:
#     verify inputs (skip re-download of checksum-verified files)
#       -> build merged OPEN driver + C hook
#       -> install (optional; --no-install to stop before touching the host)
#       -> create the vGPU
#       -> boot the Linux guest and confirm CUDA runs (GPU power draw climbs)
#
#  It NEVER re-downloads a file whose SHA-256 already matches, so re-runs are
#  fast and deterministic.
#
#  USAGE:
#    sudo ./scripts/e2e.sh                 # full: build + install + create + guest verify
#    ./scripts/e2e.sh --build-only         # just build (no root needed)
#    sudo ./scripts/e2e.sh --no-install    # build + (assume already installed) create + verify
#    sudo ./scripts/e2e.sh --skip-guest    # everything up to vGPU create, skip the VM test
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
cd "$REPO"

#  Local config 
# System-specific values (VM name, guest login, PCI addresses) live in a LOCAL,
# gitignored file so nobody's machine details end up in the repo. Copy the example
# and edit it:   cp scripts/e2e.conf.example scripts/e2e.conf && $EDITOR scripts/e2e.conf
# Anything not set there is either auto-detected (PF/VF) or the guest test is skipped.
[ -f "$REPO/scripts/e2e.conf" ] && . "$REPO/scripts/e2e.conf"

# Defaults (env var overrides everything; then e2e.conf; then these):
GPU_PCI_ID="${GPU_PCI_ID:-10de:2b85}"   # RTX 5090 (GB202); spoofed 10de:2bb5 also matched.
PF="${PF:-auto}"                         # PF PCI addr; "auto" = find by GPU_PCI_ID.
VF="${VF:-auto}"                         # VF PCI addr; "auto" = <PF>/virtfn0.
VGPU_TYPE="${VGPU_TYPE:-1525}"           # 1525 = RTX Pro 6000 DC-8Q (8GB); 1534 = DC-24Q, etc.
VM_NAME="${VM_NAME:-}"                    # libvirt domain for the guest CUDA test (REQUIRED for step 5).
GUEST_SSH="${GUEST_SSH:-auto}"           # ssh target in guest, e.g. ubuntu@192.168.122.50; "auto" = DHCP lease.
GUEST_PW="${GUEST_PW:-}"                 # guest ssh password (sshpass if set; else key auth).
POWER_IDLE_MARGIN_W="${POWER_IDLE_MARGIN_W:-30}"  # min watts over idle that proves CUDA ran.
ASSUME_YES="${ASSUME_YES:-0}"            # 1 = don't pause to confirm detected values.

BUILD_ONLY=0; NO_INSTALL=0; SKIP_GUEST=0
for a in "$@"; do case "$a" in
  --build-only) BUILD_ONLY=1;;
  --no-install) NO_INSTALL=1;;
  --skip-guest) SKIP_GUEST=1;;
  --yes) ASSUME_YES=1;;
  *) echo "unknown arg: $a"; exit 1;;
esac; done

say()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m   “ %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
warn() { printf '\033[1;33m   ! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mFAIL: %s\033[0m\n' "$*" >&2; exit 1; }
confirm() { [ "$ASSUME_YES" = 1 ] && return 0; read -rp "   $1 [Y/n] " r; [ -z "$r" ] || [ "$r" = y ] || [ "$r" = Y ]; }

# ---------------------------------------------------------------------------
say "STEP 0/5  detect hardware + confirm settings"
# ---------------------------------------------------------------------------
# Resolve PF (physical function) by PCI id unless the user pinned it.
if [ "$PF" = auto ]; then
  PF="$(lspci -Dn 2>/dev/null | awk -v id="$GPU_PCI_ID" 'tolower($0) ~ tolower(id){print $1; exit}')"
  # also accept the spoofed PRO 6000 id if the 5090 id isn't seen
  [ -z "$PF" ] && PF="$(lspci -Dn 2>/dev/null | awk 'tolower($0) ~ /10de:2bb5/{print $1; exit}')"
  [ -n "$PF" ] || die "no NVIDIA GPU matching $GPU_PCI_ID found (set PF=<domain:bus:dev.fn>, see: lspci -Dnn | grep -i nvidia)"
fi
[ -e "/sys/bus/pci/devices/$PF" ] || die "PF $PF does not exist"

# Resolve VF as the PF's first virtual function (present once SR-IOV is enabled).
if [ "$VF" = auto ]; then
  if [ -e "/sys/bus/pci/devices/$PF/virtfn0" ]; then
    VF="$(basename "$(readlink -f "/sys/bus/pci/devices/$PF/virtfn0")")"
  else
    # not enabled yet; the VF is conventionally the PF with function .2
    VF="${PF%.*}.2"
    info "SR-IOV not enabled yet; VF will be $VF once create-vgpu enables it"
  fi
fi

echo
info "Detected / configured settings:"
info "  GPU (PF) PCI address : $PF   ($(lspci -Dnn 2>/dev/null | awk -v p="$PF" '$1==p{$1="";print}' | sed 's/^ *//'))"
info "  vGPU VF PCI address  : $VF"
info "  vGPU type            : $VGPU_TYPE"
if [ "$SKIP_GUEST" != 1 ]; then
  if [ -n "$VM_NAME" ]; then
    info "  guest VM (libvirt)   : $VM_NAME"
    info "  guest ssh target     : $GUEST_SSH"
  else
    warn "  no VM_NAME set -> the guest CUDA test (step 5) will be skipped."
    warn "  to enable it: cp scripts/e2e.conf.example scripts/e2e.conf and set VM_NAME."
    SKIP_GUEST=1
  fi
fi
echo
confirm "Proceed with these settings?" || die "aborted by user (edit scripts/e2e.conf, or pass PF=... VF=... VM_NAME=... as env)"
export PF VF

# ---------------------------------------------------------------------------
say "STEP 1/5  verify inputs (checksum; skip re-download of good files)"
# ---------------------------------------------------------------------------
# setup.sh already checksum-verifies and skips good files. We just invoke its
# build path; it will only fetch what is missing or corrupt.
BUILD_FLAGS="--build-only --yes"
if [ "$BUILD_ONLY" = 1 ]; then
  bash "$REPO/setup.sh" $BUILD_FLAGS
  ok "build-only complete"; exit 0
fi

# ---------------------------------------------------------------------------
say "STEP 2/5  build merged OPEN driver + C hook"
# ---------------------------------------------------------------------------
bash "$REPO/setup.sh" $BUILD_FLAGS
MERGED="$(ls -d "$REPO"/work/patcher/NVIDIA-Linux-x86_64-*-merged-vgpu-kvm-patched 2>/dev/null | head -1)"
[ -n "$MERGED" ] && [ -x "$MERGED/nvidia-installer" ] || die "merged driver not produced"
[ -e "$REPO/hook/vgpu_unlock.so" ] || die "C hook not built"
ok "merged driver: $MERGED"
ok "C hook:        $REPO/hook/vgpu_unlock.so"

# ---------------------------------------------------------------------------
say "STEP 3/5  install (open module + GSP fw + C hook + config)"
# ---------------------------------------------------------------------------
if [ "$NO_INSTALL" = 1 ]; then
  warn "--no-install: assuming the driver is already installed"
else
  [ "$(id -u)" = 0 ] || die "install needs root (re-run with sudo, or use --no-install)"
  MERGED="$MERGED" bash "$REPO/scripts/install-merged-open.sh"
  ok "installed"
  # sanity: the running driver + the C hook wiring
  modinfo nvidia >/dev/null 2>&1 && ok "nvidia module present" || warn "nvidia module not loaded yet (a reboot may be required)"
fi

# ---------------------------------------------------------------------------
say "STEP 4/5  create the vGPU on the VF"
# ---------------------------------------------------------------------------
[ "$(id -u)" = 0 ] || die "creating the vGPU needs root"
bash "$REPO/scripts/create-vgpu.sh" "$VGPU_TYPE"
[ -e "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type" ] || die "VF not present"
CUR="$(cat "/sys/bus/pci/devices/$VF/nvidia/current_vgpu_type")"
[ "$CUR" = "$VGPU_TYPE" ] && ok "vGPU type $VGPU_TYPE created on $VF" || die "unexpected vgpu type: $CUR (wanted $VGPU_TYPE)"
# confirm the C hook (not the Rust one) is what the daemon loaded
MGR_PID="$(pgrep -f nvidia-vgpu-mgr | head -1 || true)"
if [ -n "$MGR_PID" ] && grep -q '/usr/lib/nvidia/vgpu_unlock.so' "/proc/$MGR_PID/maps" 2>/dev/null; then
  ok "C hook (vgpu_unlock.so) is loaded in nvidia-vgpu-mgr"
else
  warn "could not confirm the C hook is mapped in nvidia-vgpu-mgr (check LD_PRELOAD drop-ins)"
fi

if [ "$SKIP_GUEST" = 1 ]; then
  say "DONE (skipped guest test). vGPU is ready on $VF."; exit 0
fi

# ---------------------------------------------------------------------------
say "STEP 5/5  boot the Linux guest and verify CUDA (GPU power draw)"
# ---------------------------------------------------------------------------
command -v virsh >/dev/null || die "virsh not found (libvirt); use --skip-guest to stop here"
virsh dominfo "$VM_NAME" >/dev/null 2>&1 || die "libvirt domain '$VM_NAME' not defined (virsh define vm/rtx5090-vgpu.xml)"

virsh domstate "$VM_NAME" 2>/dev/null | grep -q running || { info "starting $VM_NAME"; virsh start "$VM_NAME" >/dev/null; }

# find the guest ssh target (env override, else DHCP lease)
GUEST_SSH="${GUEST_SSH:-}"
if [ -z "$GUEST_SSH" ]; then
  MAC="$(virsh domiflist "$VM_NAME" 2>/dev/null | awk '/network|bridge/{print $5; exit}')"
  info "waiting for guest DHCP lease (mac $MAC)"
  for _ in $(seq 1 40); do
    IP="$(virsh net-dhcp-leases default 2>/dev/null | awk -v m="$MAC" 'tolower($0) ~ tolower(m){print $5}' | cut -d/ -f1 | head -1)"
    [ -n "$IP" ] && { GUEST_SSH="ubuntu@$IP"; break; }
    sleep 3
  done
fi
[ -n "$GUEST_SSH" ] || die "could not determine guest IP (set GUEST_SSH=ubuntu@IP)"
info "guest: $GUEST_SSH"

# ssh helper (password via sshpass if GUEST_PW set, else key auth)
SSH="ssh -o StrictHostKeyChecking=no -o ConnectTimeout=6"
gssh() { if [ -n "${GUEST_PW:-}" ]; then sshpass -p "$GUEST_PW" $SSH "$GUEST_SSH" "$@"; else $SSH "$GUEST_SSH" "$@"; fi; }

info "waiting for guest ssh"
for _ in $(seq 1 40); do gssh true 2>/dev/null && break; sleep 3; done
gssh true 2>/dev/null || die "guest ssh not reachable at $GUEST_SSH"

# guest must see the vGPU
GNAME="$(gssh 'nvidia-smi -L' 2>/dev/null | head -1)"
echo "$GNAME" | grep -qi 'RTX Pro 6000' && ok "guest sees vGPU: $GNAME" || die "guest does not see the vGPU (got: ${GNAME:-nothing})"

# measure host power: idle baseline, then run a CUDA load in the guest, expect a climb
base=$(nvidia-smi --query-gpu=power.draw --format=csv,noheader,nounits 2>/dev/null | tr -d ' '); base=${base%.*}
info "host GPU idle power: ${base}W"
info "running a CUDA load in the guest (gpu-burn 20s) ..."
gssh 'cd ~/gpu-burn 2>/dev/null && (timeout 25 ./gpu_burn 20 >/tmp/burn.log 2>&1 &) ; sleep 1' 2>/dev/null || warn "could not launch gpu-burn (is it built in the guest?)"

peak=$base
for _ in $(seq 1 12); do
  p=$(nvidia-smi --query-gpu=power.draw --format=csv,noheader,nounits 2>/dev/null | tr -d ' '); p=${p%.*}
  [ "${p:-0}" -gt "${peak:-0}" ] 2>/dev/null && peak=$p
  sleep 2
done
info "host GPU peak power under load: ${peak}W (idle was ${base}W)"

# a real CUDA compute load pulls tens of watts over idle on the 5090
if [ "$((peak - base))" -ge "$POWER_IDLE_MARGIN_W" ] 2>/dev/null; then
  ok "CUDA compute VERIFIED: power climbed ${base}W -> ${peak}W (+$((peak-base))W)"
  say "E2E PASSED  -  consumer RTX 5090 compute vGPU works end-to-end."
else
  die "no significant power climb (${base}W -> ${peak}W). CUDA load may not have run; check ~/gpu-burn in the guest."
fi
