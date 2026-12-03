# -*- mode: python ; coding: utf-8 -*-
"""PyInstaller one-directory build for the Windows desktop app."""

import os
import re
from pathlib import Path

from PyInstaller.utils.hooks import (
    collect_all,
    collect_data_files,
    collect_delvewheel_libs_directory,
    collect_submodules,
    copy_metadata,
)


ROOT = Path(SPECPATH)
BUNDLE_ID = os.environ.get("PRESSPEECH_BUNDLE_ID", "")
if not re.fullmatch(r"[0-9a-f]{32}", BUNDLE_ID):
    raise ValueError("Build through build-release.ps1 to allocate a unique bundle identity")

datas = []
binaries = []
hiddenimports = [
    "hf_xet",
    "torch",
    "sentencepiece",
    "tokenizers",
    "pystray._win32",
    "pynput.keyboard._win32",
    "pynput.mouse._win32",
]

# These libraries select implementations dynamically, which static import
# analysis cannot see. Keep this list explicit; build-release.ps1 executes the
# frozen app's model-free package self-test before creating an installer.
for package in (
    "faster_whisper", "onnxruntime", "ctranslate2", "pycaw", "comtypes",
    "sounddevice", "tk_uia",
):
    package_datas, package_binaries, package_hidden = collect_all(package)
    datas += package_datas
    binaries += package_binaries
    hiddenimports += package_hidden

# Transformers' auto classes resolve model packages from string mappings at
# runtime. Collect the model namespace so a newly referenced architecture does
# not become a first-launch-only ModuleNotFoundError in the frozen app.
hiddenimports += collect_submodules("transformers.models", on_error="ignore")

# Importing kernels reads its dependency manifest next to the packaged module.
# The Windows soxr wheel loads its native dependency from a sibling directory.
datas += collect_data_files("kernels")
datas, binaries = collect_delvewheel_libs_directory("soxr", datas=datas, binaries=binaries)

# Include distribution metadata for libraries that query importlib.metadata at
# import time (notably httpx2/httpcore2/kernels, which lack PyInstaller hooks)
# or via runtime dependency checks.
for distribution in (
    "transformers",
    "huggingface-hub",
    "httpx2",
    "httpcore2",
    "kernels",
    "hf-xet",
    "tokenizers",
    "safetensors",
    "sentencepiece",
    "faster-whisper",
    "ctranslate2",
):
    datas += copy_metadata(distribution)

analysis = Analysis(
    [str(ROOT / "app.py")],
    pathex=[str(ROOT)],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[str(ROOT / "rthook-comtypes.py")],
    excludes=["IPython", "jupyter", "matplotlib", "pandas", "comtypes.test"],
    noarchive=False,
    optimize=1,
)

pyz = PYZ(analysis.pure)

exe = EXE(
    pyz,
    analysis.scripts,
    [],
    exclude_binaries=True,
    name="Presspeech",
    contents_directory="_presspeech-" + BUNDLE_ID,
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    console=False,
    # Unhandled errors must not display Python exception text or traceback:
    # these can include a partial transcript, clipboard text, or local paths.
    disable_windowed_traceback=True,
    argv_emulation=False,
    target_arch="x86_64",
    icon=str(ROOT / "assets" / "presspeech.ico"),
    version=os.environ.get("PRESSPEECH_VERSION_FILE"),
)

collection = COLLECT(
    exe,
    analysis.binaries,
    analysis.datas,
    strip=False,
    upx=False,
    upx_exclude=[],
    name="Presspeech",
)
