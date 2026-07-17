# Required downloads

None of these are in the repo (NVIDIA-licensed drivers / large OS images). Download
them yourself and place them as noted, then run the scripts. `setup.sh` fetches most
of them automatically. SHA-256 sums are the exact files this was built/verified with
(580.159.01 vGPU family); other point releases may work but are unverified.

## 1. vGPU driver bundle - 580.159.01 (REQUIRED)

One zip has the vGPU-KVM **host** driver, the Linux **guest** driver, and the Windows
guest driver. `setup.sh` downloads and extracts it.

- Community mirror: `https://alist.homelabproject.cc/p/foxipan/vGPU/19.5/NVIDIA-GRID-Linux-KVM-580.159.01-580.159.03-582.53.zip`
- Or the free NVIDIA vGPU eval: https://www.nvidia.com/en-us/data-center/resources/vgpu-evaluation/

| Inside the zip | Extracted to | SHA-256 |
|---|---|---|
| `Host_Drivers/NVIDIA-Linux-x86_64-580.159.01-vgpu-kvm.run` | `drivers/` | `8fb252d5eafbb5740c9f623c881334119c532c1960834712956eb5e304e7ec41` |
| `Guest_Drivers/NVIDIA-Linux-x86_64-580.159.03-grid.run` (Linux guest) | `guest/` | `8de9c10cfda77a89a8056acec476c13549f8f6dc7c7f9675da38dc9a73208a81` |

## 2. GeForce desktop driver - 580.126.09 (REQUIRED, free)

The merge base for the driver build. `setup.sh` fetches it; the patcher needs this
exact version.

- https://us.download.nvidia.com/XFree86/Linux-x86_64/580.126.09/NVIDIA-Linux-x86_64-580.126.09.run

| File | Place in | SHA-256 |
|---|---|---|
| `NVIDIA-Linux-x86_64-580.126.09.run` | `drivers/` | `4cac53e48f8adff661d47c8788ed24059a248c9fd8098ceafd088a498986ec26` |

## 3. Ubuntu cloud image - for the Linux test VM (free)

- https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img

Ubuntu re-spins "current" regularly, so verify against the `SHA256SUMS` next to the
image, not a hardcoded value. Place in `vm/`.

## 4. Windows 11 VM (optional - guest crashes on boot, not working)

Only if you want to poke at the Windows path (it hard-crashes on boot with the vGPU
attached). Windows 11 Enterprise eval ISO + [virtio-win.iso](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso); the Windows guest driver is the `582.53` component in the zip (#1).

---

The GeForce driver (#2) and OS images are freely redistributable. The vGPU host/guest
drivers (#1) are NVIDIA-licensed and not included here. This repo ships only patches
and scripts, never NVIDIA's binaries.
