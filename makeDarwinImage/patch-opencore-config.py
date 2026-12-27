#!/usr/bin/env python3
import base64
import plistlib
import sys


def main():
    if len(sys.argv) != 4:
        print("usage: patch-opencore-config.py CONFIG_PLIST PRODUCT_NAME TIMEOUT", file=sys.stderr)
        return 2

    path, product_name, timeout = sys.argv[1], sys.argv[2], int(sys.argv[3])
    with open(path, "rb") as fh:
        cfg = plistlib.load(fh)

    cfg["PlatformInfo"]["Generic"]["SystemProductName"] = product_name
    cfg["Misc"]["Boot"]["Timeout"] = timeout
    cfg["Misc"]["Boot"]["ShowPicker"] = True

    # Skylake-Client needs no CPUID spoof; Quickemu uses the same all-zero mask.
    zero = base64.b64decode("AAAAAAAAAAAAAAAAAAAAAA==")
    emulate = cfg["Kernel"].setdefault("Emulate", {})
    emulate["Cpuid1Data"] = zero
    emulate["Cpuid1Mask"] = zero

    nvram = cfg["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]
    nvram["boot-args"] = "keepsyms=1 amfi_get_out_of_my_way=1 tlbto_us=0 vti=9"

    with open(path, "wb") as fh:
        plistlib.dump(cfg, fh)
    return 0


if __name__ == "__main__":
    sys.exit(main())
