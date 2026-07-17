#!/usr/bin/env bash
# ============================================================================
#  blackwell-vgpu-unlock  -  one-shot setup for RTX 5090 (GB202) consumer vGPU
# ============================================================================
#  Runs the ENTIRE pipeline: fetch inputs -> build the merged/patched OPEN
#  driver -> install it (+ GSP firmware, hook, config) -> ready to create a
#  vGPU. Each stage prints what it is doing and why.
#
#  WHY this exists: NVIDIA does not support vGPU on the consumer RTX 5090. This
#  spoofs it as the RTX PRO 6000 Blackwell (same GB202 die, vGPU-capable) and
#  patches the driver so vGPU instances can actually be created on it.
#
#  Blackwell = OPEN kernel module ONLY. The proprietary driver refuses to load
#  on the 5090, and the classic blob-magic unlock does not exist in the open
#  module, so the unlock here is: static vgpuConfig spoof + a few binary blob
#  byte-patches (placement + version) + version alignment. All reproducible.
#
#  USAGE:
#    ./setup.sh                 # full run (build + install); prompts before risky bits
#    ./setup.sh --build-only    # produce the patched driver, do not install
#    ./setup.sh --yes           # non-interactive (assume yes)
#    ./setup.sh --mirror        # allow fetching the license-gated vGPU driver
#                               #   from the community mirror (unofficial)
#
#  Run install stages as root (sudo). Read DOWNLOADS.md for the file sources.
# ============================================================================
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRIVERS="$REPO/drivers"
GUEST="$REPO/guest"
WORK="$REPO/work"
VMDIR="$REPO/vm"

# --- versions / identities (this is the verified combo) ----------------------
# IMPORTANT: VER_DESKTOP is the GeForce *merge base* and MUST match GNRL in
# patches/patch.sh (currently 580.126.09). There is no public 580.159.x GeForce
# desktop build; the merged driver's RM/userspace end up at VER_VGPU regardless.
VER_VGPU="580.159.01"          # vGPU host RM version (drives everything)
VER_DESKTOP="580.126.09"       # public GeForce desktop driver = merge base (== patch.sh GNRL)
VER_GUEST="580.159.03"         # linux guest grid driver (from the bundle)
GPU_ID="0x2b85"                # RTX 5090 (GB202)
SPOOF_ID="0x2bb5"              # RTX PRO 6000 Blackwell
SPOOF_SSID="0x204e"            # its pgpu subsystemId

# SHA-256 of the exact verified inputs (see DOWNLOADS.md). Empty = skip verify.
SHA_DESKTOP="4cac53e48f8adff661d47c8788ed24059a248c9fd8098ceafd088a498986ec26"
SHA_VGPU="8fb252d5eafbb5740c9f623c881334119c532c1960834712956eb5e304e7ec41"
SHA_GUEST="8de9c10cfda77a89a8056acec476c13549f8f6dc7c7f9675da38dc9a73208a81"

PATCHER_REPO="https://github.com/VGPU-Community-Drivers/vGPU-Unlock-patcher.git"

# public direct links (freely redistributable)
URL_DESKTOP="https://us.download.nvidia.com/XFree86/Linux-x86_64/${VER_DESKTOP}/NVIDIA-Linux-x86_64-${VER_DESKTOP}.run"
URL_UBUNTU="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
URL_VIRTIO="https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
# vGPU driver bundle  -  community mirror (AList raw-download path is /p/...).
# ONE zip contains the stock host driver + Linux guest driver + Windows guest
# driver, so we fetch it and extract what we need.
GRID_ZIP_NAME="NVIDIA-GRID-Linux-KVM-${VER_VGPU}-${VER_GUEST}-582.53.zip"
URL_GRID_ZIP="https://alist.homelabproject.cc/p/foxipan/vGPU/19.5/${GRID_ZIP_NAME}"

ASSUME_YES=0; BUILD_ONLY=0
for a in "$@"; do case "$a" in
  --yes) ASSUME_YES=1;; --build-only) BUILD_ONLY=1;;
  --mirror) ;;  # accepted for back-compat; the mirror is the default source now
  *) echo "unknown arg: $a"; exit 1;; esac; done

say()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
warn() { printf '\033[1;33m   ! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
ask()  { [ "$ASSUME_YES" = 1 ] && return 0; read -rp "   $1 [y/N] " r; [ "$r" = y ] || [ "$r" = Y ]; }
have() { [ -e "$1" ]; }

# sha256 of a file, or empty
sha_of() { [ -e "$1" ] && sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

# verify a file against an expected sha; returns 0 ok, 1 mismatch/missing
verify_sha() { # file expected_sha
  local f="$1" want="$2"
  [ -n "$want" ] || return 0                    # no checksum known -> accept
  [ -e "$f" ] || return 1
  [ "$(sha_of "$f")" = "$want" ]
}

fetch() { # url dest [expected_sha]
  local url="$1" dest="$2" want="${3:-}"
  # already present AND verified -> skip re-download (reproducible + fast)
  if have "$dest"; then
    if verify_sha "$dest" "$want"; then
      info "already have $(basename "$dest") (checksum ok)"; return 0
    elif [ -n "$want" ]; then
      warn "$(basename "$dest") present but checksum MISMATCH -> re-downloading"
      rm -f "$dest"
    else
      info "already have $(basename "$dest")"; return 0
    fi
  fi
  info "downloading $(basename "$dest")"
  # HTTP/1.1 + resume (-C -): the mirror throws HTTP/2 stream errors mid-transfer.
  local tries=0
  until curl -fL --http1.1 --retry 5 --retry-delay 3 -C - -o "$dest.part" "$url"; do
    tries=$((tries+1)); [ "$tries" -ge 3 ] && die "download failed after retries: $url"
    warn "download interrupted; resuming ($tries)"; sleep 2
  done
  mv "$dest.part" "$dest"
  if [ -n "$want" ] && ! verify_sha "$dest" "$want"; then
    die "checksum mismatch for $(basename "$dest") (got $(sha_of "$dest"), want $want)"
  fi
}

mkdir -p "$DRIVERS" "$GUEST" "$WORK" "$VMDIR"

# ============================================================================
say "STAGE 0: host sanity"
# ============================================================================
[ "$(uname -m)" = x86_64 ] || die "x86_64 only"
lspci -nn 2>/dev/null | grep -qi "10de:2b85" \
  && info "RTX 5090 (10de:2b85) detected" \
  || warn "10de:2b85 not found  -  this targets the RTX 5090; continuing anyway"
for t in gcc make git curl python3 qemu-img; do command -v "$t" >/dev/null || die "missing tool: $t (install build-essential git curl qemu-utils)"; done
info "IOMMU groups: $(ls /sys/kernel/iommu_groups 2>/dev/null | wc -l) (0 = enable IOMMU + iommu=pt in GRUB)"

# ============================================================================
say "STAGE 1: fetch the GeForce desktop driver (free, no login)"
# ============================================================================
# This is the ONLY thing setup.sh downloads besides the vGPU bundle. It does NOT
# download any VM/OS image - setting up a test VM is a separate, optional step
# (see vm/setup-linux-vm.sh), done AFTER you have a working vGPU host.
info "GeForce desktop driver ${VER_DESKTOP}  -  the display half of the merged driver"
fetch "$URL_DESKTOP" "$DRIVERS/NVIDIA-Linux-x86_64-${VER_DESKTOP}.run" "$SHA_DESKTOP"

# ============================================================================
say "STAGE 2: vGPU driver bundle (host + guest drivers, from the mirror)"
# ============================================================================
# The vGPU drivers are NVIDIA-licensed. Legal route: free vGPU eval at
# https://nvid.nvidia.com/dashboard/ . By default we fetch the same community
# mirror bundle this project was built from. ONE zip = stock host driver +
# Linux guest driver + Windows guest driver.
VGPU_RUN="$DRIVERS/NVIDIA-Linux-x86_64-${VER_VGPU}-vgpu-kvm.run"
GRID_ZIP="$DRIVERS/$GRID_ZIP_NAME"
GUEST_LINUX="$GUEST/NVIDIA-Linux-x86_64-${VER_GUEST}-grid.run"
GUEST_WIN="$GUEST/582.53_grid_win10_win11_server2022_server_2025_dch_64bit_international.exe"

if ! have "$VGPU_RUN" || { [ ! -e "$GUEST_LINUX" ] && [ ! -e "$GRID_ZIP" ]; }; then
  have "$GRID_ZIP" || fetch "$URL_GRID_ZIP" "$GRID_ZIP"   # 2.3 GB
fi
if have "$GRID_ZIP" && ! have "$VGPU_RUN"; then
  info "extracting drivers from the GRID bundle"
  unzip -o -j "$GRID_ZIP" "Host_Drivers/NVIDIA-Linux-x86_64-${VER_VGPU}-vgpu-kvm.run" -d "$DRIVERS" >/dev/null
  unzip -o -j "$GRID_ZIP" "Guest_Drivers/NVIDIA-Linux-x86_64-${VER_GUEST}-grid.run" -d "$GUEST"   >/dev/null || true
  unzip -o -j "$GRID_ZIP" "Guest_Drivers/582.53_*.exe" -d "$GUEST" >/dev/null 2>&1 || true
fi
have "$VGPU_RUN" || die "vGPU host driver missing and could not be extracted  -  see DOWNLOADS.md"
if ! verify_sha "$VGPU_RUN" "$SHA_VGPU"; then
  warn "vGPU host driver checksum unexpected (got $(sha_of "$VGPU_RUN"))"
  warn "expected $SHA_VGPU  -  continuing, but this is not the verified 580.159.01 file"
fi
info "vGPU host driver:   $(basename "$VGPU_RUN")"
have "$GUEST_LINUX" && info "linux guest driver: $(basename "$GUEST_LINUX")" || warn "linux guest driver not extracted (needed only inside the VM)"
have "$GUEST_WIN"   && info "windows guest drv:  $(basename "$GUEST_WIN")"   || true

# ============================================================================
say "STAGE 3: assemble the patcher (upstream + our Blackwell fixes)"
# ============================================================================
# The upstream VGPU-Unlock-patcher targets older drivers. Our patches/patch.sh
# is a fork that retargets it to 580 and adds ALL the Blackwell fixes:
#   - version alignment (NV_VERSION_STRING -> vgpu ver, whole stack one version)
#   - conftest merge (vgpu vfio conftests + desktop-only cases)
#   - kernel-open source sync (blob and its surrounding .c must match)
#   - vcfgclone ${SPOOF_ID}/${SPOOF_SSID} -> ${GPU_ID}  (the pgpu spoof)
#   - placement blob NOP-patch (FB-shortfall check that zeroed placements)
#   - modeset blob version rewrite (so nvidia-drm loads -> desktop works)
if [ ! -d "$WORK/patcher/.git" ]; then
  info "cloning upstream patcher"
  git clone --recursive --depth 1 "$PATCHER_REPO" "$WORK/patcher" \
    || die "clone failed (need --recursive for the unlock submodule)"
fi
info "overlaying our patched patch.sh + custom patch files"
cp -f "$REPO/patches/patch.sh" "$WORK/patcher/patch.sh"
cp -f "$REPO"/patches/*.diff "$WORK/patcher/patches/" 2>/dev/null || true   # optional; none required
# GUARD: our VER_DESKTOP MUST equal patch.sh's GNRL base, or the patcher aborts
# with "package NVIDIA-Linux-x86_64-<ver>.run not found".
GNRL_VER="$(sed -nE 's/^GNRL="NVIDIA-Linux-x86_64-([0-9.]+)".*/\1/p' "$WORK/patcher/patch.sh" | head -1)"
if [ -n "$GNRL_VER" ] && [ "$GNRL_VER" != "$VER_DESKTOP" ]; then
  die "version mismatch: setup VER_DESKTOP=$VER_DESKTOP but patch.sh GNRL=$GNRL_VER. Make them equal."
fi
# stage the driver .run files where the patcher expects them (must succeed)
DESKTOP_RUN="$DRIVERS/NVIDIA-Linux-x86_64-${VER_DESKTOP}.run"
have "$DESKTOP_RUN" || die "desktop base $DESKTOP_RUN missing (stage 1 should have fetched it)"
cp -f "$VGPU_RUN" "$DESKTOP_RUN" "$WORK/patcher/" || die "failed to stage driver .run files into the patcher"

# ============================================================================
say "STAGE 4: build the merged/patched OPEN driver"
# ============================================================================
info "running: patch.sh general-merge  (merges desktop+vGPU, applies all fixes)"
info "NOTE: a few 'hunks FAILED' on vgpuConfig.xml are EXPECTED - they are profiles"
info "      for other GPUs in the upstream patch; harmless for the 5090, which uses"
info "      the 2BB5->2B85 clone that applies fine. Build still succeeds."
( cd "$WORK/patcher" && ./patch.sh general-merge ) || die "patcher build failed"
MERGED="$WORK/patcher/NVIDIA-Linux-x86_64-${VER_DESKTOP}-merged-vgpu-kvm-patched"
have "$MERGED/nvidia-installer" || die "merged driver not produced at $MERGED"
info "merged driver ready: $MERGED"

# also build the C runtime hook (device-id spoof for the vgpu daemons)
if [ -f "$REPO/hook/Makefile" ]; then
  info "building C runtime hook"
  make -C "$REPO/hook" >/dev/null && info "hook built: $REPO/hook/vgpu_unlock.so" || warn "hook build failed (see hook/)"
fi

if [ "$BUILD_ONLY" = 1 ]; then
  say "BUILD-ONLY done"
  info "merged driver: $MERGED"
  info "install later with: sudo $REPO/scripts/install-merged-open.sh"
  exit 0
fi

# ============================================================================
say "STAGE 5: install (needs root; unloads nvidia  -  run from TTY/SSH)"
# ============================================================================
[ "$(id -u)" = 0 ] || die "installation needs root  -  re-run: sudo $0 $*"
warn "This unloads the nvidia stack. If your monitor is on the 5090 it goes black."
warn "GRUB must have pci=realloc (for the VF). Add nvidia-drm.modeset=1 fbdev=1 only for a host desktop."
ask "proceed with install?" || { info "skipped install. run scripts/install-merged-open.sh when ready."; exit 0; }
MERGED="$MERGED" "$REPO/scripts/install-merged-open.sh"

# ============================================================================
say "DONE"
# ============================================================================
cat <<EOF
   Reboot (GRUB needs pci=realloc; nvidia-drm.modeset=1 fbdev=1 only for a host desktop), then:

     nvidia-smi                     # 5090, driver ${VER_VGPU}
     nvidia-smi vgpu -c             # lists creatable RTX PRO 6000 Blackwell types
     sudo $REPO/scripts/create-vgpu.sh    # enable SR-IOV VF + create an 8GB vGPU

   Then boot a guest with the vGPU: see vm/ (rtx5090-vgpu.xml / boot-vgpu-vm.sh).
EOF
