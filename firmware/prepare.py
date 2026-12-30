"""Build verified 51,596-byte UFW1 RAM helper + 4,096-byte fm_ext.bin + 8,192-byte ctrl_ext.bin + load.bin."""

import shutil
from pathlib import Path

import simulate

HERE = Path(__file__).resolve().parent


def main():
    code, _, stub, _ = simulate.build_image()
    fm_bin, fm_len = simulate.compile_fm_ext()
    ctrl_bin, ctrl_len = simulate.compile_ctrl_ext()
    assert len(code) == 51596, len(code)
    assert len(fm_bin) == 4096, len(fm_bin)
    assert len(ctrl_bin) == 8192, len(ctrl_bin)
    (HERE / "ufw_helper.bin").write_bytes(code)
    (HERE / "fm_ext.bin").write_bytes(fm_bin)
    (HERE / "ctrl_ext.bin").write_bytes(ctrl_bin)
    trace_src = HERE.parent / "build/load.bin"
    trace_dst = HERE / "load.bin"
    shutil.copyfile(trace_src, trace_dst)
    assert len(trace_dst.read_bytes()) == 432
    print(
        f"Wrote ufw_helper.bin ({len(code)} B, stub={len(stub)} B), fm_ext.bin ({fm_len}/4096 B), ctrl_ext.bin ({ctrl_len}/8192 B), load.bin (432 B)"
    )


if __name__ == "__main__":
    main()
