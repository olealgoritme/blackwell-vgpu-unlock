# Examples

Ready-to-use VM configs and helpers. These are the exact files used to verify the
unlock end-to-end. Adjust paths (disk/ISO locations, the VF PCI address if yours
differs from `0000:01:00.2`) for your machine.

## Linux guest (Ubuntu 24.04)

- **`rtx5090-vgpu.xml`**  -  libvirt domain. Ubuntu cloud-image disk + cloud-init
  seed, the vGPU VF as a PCI hostdev, SPICE console. Shows up in virt-manager.
  ```bash
  # create the vGPU first:
  sudo ../scripts/create-vgpu.sh
  # then:
  sudo virsh define rtx5090-vgpu.xml
  sudo virsh start rtx5090-vgpu
  remote-viewer spice://localhost:5930
  ```
- **`boot-vgpu-vm.sh`**  -  the same VM as a raw `qemu-system-x86_64` invocation
  (no libvirt), headless with serial + SSH forward on 2222. Good for quick tests.
- **`cloud-init/`**  -  `user-data` (user `ubuntu`/`ubuntu`), `meta-data`, and
  `network-config` (match-all DHCP so any NIC gets an address  -  this fixes the
  "no network in the guest" gotcha when the interface name changes). Build a seed:
  ```bash
  xorriso -as mkisofs -o seed.iso -volid cidata -joliet -rock \
    cloud-init/user-data cloud-init/meta-data cloud-init/network-config
  ```

Inside the guest, install the vGPU driver then check it:
```bash
sudo sh NVIDIA-Linux-x86_64-580.159.03-grid.run --dkms --silent
nvidia-smi        # NVIDIA RTX Pro 6000 Blackwell DC-8Q, 8192MiB
```

## Windows 11 guest

- **`win11-vgpu.xml`**  -  libvirt domain: UEFI (OVMF) + SecureBoot + TPM 2.0 (swtpm),
  virtio disk, the Win11 + virtio-win ISOs, the vGPU hostdev, SPICE on port 5931.
- **`prep-win11.sh`**  -  creates the disk + OVMF nvram, fixes perms, defines the
  domain. You must supply `Win11.iso` (Microsoft gates the download from scripts).
  During Windows setup, "Load driver" -> virtio-win CD -> `vioscsi`/`viostor`
  (`amd64\w11`) so setup sees the virtio disk. After install, run the 582.53
  Windows guest driver from the vGPU bundle.

## Stress-test the vGPU (from inside the guest)

Short, so it's easy to type:

```bash
# smallest  -  renders on the vGPU, proves it works:
sudo apt install -y vulkan-tools && vkcube

# heavier compute burn (needs cuBLAS / CUDA):
git clone https://github.com/wilicc/gpu-burn && cd gpu-burn && make && ./gpu_burn 60
```

Watch it live in another shell: `nvidia-smi -l 1`  -  or `nvtop` for a graphical meter.

**Recording tip:** the SPICE console is low-res. Instead, `ssh` from the host into
the guest and drive it from a full-size host terminal, split with tmux:
```bash
ssh ubuntu@<guest-ip>
tmux new \; split-window -h \; \
  send-keys -t 0 'cd gpu-burn && ./gpu_burn 300' C-m \; \
  send-keys -t 1 'nvtop' C-m
```

> One VF = one vGPU at a time on this GPU (SR-IOV `Total VFs: 1`). Shut down one
> guest before starting another on the same VF.
