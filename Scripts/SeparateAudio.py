# SPDX-License-Identifier: MIT
"""Isolated local inference. Reads only a staged stereo window, never a library path."""
from pathlib import Path
import json
import math
import sys
import time
import warnings

import mlx.core as mx
import numpy as np
import soundfile as sf
from scipy.signal import resample_poly


def resample(x, source, dest, length=None):
    if source != dest:
        divisor = math.gcd(source, dest)
        x = resample_poly(x, dest // divisor, source // divisor, axis=-1,
                          window=("kaiser", 8.6))
    if length is not None:
        if abs(length - x.shape[-1]) > 16:
            raise ValueError("Rate conversion changed the timeline")
        x = x[:, :length]
        if x.shape[-1] < length:
            x = np.pad(x, ((0, 0), (0, length - x.shape[-1])))
    return x


def demucs(folder, signal):
    from fractions import Fraction
    from demucs_mlx import metal_kernels
    from demucs_mlx.apply_mlx import apply_model
    from demucs_mlx.mlx_convert import _load_exact_model_state
    from demucs_mlx.mlx_htdemucs import HTDemucsMLX
    from mlx_spectro import get_transform_mlx

    # These MLX weights predate the current demucs-mlx cache layout.
    # Match all parameter names and shapes. Use each expert only for its
    # designated output, as specified in Meta's htdemucs_ft configuration.
    cfg = json.loads((folder / "htdemucs_ft_config.json").read_text())
    kw = cfg["kwargs"]
    kw["segment"] = Fraction(kw["segment"])
    if cfg["weights"] != np.eye(4).tolist() or kw["sources"] != ["drums", "bass", "other", "vocals"]:
        raise ValueError("Unexpected Demucs source order")
    weights = mx.load(str(folder / "htdemucs_ft.safetensors"))
    metal_kernels.HAS_METAL = False
    tracks = {}
    for i, name in enumerate(kw["sources"]):
        model = HTDemucsMLX(**kw)
        prefix = f"model_{i}."
        params = {k[len(prefix):]: v for k, v in weights.items() if k.startswith(prefix)}
        _load_exact_model_state(model, params, context=name)
        model.eval()
        model._spectral._transform = get_transform_mlx(
            n_fft=4096, hop_length=1024, win_length=4096, window_fn="hann",
            periodic=True, center=True, normalized=True, window=None)
        model._spectral._compiled_cache.clear()
        out = apply_model(model, mx.array(signal)[None], shifts=1, split=True,
                          overlap=0.25, batch_size=1, seed=0, progress=False)
        tracks["instruments" if name == "other" else name] = np.array(out[0, i], dtype=np.float32)
        del model, out
    return tracks


def roformer(folder, signal, mel):
    if mel:
        from mlx_audio.sts.models.mel_roformer.model import MelRoFormer
        if not (folder / "model.safetensors").is_file():
            raise ValueError("Missing Mel-Band RoFormer weights")
        model = MelRoFormer.from_pretrained(str(folder))
        names = ["vocals"]
        block = 352800
    else:
        from mlx_audio_separator.separator.models.roformer.loader import load_roformer_model
        cfg = json.loads((folder / "config.json").read_text())
        path = folder / "BS-Roformer-SW.safetensors"
        if not path.is_file():
            raise ValueError("Missing converted BS-RoFormer weights")
        model, kind = load_roformer_model(str(path), cfg)
        if kind != "bs_roformer":
            raise ValueError("Unexpected model type")
        names, block = cfg["training"]["instruments"], cfg["audio"]["chunk_size"]
    model.eval()
    # Mirrored context plus normalized overlap-add avoids fading the first
    # or last attack when a record starts or ends inside a model window.
    n = signal.shape[1]
    hop = block // 2
    pad = block // 4
    audio = np.pad(signal, ((0, 0), (pad, block)), mode="reflect")
    window = np.hanning(block).astype(np.float32)
    sums = np.zeros((len(names), 2, n), dtype=np.float32)
    scale = np.zeros(n, dtype=np.float32)
    for i in range(0, n, hop):
        data = model(mx.array(audio[:, i:i+block])[None])
        values = np.asarray(data[0], dtype=np.float32)
        if mel:
            values = values[None]
        if values.shape[:2] != (len(names), 2) or abs(values.shape[-1] - block) > 1024:
            raise ValueError(f"Bad RoFormer shape {values.shape}")
        a = max(0, i-pad)
        b = min(n, i-pad+min(block, values.shape[-1]))
        part = slice(a-i+pad, b-i+pad)
        sums[:, :, a:b] += values[:, :, part] * window[part]
        scale[a:b] += window[part]
    if scale.min() < 0.1:
        raise ValueError("Missing model coverage")
    sums /= scale
    outputs = dict(zip(names, sums))
    if mel:
        outputs["instrumental"] = signal - outputs["vocals"]
    else:
        outputs["instruments"] = outputs["guitar"] + outputs["piano"] + outputs["other"]
    return outputs


def sam(folder, signal, description):
    from mlx_audio.sts.models.sam_audio import SAMAudio
    if not description.strip() or len(description) > 180 or signal.shape[-1] > 48000*30:
        raise ValueError("Use a short text description and at most 30 seconds")
    expected = [folder / f"model-{i:05d}-of-00002.safetensors" for i in (1, 2)]
    if not all(p.is_file() for p in expected):
        raise ValueError("Missing SAM Audio weights")
    # The library can fall back to an untrained model on load failure.
    with warnings.catch_warnings():
        warnings.filterwarnings("error", message="Could not load weights.*|Weights not found.*|Could not download.*")
        model = SAMAudio.from_pretrained(str(folder))
    if model.sample_rate != 48000:
        raise ValueError("Unexpected SAM Audio sample rate")
    model.eval()
    n = signal.shape[-1]
    # Input to the codec is mono with stride 1920. Pad and remove the
    # context symmetrically rather than sliding the cue to a codec boundary.
    mono = np.pad(signal.mean(axis=0), (48000, 48000 + (-n) % 1920), mode="reflect")
    result = model.separate(audios=mx.array(mono)[None, None, :], descriptions=[description])
    target = np.asarray(result.target[0], dtype=np.float32).reshape(-1)[48000:48000+n]
    if len(target) != n:
        raise ValueError("Incomplete SAM Audio output")
    return {"target": np.stack([target, target])}


def run(root):
    started = time.monotonic()
    job = json.loads(Path("request.json").read_text())
    model = job["model"]
    rate, frames, total, offset = [job[k] for k in ("rate", "frames", "total", "offset")]
    if not (8000 <= rate <= 96000 and 0 <= offset < total <= min(rate*1800, 90000000)
            and 0 < frames <= total-offset and model in ("htdemucs_ft", "bs_roformer", "mel_roformer", "sam_audio")):
        raise ValueError("Invalid source or window")
    audio = np.memmap("source.f32", mode="r", dtype="<f4").reshape(frames, 2).T
    if not np.isfinite(audio).all() or np.max(np.abs(audio)) > 16:
        raise ValueError("Invalid signal")
    hz = 48000 if model == "sam_audio" else 44100
    signal = resample(audio, rate, hz)
    mx.set_cache_limit(512*1024*1024)
    mx.random.seed(0)
    if model == "sam_audio":
        tracks = sam(root/model, signal, job["target"])
    elif model == "htdemucs_ft":
        tracks = demucs(root/model, signal)
    else:
        tracks = roformer(root/model, signal, model == "mel_roformer")
    for name, part in tracks.items():
        if name not in {"bass","drums","instruments","vocals","other","guitar","piano","instrumental","target"}:
            raise ValueError("Unexpected stem label")
        raw = resample(part, hz, rate, frames)
        if not np.isfinite(raw).all() or np.max(np.abs(raw)) > 16:
            raise ValueError("Invalid output")
        with sf.SoundFile(name+".wav", "x", rate, 2, subtype="FLOAT") as f:
            f.seek(offset)
            f.write(raw.T)
            if total > offset+frames:
                f.seek(total-1)
                f.write(np.zeros((1,2), np.float32))
    print(model, sorted(tracks), round(time.monotonic()-started,2), mx.get_peak_memory(), flush=True)


if __name__ == "__main__":
    run(Path(sys.prefix).parent)
