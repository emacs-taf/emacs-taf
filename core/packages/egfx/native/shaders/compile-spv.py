#!/usr/bin/env python3
"""Compile GLSL 450 shaders in native/shaders/ to Vulkan 1.0 SPIR-V C header."""

import os
import struct
import subprocess
import sys
import tempfile

SHADERS = [
    ("px_vert",  "px.vert"),
    ("px_frag",  "px.frag"),
    ("d2_vert",  "d2.vert"),
    ("d2_frag",  "d2.frag"),
    ("img_vert", "img.vert"),
    ("img_frag", "img.frag"),
    ("lbl_vert", "lbl.vert"),
    ("lbl_frag", "lbl.frag"),
]


def main() -> int:
    shaders_dir = os.path.dirname(os.path.abspath(__file__))
    out_path = os.path.normpath(
        os.path.join(shaders_dir, "..", "providers", "egfx_vk_spv.h")
    )
    glslc = os.environ.get("GLSLC", "glslc")

    lines = [
        "/* egfx_vk_spv.h --- Precompiled Vulkan 1.0 SPIR-V shaders (generated)",
        "   Regenerate with: make -C core/packages/egfx/native shaders",
        "   SPDX-License-Identifier: GPL-3.0-or-later */",
        "",
        "#ifndef EGFX_VK_SPV_H",
        "#define EGFX_VK_SPV_H",
        "",
        "#include <stdint.h>",
        "",
    ]

    total_bytes = 0
    with tempfile.TemporaryDirectory() as tmp:
        for sym, fname in SHADERS:
            src = os.path.join(shaders_dir, fname)
            spv = os.path.join(tmp, fname + ".spv")
            cmd = [glslc, "--target-env=vulkan1.0", "-O", src, "-o", spv]
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                sys.stderr.write(f"glslc failed on {fname}:\n{res.stderr}\n")
                return 1
            data = open(spv, "rb").read()
            if len(data) % 4 != 0:
                sys.stderr.write(f"Invalid SPIR-V length for {fname}: {len(data)}\n")
                return 1
            words = struct.unpack(f"<{len(data) // 4}I", data)
            total_bytes += len(data)
            lines.append(f"static const uint32_t k_spv_{sym}[{len(words)}] = {{")
            for i in range(0, len(words), 8):
                chunk = ", ".join(f"0x{w:08x}u" for w in words[i : i + 8])
                lines.append(f"\t{chunk},")
            lines.append("};")
            lines.append("")

    lines.append("#endif /* EGFX_VK_SPV_H */")
    lines.append("")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    print(f"Wrote {out_path} ({len(SHADERS)} shaders, {total_bytes} bytes total)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
