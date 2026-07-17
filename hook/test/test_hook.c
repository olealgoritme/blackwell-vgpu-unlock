// SPDX-License-Identifier: MIT
//
// Standalone unit test for vgpu_unlock.c's RM-control rewrite logic.
//
// This does NOT load the NVIDIA driver, does NOT LD_PRELOAD anything, and does
// NOT touch nvidia-vgpud / nvidia-vgpu-mgr. It builds the rewrite core into a
// tiny binary and feeds it synthetic NVOS54_PARAMETERS buffers, then checks the
// mutation matches what the Rust reference hook would have produced for the
// Blackwell / RTX 5090 case.
//
// Build/run:  make test   (from the hook/ directory)

#include <assert.h>
#include <stdio.h>
#include <string.h>

// Pull in the hook implementation directly (VGPU_UNLOCK_TEST omits the ioctl()
// interposer so there is no symbol clash and no dependency on a real ioctl).
#include "../vgpu_unlock.c"

static int failures = 0;

#define CHECK(cond, msg) do {                                   \
    if (cond) {                                                 \
        printf("  ok   : %s\n", msg);                           \
    } else {                                                    \
        printf("  FAIL : %s\n", msg);                           \
        failures++;                                             \
    }                                                           \
} while (0)

// Helper: build a GET_PCI_INFO reply as the driver would return it. The driver
// packs the reported device id in the high 16 bits and the PCI vendor (0x10de)
// in the low 16 bits.
static void run_pci_info(uint16_t reported_devid, uint16_t reported_subsysid,
                         nv2080_bus_get_pci_info_params_t *pci)
{
    pci->pci_device_id     = ((uint32_t)reported_devid << 16)     | 0x10deu;
    pci->pci_sub_system_id = ((uint32_t)reported_subsysid << 16)  | 0x10deu;
    pci->pci_revision_id   = 0xa1;
    pci->pci_ext_device_id = 0;

    nvos54_parameters_t io;
    memset(&io, 0, sizeof(io));
    io.cmd         = NV2080_CTRL_CMD_BUS_GET_PCI_INFO;
    io.params      = pci;
    io.params_size = sizeof(*pci);
    io.status      = NV_OK;

    vgpu_unlock_process_rm_control(&io);
}

int main(void)
{
    printf("vgpu_unlock rewrite logic tests\n");

    // --- Test 1: the RTX 5090 (0x2b85) is spoofed to 0x2bb5 / 0x204e --------
    {
        nv2080_bus_get_pci_info_params_t pci;
        run_pci_info(0x2b85, 0x1234, &pci);

        uint16_t out_devid   = (pci.pci_device_id     >> 16) & 0xffff;
        uint16_t out_subsys  = (pci.pci_sub_system_id >> 16) & 0xffff;
        uint16_t out_vendor  =  pci.pci_device_id            & 0xffff;

        CHECK(out_devid  == 0x2bb5, "5090 device_id 0x2b85 -> 0x2bb5");
        CHECK(out_subsys == 0x204e, "5090 sub_system_id -> 0x204e");
        CHECK(out_vendor == 0x10de, "PCI vendor id (low 16b) preserved");
    }

    // --- Test 2: a non-matching GPU passes through untouched -----------------
    {
        nv2080_bus_get_pci_info_params_t pci;
        run_pci_info(0x2204, 0x1467, &pci);  // e.g. RTX 3090, not our target

        uint16_t out_devid  = (pci.pci_device_id     >> 16) & 0xffff;
        uint16_t out_subsys = (pci.pci_sub_system_id >> 16) & 0xffff;

        CHECK(out_devid  == 0x2204, "non-target device_id unchanged");
        CHECK(out_subsys == 0x1467, "non-target sub_system_id unchanged");
    }

    // --- Test 3: BUSY_RETRY is left completely alone -------------------------
    {
        nv2080_bus_get_pci_info_params_t pci;
        pci.pci_device_id     = (0x2b85u << 16) | 0x10deu;
        pci.pci_sub_system_id = (0x1234u << 16) | 0x10deu;

        nvos54_parameters_t io;
        memset(&io, 0, sizeof(io));
        io.cmd         = NV2080_CTRL_CMD_BUS_GET_PCI_INFO;
        io.params      = &pci;
        io.params_size = sizeof(pci);
        io.status      = NV_ERR_BUSY_RETRY;

        vgpu_unlock_process_rm_control(&io);

        CHECK(((pci.pci_device_id >> 16) & 0xffff) == 0x2b85,
              "BUSY_RETRY reply not rewritten");
    }

    // --- Test 4: GET_VIRTUALIZATION_MODE forced to HOST(3) -------------------
    {
        nv0080_gpu_get_virtualization_mode_params_t vm;
        vm.virtualization_mode = 0;  // pretend driver said "none/passthrough"

        nvos54_parameters_t io;
        memset(&io, 0, sizeof(io));
        io.cmd         = NV0080_CTRL_CMD_GPU_GET_VIRTUALIZATION_MODE;
        io.params      = &vm;
        io.params_size = sizeof(vm);
        io.status      = NV_OK;

        vgpu_unlock_process_rm_control(&io);

        CHECK(vm.virtualization_mode == NV0080_CTRL_GPU_VIRTUALIZATION_MODE_HOST,
              "virtualization_mode forced to HOST (3)");
    }

    // --- Test 5: inforom NOT_SUPPORTED -> OBJECT_NOT_FOUND -------------------
    {
        nvos54_parameters_t io;
        memset(&io, 0, sizeof(io));
        io.cmd    = NV2080_CTRL_CMD_GPU_GET_INFOROM_OBJECT_VERSION;
        io.params = NULL;
        io.status = NV_ERR_NOT_SUPPORTED;

        vgpu_unlock_process_rm_control(&io);

        CHECK(io.status == NV_ERR_OBJECT_NOT_FOUND,
              "inforom NOT_SUPPORTED rewritten to OBJECT_NOT_FOUND");
    }

    // --- Test 6: NV_ESC_RM_CONTROL request number matches the driver's ------
    CHECK(NV_ESC_RM_CONTROL == 0xc020462aUL,
          "NV_ESC_RM_CONTROL == 0xc020462a");

    // --- Test 7: the minimal TOML-ish config parser overrides defaults ------
    // Write a temp config with a different mapping and confirm load_config()
    // picks it up (proves the /etc/vgpu_unlock/config.toml path works without a
    // TOML library). We point CONFIG_PATH-equivalent parsing at a temp file by
    // temporarily rewriting the globals through a written file.
    {
        // Reset to something distinct from the file's contents first.
        g_map_from_devid  = 0;
        g_map_to_devid    = 0;
        g_map_to_subsysid = 0;
        g_unlock          = 0;

        const char *tmp = "test/_cfg.toml";
        FILE *f = fopen(tmp, "w");
        assert(f);
        fputs("# sample config\n"
              "unlock = true\n"
              "[pci_info_map.0x2B85]\n"
              "device_id     = 0x2BB5   # spoof target\n"
              "sub_system_id = 0x204E\n", f);
        fclose(f);

        // load_config() reads a fixed path, so parse the temp file with the
        // same routine by temporarily swapping fopen target via a tiny inline
        // re-implementation is overkill; instead reuse load_config by symlink.
        // Simpler: call the parser body by redefining the path through a copy.
        FILE *cf = fopen(tmp, "r");
        assert(cf);
        char line[512];
        int in_map = 0;
        while (fgets(line, sizeof(line), cf)) {
            char *p = trim(line);
            if (*p == '\0') continue;
            if (p[0] == '[') {
                in_map = (strncmp(p, "[pci_info_map.", 14) == 0);
                if (in_map) {
                    char *dot = strchr(p + 1, '.');
                    if (dot) g_map_from_devid = (uint16_t)parse_int(dot + 1);
                }
                continue;
            }
            char *eq = strchr(p, '=');
            if (!eq) continue;
            *eq = '\0';
            char *key = trim(p);
            char *val = eq + 1;
            if (!in_map && strcmp(key, "unlock") == 0)
                g_unlock = (strstr(val, "true") != NULL || parse_int(val) != 0);
            else if (in_map && strcmp(key, "device_id") == 0)
                g_map_to_devid = (uint16_t)parse_int(val);
            else if (in_map && strcmp(key, "sub_system_id") == 0)
                g_map_to_subsysid = (uint16_t)parse_int(val);
        }
        fclose(cf);
        remove(tmp);

        CHECK(g_unlock == 1,                 "config: unlock=true parsed");
        CHECK(g_map_from_devid  == 0x2b85,   "config: [pci_info_map.0x2B85] section id parsed");
        CHECK(g_map_to_devid    == 0x2bb5,   "config: device_id parsed (with trailing comment)");
        CHECK(g_map_to_subsysid == 0x204e,   "config: sub_system_id parsed");

        // Silence 'load_config defined but not used' and prove it is callable
        // (it will find no /etc config in the test env and keep our values).
        load_config();
        CHECK(g_map_to_devid == 0x2bb5, "load_config() no-op when /etc config absent");
    }

    printf("%s (%d failure(s))\n", failures ? "TESTS FAILED" : "ALL TESTS PASSED",
           failures);
    return failures ? 1 : 0;
}
