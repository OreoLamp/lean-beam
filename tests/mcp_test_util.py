#!/usr/bin/env python3

import platform


def shared_lib_name():
    system = platform.system()
    if system == "Darwin":
        return "libbeam_Beam_LSP.dylib"
    if system.startswith("Windows") or system in {"MSYS_NT", "MINGW_NT"}:
        return "beam_Beam_LSP.dll"
    return "libbeam_Beam_LSP.so"
