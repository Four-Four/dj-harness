#!/bin/sh
# SPDX-License-Identifier: MIT
# Apple Silicon only. Usage: sh Scripts/install-separation.sh [model ...]
set -eu
umask 077
test "$(uname -s)-$(uname -m)" = Darwin-arm64 || { echo "Apple Silicon required." >&2; exit 1; }
base="$HOME/Library/Application Support/DJ Harness/Separation/v1"
mkdir -p "$base"
if [ ! -x "$base/venv/bin/python" ]; then
    uv venv --python 3.12 "$base/venv"
fi
python="$base/venv/bin/python"
uv pip install --python "$python" mlx==0.31.2 mlx-audio==0.5.9 \
    mlx-audio-separator==0.1.7 demucs-mlx==1.4.6 mlx-spectro==0.9.7 \
    scipy==1.18.1 soundfile==0.14.0 torch==2.16.0 sentencepiece==0.2.3 \
    transformers==5.27.1 huggingface-hub==2.8.0

export HF_HOME="$base/hf" HF_HUB_DISABLE_TELEMETRY=1 HF_HUB_DISABLE_IMPLICIT_TOKEN=1
export HF_HUB_DOWNLOAD_TIMEOUT=120
exec "$python" -I -B - "$@" <<'PY'
from huggingface_hub import hf_hub_download
from pathlib import Path
import hashlib
import json
import os
import shutil
import sys
import urllib.request

base = Path(sys.prefix).parent
revisions = {"mel_roformer":"zfturbo-01bef2da", "htdemucs_ft":"iky1e-3ff2e582",
             "bs_roformer":"sw-24e7d35e", "sam_audio":"large-fp16-110947e6"}
models = sys.argv[1:] or list(revisions)
if set(models) - revisions.keys():
    raise SystemExit("Choose from " + ", ".join(revisions))


def verify(file, expected):
    with file.open("rb") as data:
        if hashlib.file_digest(data, "sha256").hexdigest() != expected:
            raise ValueError("Invalid download: " + file.name)


# Hub cache filenames may use either a Git LFS digest or an Xet object ID.
# Compare file contents with the pinned revision, independently of transport.
digests = {
    "htdemucs_ft": {
        "htdemucs_ft.safetensors": "53f03b1ad4b4d211025a35da65460ba61a17547adf9c0544cad0ebcc8d7bbabb",
        "htdemucs_ft_config.json": "15c320b86255ed630e32d3ed94c2c830f3a3601d8b7880e57a6f707b2cfd6a14"},
    "mel_roformer": {
        "config.json": "d110ed4713b403d27e2ae6c7796b1a864576232de4a2070e9762108ca197caa6",
        "model.safetensors": "ef4aa052845a868cfaff93611477bd8f54d8081bc32f2742a9b3c738f0821191"},
    "sam_audio": {
        "config.json": "b768c3b04e107a7afb3865d9126c6159d4b604b4d3279f99446f4f50b9f2c26d",
        "model-00001-of-00002.safetensors": "eaf6132e8cda499c79543a16a044082852d19c8ca44830ec0e3b881313d8251d",
        "model-00002-of-00002.safetensors": "dd19411369d5a43d90cbbc30516b3d19ebfe38d39c5036fefba9636e66fd8431",
        "model.safetensors.index.json": "53588aac785ada7111fbcd7148da24d51e9cfee4c4f8dee57a96fd8c4e72d2a1"},
    "t5-base": {
        "config.json": "46dd7cb62d29c81fb551e0ef1ea274c24a46ba441eeb948897706252933df033",
        "model.safetensors": "a90903540cc02cbeb7ff9f823f1a80eb778c7e22426a0e620b01c77a5ec8f5b4",
        "spiece.model": "d60acb128cf7b7f2536e8f38a5b18a05535c9e14c7a355904270e15b0945ea86",
        "tokenizer.json": "d2acde0d8d71dd30a711834b07781b9c89feaac33fd332f60507699282740066"}
}


def get(name, repo, rev, files):
    for filename in files.split():
        print(repo, filename, flush=True)
        path = Path(hf_hub_download(repo_id=repo, filename=filename, revision=rev, token=False))
        verify(path, digests[name or repo][filename])
        if name:
            out = base / name / filename
            out.parent.mkdir(parents=True, exist_ok=True)
            if not out.is_symlink() or out.resolve() != path.resolve():
                tmp = out.with_suffix(".link")
                tmp.unlink(missing_ok=True)
                tmp.symlink_to(os.path.relpath(path, out.parent))
                tmp.replace(out)


def install_bs():
    import yaml
    from mlx_audio_separator.separator.models.roformer.loader import load_roformer_model
    from mlx.utils import tree_flatten
    import mlx.core as mx

    folder = base / "bs_roformer"
    folder.mkdir(exist_ok=True)
    hashes = {"yaml":"b558996f1e25eb48798bd6502505a5de94c4f966d6edfb1a0420f06cc40b501a",
              "ckpt":"24e7d35ee9c64415673d3fd33e06a67cac2c103c5df6267ba1576459c775916e"}
    for suffix, expected in hashes.items():
        out = folder / ("BS-Roformer-SW." + suffix)
        if not out.exists():
            print(out.name, flush=True)
            tmp = out.with_suffix(".pending")
            url = "https://github.com/nomadkaraoke/python-audio-separator/releases/download/model-configs/" + out.name
            with urllib.request.urlopen(url, timeout=120) as data, tmp.open("wb") as f:
                shutil.copyfileobj(data, f, length=1024*1024)
            verify(tmp, expected)
            tmp.replace(out)
        verify(out, expected)
    cfg = yaml.safe_load((folder / "BS-Roformer-SW.yaml").read_text().replace("!!python/tuple", ""))
    os.environ["MLX_SAVE_SAFETENSORS"] = "1"
    model, kind = load_roformer_model(str(folder / "BS-Roformer-SW.ckpt"), cfg)
    if kind != "bs_roformer" or cfg["training"]["instruments"] != ["bass","drums","other","vocals","guitar","piano"]:
        raise ValueError("Unexpected BS-RoFormer configuration")
    weights = mx.load(str(folder / "BS-Roformer-SW.safetensors"))
    missing = set(dict(tree_flatten(model.trainable_parameters()))) - set(weights)
    if missing:
        raise ValueError("Incomplete conversion: " + str(sorted(missing)[:5]))
    (folder / "config.json").write_text(json.dumps(cfg))


for name in models:
    if name == "mel_roformer":
        get("mel_roformer", "mlx-community/mel-roformer-zfturbo-vocals-v1-mlx", "01bef2daebedf39937f552d6da68340fc979c9a0", "config.json model.safetensors")
    elif name == "htdemucs_ft":
        get("htdemucs_ft", "iky1e/demucs-mlx", "3ff2e582c1456c6a03a077b6e47254e0ba41bdcf", "htdemucs_ft_config.json htdemucs_ft.safetensors")
    elif name == "bs_roformer":
        install_bs()
    elif name == "sam_audio":
        get("sam_audio", "mlx-community/sam-audio-large-fp16", "110947e651c2f7837c47d8897cfca1cb22ce9633", "config.json model.safetensors.index.json model-00002-of-00002.safetensors model-00001-of-00002.safetensors")
        # The MLX text encoder resolves t5-base at main. Seed its offline
        # cache with the same pinned version on every machine.
        t5 = "a9723ea7f1b39c1eae772870f3b547bf6ef7e6c1"
        get("", "t5-base", t5, "config.json tokenizer.json spiece.model model.safetensors")
        ref = base / "hf/hub/models--t5-base/refs/main"
        ref.parent.mkdir(parents=True, exist_ok=True)
        ref.write_text(t5)
    (base / name / ("ready-" + revisions[name])).touch()
    print(name, "ready", flush=True)
PY
