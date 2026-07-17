// SPDX-License-Identifier: MIT
//
// vgpu_unlock.c - C LD_PRELOAD hook for the RTX 5090 (GB202) vGPU unlock.
// Preloaded into nvidia-vgpud/nvidia-vgpu-mgr; interposes ioctl() and rewrites
// a few NVIDIA RM control replies so the 5090 (0x2b85) is seen as an RTX PRO
// 6000 Blackwell (0x2bb5 / subsys 0x204e), which has a signed vgpuConfig entry.
//
// Build:  make        Deploy: LD_PRELOAD=/usr/lib/nvidia/vgpu_unlock.so
// (do NOT preload while a VM is running).

#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

// NV_ESC_RM_CONTROL = _IOC(READ|WRITE,'F',0x2a,32) = 0xc020462a.
#define NV_ESC_RM_CONTROL 0xc020462aUL

#define NV2080_CTRL_CMD_BUS_GET_PCI_INFO             0x20801801u
#define NV0080_CTRL_CMD_GPU_GET_VIRTUALIZATION_MODE  0x00800289u
#define NV2080_CTRL_CMD_GPU_GET_INFOROM_OBJECT_VERSION 0x2080014bu

#define NV0080_CTRL_GPU_VIRTUALIZATION_MODE_HOST 0x00000003u

#define NV_OK                 0x00000000u
#define NV_ERR_BUSY_RETRY     0x00000003u
#define NV_ERR_NOT_SUPPORTED  0x00000056u
#define NV_ERR_OBJECT_NOT_FOUND 0x00000057u

// NVOS54_PARAMETERS - argument to NV_ESC_RM_CONTROL.
typedef struct {
    uint32_t h_client;
    uint32_t h_object;
    uint32_t cmd;
    uint32_t flags;
    void    *params;
    uint32_t params_size;
    uint32_t status;
} nvos54_parameters_t;

// NV2080_CTRL_BUS_GET_PCI_INFO_PARAMS. High 16 bits = reported device/subsys id,
// low 16 bits = PCI vendor id (0x10de).
typedef struct {
    uint32_t pci_device_id;
    uint32_t pci_sub_system_id;
    uint32_t pci_revision_id;
    uint32_t pci_ext_device_id;
} nv2080_bus_get_pci_info_params_t;

typedef struct {
    uint32_t virtualization_mode;
} nv0080_gpu_get_virtualization_mode_params_t;

// Which real device id maps to which spoofed device/subsystem id. Compiled-in
// default is 5090 -> PRO 6000; optionally overridden by /etc/vgpu_unlock/config.toml.
#define CONFIG_PATH "/etc/vgpu_unlock/config.toml"

static int      g_unlock          = 1;
static uint16_t g_map_from_devid  = 0x2b85;  // real RTX 5090
static uint16_t g_map_to_devid    = 0x2bb5;  // RTX PRO 6000 Blackwell
static uint16_t g_map_to_subsysid = 0x204e;  // its vGPU pgpu subsystemId

static long parse_int(const char *s)
{
    while (*s && (*s == ' ' || *s == '\t' || *s == '=')) s++;
    return (long)strtoul(s, NULL, 0);
}

static char *trim(char *s)
{
    char *end;
    while (*s == ' ' || *s == '\t') s++;
    for (end = s; *end && *end != '\n' && *end != '\r' && *end != '#'; end++)
        ;
    *end = '\0';
    while (end > s && (end[-1] == ' ' || end[-1] == '\t')) *--end = '\0';
    return s;
}

static void load_config(void)
{
    FILE *f = fopen(CONFIG_PATH, "r");
    if (!f)
        return;  // keep compiled-in defaults

    char line[512];
    int in_pci_map = 0;
    while (fgets(line, sizeof(line), f)) {
        char *p = trim(line);
        if (*p == '\0')
            continue;

        if (p[0] == '[') {
            in_pci_map = (strncmp(p, "[pci_info_map.", 14) == 0);
            if (in_pci_map) {
                char *dot = strchr(p + 1, '.');
                if (dot)
                    g_map_from_devid = (uint16_t)parse_int(dot + 1);
            }
            continue;
        }

        char *eq = strchr(p, '=');
        if (!eq)
            continue;
        *eq = '\0';
        char *key = trim(p);
        char *val = eq + 1;

        if (!in_pci_map && strcmp(key, "unlock") == 0) {
            g_unlock = (strstr(val, "true") != NULL || parse_int(val) != 0);
        } else if (in_pci_map && strcmp(key, "device_id") == 0) {
            g_map_to_devid = (uint16_t)parse_int(val);
        } else if (in_pci_map && strcmp(key, "sub_system_id") == 0) {
            g_map_to_subsysid = (uint16_t)parse_int(val);
        }
    }
    fclose(f);
}

typedef int (*ioctl_fn_t)(int, unsigned long, void *);

// When VGPU_HOOK_TRACE is a writable path, append one line per RM control call.
static void trace_rm_control(const nvos54_parameters_t *io)
{
    static FILE *tf = NULL;
    static int   checked = 0;
    if (!checked) {
        const char *p = getenv("VGPU_HOOK_TRACE");
        if (p && *p)
            tf = fopen(p, "ae");
        checked = 1;
    }
    if (!tf)
        return;
    fprintf(tf, "cmd=0x%08x size=%u status=0x%x hClient=0x%x hObject=0x%x\n",
            io->cmd, io->params_size, io->status, io->h_client, io->h_object);
    fflush(tf);
}

void vgpu_unlock_process_rm_control(nvos54_parameters_t *io)
{
    trace_rm_control(io);

    if (io->status == NV_ERR_BUSY_RETRY)
        return;

    switch (io->cmd) {
    case NV2080_CTRL_CMD_BUS_GET_PCI_INFO:
        if (g_unlock &&
            io->params_size >= sizeof(nv2080_bus_get_pci_info_params_t) &&
            io->params != NULL) {
            nv2080_bus_get_pci_info_params_t *pci = io->params;

            uint32_t actual_devid = (pci->pci_device_id & 0xffff0000u) >> 16;
            if (actual_devid == g_map_from_devid) {
                pci->pci_device_id =
                    (pci->pci_device_id & 0x0000ffffu) |
                    ((uint32_t)g_map_to_devid << 16);
                pci->pci_sub_system_id =
                    (pci->pci_sub_system_id & 0x0000ffffu) |
                    ((uint32_t)g_map_to_subsysid << 16);
            }
        }
        break;

    case NV0080_CTRL_CMD_GPU_GET_VIRTUALIZATION_MODE:
        // Force "vGPU host capable" (no-op on the 5090; parity with the reference).
        if (g_unlock &&
            io->params_size >= sizeof(nv0080_gpu_get_virtualization_mode_params_t) &&
            io->params != NULL) {
            nv0080_gpu_get_virtualization_mode_params_t *m = io->params;
            m->virtualization_mode = NV0080_CTRL_GPU_VIRTUALIZATION_MODE_HOST;
        }
        break;

    default:
        break;
    }

    // Keep mgr logs clean: NOT_SUPPORTED -> OBJECT_NOT_FOUND on the inforom query.
    if (io->cmd == NV2080_CTRL_CMD_GPU_GET_INFOROM_OBJECT_VERSION &&
        io->status == NV_ERR_NOT_SUPPORTED) {
        io->status = NV_ERR_OBJECT_NOT_FOUND;
    }
}

#ifndef VGPU_UNLOCK_TEST
int ioctl(int fd, unsigned long request, void *argp)
{
    static ioctl_fn_t next_ioctl = NULL;
    static int config_loaded = 0;

    if (!next_ioctl) {
        next_ioctl = (ioctl_fn_t)dlsym(RTLD_NEXT, "ioctl");
        if (!config_loaded) {
            load_config();
            config_loaded = 1;
        }
    }

    int ret = next_ioctl(fd, request, argp);

    if (request != NV_ESC_RM_CONTROL)
        return ret;
    if (ret < 0 || argp == NULL)
        return ret;

    vgpu_unlock_process_rm_control((nvos54_parameters_t *)argp);
    return ret;
}
#endif /* !VGPU_UNLOCK_TEST */
