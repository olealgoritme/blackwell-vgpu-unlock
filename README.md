# blackwell-vgpu-unlock

My collection of patches and scripts for getting NVIDIA vGPU running on a consumer
**GeForce RTX 5090** (Blackwell / GB202). It spoofs the 5090 as an RTX PRO 6000
Blackwell and patches the open driver so a vGPU can be created and passed to a KVM
guest for **CUDA / compute**. Not a product, not a guide - just what worked for me.

> ⚠️ Unofficial driver surgery. Installing unloads/replaces the NVIDIA driver - have
> a way back in (SSH or a second GPU) if your display is on the 5090.
>
> ⚠️ **Read every script before running it.** These are my scripts for my machine -
> PCI addresses (`0000:01:00.0` etc.), paths, and driver versions are hardcoded to my
> setup. Check they match yours (`lspci -Dnn | grep -i nvidia`) before running anything.

## What works

| Capability | Status |
|---|---|
| SR-IOV enabled on the 5090 (VF creation) | ✅ working |
| Virtual Function (VF) present + usable | ✅ working |
| vGPU spoof (5090 → RTX PRO 6000 Blackwell) | ✅ working |
| vGPU instance created (Q profiles, e.g. DC-8Q / DC-24Q) | ✅ working |
| Linux guest VM boots with the vGPU attached | ✅ working |
| **CUDA / compute inside the Linux guest** | ✅ **working - verified end-to-end** |
| Host desktop **while vGPU is in use** | ❌ not working (WIP) |
| **Multiple vGPUs at once** (more than 1 VF) | ❌ only 1 VF so far |
| Guest **graphics** (3D / display) on the vGPU | ❌ not working |
| **Windows 11 guest** with the vGPU | ❌ hard-crashes on boot (even with the correct driver) |

**Verified result: one Linux guest, one Q-profile vGPU, running CUDA / compute.**

- **Compute works, graphics doesn't (yet)** - tested. No display/3D in the guest, and
  the host desktop doesn't come up while the GPU is in vGPU mode. Both are open WIP.
- **One vGPU so far** - only a single SR-IOV VF has been brought up on the 5090. More
  hasn't worked yet; not confirmed whether it's a hard limit or just unsolved.

---

## Requirements

- GeForce RTX 5090 (GB202, `10de:2b85`), Linux host (built on Ubuntu 24.04, kernel 6.14.x) with kernel headers for DKMS.
- IOMMU on (`intel_iommu=on` / `amd_iommu=on`) and `pci=realloc` on the kernel cmdline.
- A way back in (SSH or a second GPU) - install unloads the driver.
- Tools: `git curl python3 gcc make qemu-utils` (+ `libvirt qemu-system-x86 xorriso swtpm ovmf` for VMs).

Built against **vGPU 19.5 / 580.159.01**. Drivers are NVIDIA-licensed - get them yourself; see [`DOWNLOADS.md`](DOWNLOADS.md) for filenames + checksums.

| Component | Version |
|---|---|
| vGPU host driver | `580.159.01-vgpu-kvm` |
| Linux guest driver | `580.159.03-grid` |
| Windows guest driver | `582.53` (guest crashes on boot - see above) |
| GeForce desktop driver (merge base) | `580.126.09` |

---

## Install

```bash
./setup.sh --build-only    # download inputs, patch, build the open driver
sudo ./setup.sh            # + install (from TTY/SSH; unloads nvidia)
```

Then add `pci=realloc` to GRUB (required for the SR-IOV VF BARs) and reboot. The
`nvidia-drm.modeset=1 nvidia-drm.fbdev=1` params are only for a host *desktop*; not
needed for headless compute-vGPU (and the host desktop doesn't work while a vGPU is
active anyway - WIP).

By hand:

```bash
# drivers in place (see DOWNLOADS.md): drivers/*.run + guest/*.run
git clone --recursive https://github.com/VGPU-Community-Drivers/vGPU-Unlock-patcher.git work/patcher
cp patches/patch.sh work/patcher/patch.sh
cp patches/*.diff   work/patcher/patches/ 2>/dev/null || true
cp drivers/*.run    work/patcher/
( cd work/patcher && ./patch.sh general-merge )
sudo ./scripts/install-merged-open.sh    # driver -M open + GSP firmware + hook + config
```

---

## Use

```bash
sudo ./scripts/create-vgpu.sh          # SR-IOV VF + DC-8Q vGPU (1534 = DC-24Q, etc.)
sudo ./scripts/create-vgpu.sh destroy  # tear down

sudo virsh define examples/rtx5090-vgpu.xml && sudo virsh start rtx5090-vgpu
```

In the **Linux** guest: install `NVIDIA-Linux-x86_64-580.159.03-grid.run --dkms --silent`, then `nvidia-smi` shows the vGPU and CUDA runs. (A Windows 11 setup is in `vm/win11/`, but the guest hard-crashes on boot with the vGPU attached - not working.)

---

## What the patch does

`patch.sh` is the vGPU enabler - it builds the driver that spoofs the 5090 as a PRO 6000 and makes a vGPU creatable (the "merged with desktop driver" bit is just the build method, not a desktop feature).

`patches/patch.sh` (via `patch.sh general-merge`) + one install step:

1. Force the whole stack to vGPU version `580.159.01`.
2. Merge vGPU + desktop conftests so kernel probes resolve.
3. Sync kernel-open sources to the vGPU RM blob so it links.
4. Clone the RTX PRO 6000 Blackwell id (`0x2bb5`/`0x204e`) onto the 5090 (`0x2b85`).
5. Patch the framebuffer check that zeroed placement ids on the 32 GB card.
6. Rewrite the modeset blob version so `nvidia-drm` loads.
7. Install matching GSP firmware to `/lib/firmware/nvidia/580.159.01/`.

Runtime PCI-id spoof is a small self-contained C `LD_PRELOAD` hook in [`hook/`](hook/).

---

## Credits & legal

Builds on [DualCoder/vgpu_unlock](https://github.com/DualCoder/vgpu_unlock), [mbilker/vgpu_unlock-rs](https://github.com/mbilker/vgpu_unlock-rs) (Rust hook design our C hook reimplements), and the GPU-unlocking Discord community.

**`patches/patch.sh` is a fork of [VGPU-Unlock-patcher](https://github.com/VGPU-Community-Drivers/vGPU-Unlock-patcher)** - most of that script is their work; we only add the RTX 5090 (Blackwell) support. Full credit to that project.

Our own contribution (the C hook, the Blackwell fixes, the scripts) is MIT (see `LICENSE`). The NVIDIA vGPU drivers are NVIDIA-licensed and not included - get them via the free vGPU eval (see `DOWNLOADS.md`).
