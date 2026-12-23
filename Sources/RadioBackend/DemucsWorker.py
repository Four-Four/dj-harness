# Copyright (c) 2026 Robert J Williams.
# SPDX-License-Identifier: MIT

"""Offline, one-job stem helper. Never decodes MP3 or normalizes individual stems.

The app supplies canonical source-rate stereo PCM from AVAudioFile. Model-rate
conversion is zero-phase polyphase resampling, not a playback graph change.
Loads a local model with verified weights. Makes no downloads.
"""
from pathlib import Path
import hashlib
import json
import math
import os
import sys
import time

# Keep tuning state local to this disposable process, not a user's MLX cache.
os.environ["SPEC_MLX_AUTOTUNE_PERSIST"] = "0"

MODEL_SHA256 = "339d267a7a6983a11eedbdc00413c602a65e9b9103f695fb5c2b2a481cd9d297"
CONFIG_SHA256 = "1bcf2077c5ea0f9d5ec95d8b30d99ac0c158d0d22931e0d9a16d26f420c3315b"
VERSION = "demucs-mlx-1.4.6-htdemucs-339d267a-safe-v2-four-stem"
MAX_SECONDS = 1800
MAX_SAMPLES = 180_000_000  # Stereo samples, not frames; bound host/GPU storage.


def checked_request(root):
    request_path = root / "request.json"
    if request_path.stat().st_size > 4096:
        raise ValueError("Invalid stem request")
    request = json.loads(request_path.read_text())
    rate, frames = request["sampleRate"], request["frames"]
    if (type(rate) is not int or type(frames) is not int
            or not 8000 <= rate <= 96000 or not 0 < frames <= rate * MAX_SECONDS
            or frames * 2 > MAX_SAMPLES or request["version"] != VERSION):
        raise ValueError("Unsupported stem duration, rate or version")
    if (root / "source.f32").stat().st_size != frames * 2 * 4:
        raise ValueError("Incomplete source PCM")
    return rate, frames


def resample(signal, source_rate, target_rate, expected_frames=None):
    import numpy as np
    from scipy.signal import resample_poly
    if source_rate == target_rate:
        result = signal
    else:
        divisor = math.gcd(source_rate, target_rate)
        result = resample_poly(signal, target_rate // divisor, source_rate // divisor,
                               axis=-1, window=("kaiser", 8.6))
    if expected_frames is not None:
        # Rounding in a rate round-trip is at most a few frames. Never conceal
        # a failed/truncated separation by padding seconds of missing output.
        if abs(result.shape[-1] - expected_frames) > 4:
            raise ValueError("Stem timing mismatch")
        if result.shape[-1] < expected_frames:
            result = np.pad(result, ((0, 0), (0, expected_frames - result.shape[-1])))
        result = result[:, :expected_frames]
    return np.asarray(result, dtype=np.float32)


def verify_model(directory):
    for name, expected in (("htdemucs.safetensors", MODEL_SHA256),
                           ("htdemucs_config.json", CONFIG_SHA256)):
        with (directory / name).open("rb") as handle:
            actual = hashlib.file_digest(handle, "sha256").hexdigest()
        if actual != expected:
            raise ValueError("Local Demucs model failed its integrity check")


def complementary_stems(source, vocals, drums, bass):
    import numpy as np
    if any(source.shape != stem.shape for stem in (vocals, drums, bass)):
        raise ValueError("Stem timing mismatch")
    # Other + model/resampling residual. Preserve learned vocals/drums/bass;
    # all four enabled reproduce the original at its original level.
    instruments = ((source - vocals) - drums) - bass
    for stem in (vocals, instruments, drums, bass):
        if not np.isfinite(stem).all() or float(np.max(np.abs(stem))) > 16:
            raise ValueError("Invalid or excessive stem output")
    return {"vocals": vocals, "instruments": instruments, "drums": drums, "bass": bass}


def load_model(directory):
    import demucs_mlx.metal_kernels as kernels
    from demucs_mlx.mlx_convert import load_mlx_model
    from mlx_spectro import get_transform_mlx
    # Version-pinned compatibility guard, not a CPU fallback. The upstream
    # fused normalization kernels produced non-repeatable output in our native
    # tests. Their supported pure-MLX implementations still execute on Metal.
    kernels.HAS_METAL = False
    model = load_mlx_model("htdemucs", cache_dir=str(directory), auto_convert=False)
    for component in getattr(model, "models", [model]):
        component.eval()
        # The original Demucs STFT uses normalized=True. Match its training
        # convention and inverse, including the epsilon in input normalization.
        spectral = component._spectral
        spectral._transform = get_transform_mlx(n_fft=4096, hop_length=1024, win_length=4096,
            window_fn="hann", periodic=True, center=True, normalized=True, window=None)
        spectral._compiled_cache.clear()
    return model


def run(root, model_directory):
    import numpy as np
    started = time.monotonic()
    rate, frames = checked_request(root)
    verify_model(model_directory)
    source = np.memmap(root / "source.f32", dtype="<f4", mode="r", shape=(frames, 2)).T
    if not np.isfinite(source).all() or np.max(np.abs(source)) > 16:
        raise ValueError("Invalid source PCM")
    import mlx.core as mx
    from demucs_mlx.apply_mlx import apply_model
    # A single batch bounds memory use while music plays.
    mx.set_cache_limit(256 * 1024 * 1024)
    model = load_model(model_directory)
    if int(model.samplerate) != 44100 or int(model.audio_channels) != 2:
        raise ValueError("Unexpected model format")
    model_input = resample(source, rate, 44100)
    estimates = apply_model(model, mx.array(model_input)[None], shifts=1, split=True,
                            overlap=0.25, batch_size=1, seed=0, progress=False)
    mx.eval(estimates)
    if tuple(estimates.shape) != (1, 4, 2, model_input.shape[-1]):
        raise ValueError("Incomplete model output")
    names = list(model.sources)
    vocals = resample(np.asarray(estimates[0, names.index("vocals")]), 44100, rate, frames)
    drums = resample(np.asarray(estimates[0, names.index("drums")]), 44100, rate, frames)
    bass = resample(np.asarray(estimates[0, names.index("bass")]), 44100, rate, frames)
    stems = complementary_stems(source, vocals, drums, bass)
    peaks = {}
    for name, stem in stems.items():
        peaks[name] = float(np.max(np.abs(stem)))
        # Interleaved float32 without quantization, clipping or stem rescaling.
        with (root / (name + ".f32")).open("xb") as handle:
            for offset in range(0, frames, 65536):
                handle.write(np.asarray(stem[:, offset:offset+65536].T, dtype="<f4").tobytes())
    report = {"version": VERSION, "sampleRate": rate, "frames": frames,
              "seconds": time.monotonic() - started, "peaks": peaks,
              "gpuPeakBytes": mx.get_peak_memory()}
    (root / "result.json").write_text(json.dumps(report, allow_nan=False))
    print(json.dumps(report), flush=True)


if __name__ == "__main__":
    try:
        if len(sys.argv) != 3:
            raise ValueError("Expected job and model directories")
        run(Path(sys.argv[1]), Path(sys.argv[2]))
    except Exception as error:
        # Detailed trace stays in the per-job log, not engine-wide publications.
        import traceback
        traceback.print_exc()
        sys.exit(1)
