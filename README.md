# NemoChonk Nano 95B A7B on RTX 8000

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)](LICENSE)

Turnkey Linux launcher for running `NemoChonk-Nano-95B-A7B` with [`chonk.cpp`](https://github.com/V3sr/chonk.cpp) on a single 48 GB NVIDIA Quadro RTX 8000 (Turing, `sm_75`).

`run.sh` checks for the weights in `./models`, downloads them with `uvx`/`hf` when missing, installs the official prebuilt CUDA `chonk.cpp` runtime into `./.chonk` on first run if `chonk` is not already available, and serves an OpenAI-compatible API with `llama-server`. If the prebuilt runtime crashes on startup on this CPU, it automatically falls back to building a portable runtime from the pinned upstream source.

## Recipe

Only the best-quality `chonk.cpp` recipe from [`V3sr/NemoChonk-Nano-95B-A7B-chonk-GGUF`](https://huggingface.co/V3sr/NemoChonk-Nano-95B-A7B-chonk-GGUF) is used; there is no Q6_K or other lower-quality fallback.

| File | Role | Size | SHA-256 |
| --- | --- | ---: | --- |
| `NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4.gguf` | Target: Q8_0 dense trunk + native MXFP4 routed experts | 53,382,838,528 bytes (49.72 GiB) | `e79d2191f53f239f8e136d73a755d0cec24f28c12bf636005b4f5465d9cd474a` |
| `mtp-NemoChonk-Nano-Q3Kout-Q2Kexp.gguf` | MTP-2 speculative draft head | 1,928,586,464 bytes (1.80 GiB) | `62d56f8c3599cdc8299c33f05ce162053ca425027100b1edefb8ef8080f9069e` |

- Hugging Face revision is pinned to `649a2530021bdb01180685b5c223af1cac309688`.
- The MTP draft is verified by the target model, so it speeds up generation without lowering the target's output quality.
- The script verifies both exact byte sizes on every run and SHA-256 checksums after a fresh download (or whenever `VERIFY_SHA256=1`).

## Requirements

- Linux x86_64 with an NVIDIA driver and CUDA support for the Quadro RTX 8000 (`sm_75`).
- **64 GB+ host RAM** (practical minimum). The MoE experts are pinned in host RAM, so the launcher refuses to start if free RAM is insufficient.
- **~55.3 GB (51.5 GiB) free disk space** for the two GGUF files, plus ~1.2 GB for the prebuilt runtime (the portable build is ~0.75 GB). The portable fallback build uses roughly 1.2 GB of additional temporary disk space, removed after a successful build.
- `uvx` (from [uv](https://docs.astral.sh/uv/)), `curl`, `python3`, `stat`, `sha256sum`.
- Only if the portable fallback build is needed: `git`, CMake 3.21+, a C++ compiler, and the CUDA toolkit (`nvcc`, 12.4+). These are present on the reference host.
- No Hugging Face token is needed because the repository is public. If `HF_TOKEN` is set, `hf` picks it up automatically.

If `uvx` is missing:

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
```

## Quick start

```bash
./run.sh
```

On the first run the script:

1. Downloads the two GGUF files into `./models/` with `uvx --from huggingface_hub hf download` and verifies their sizes and SHA-256 checksums.
2. Installs the official prebuilt CUDA runtime (release archive SHA-256 verified by the upstream installer) into `./.chonk/`, unless `CHONK_BIN`, a `chonk` executable on `PATH`, or a working local runtime is already available. When installing locally, `run.sh` smoke-tests the prebuilt at startup; if it crashes on this CPU, `run.sh` automatically builds the portable runtime from the pinned upstream commit instead (several minutes; see [Upstream prebuilt caveat](#upstream-prebuilt-caveat)).
3. Starts `llama-server` through `chonk_launch.py` on `http://192.168.1.190:8000`.

On a fresh install on the reference host, step 2 falls back to the portable source build because the current v1.2.1 prebuilt uses AVX-512 instructions that this CPU lacks. Build progress is logged to `./.chonk/portable-build.log`.

Later runs skip the download and install steps and go straight to serving. Interrupted downloads resume when you re-run `./run.sh`.

To stop the server, press `Ctrl+C`.

### Examples

```bash
# Bind only to localhost on another port
BIND=127.0.0.1 PORT=8080 ./run.sh

# Use a model directory outside the project
MODEL_DIR=/mnt/models/nemochonk ./run.sh

# Re-hash both GGUF files before serving
VERIFY_SHA256=1 ./run.sh

# Use a smaller context for a larger VRAM expert cache and faster prefill
CTX_SIZE=32768 ./run.sh

# Pass chonk_launch.py options through (for example Jinja chat templates or sampling temperature)
./run.sh --jinja --temp 0.7

# After setup, print the resolved llama-server command and environment without launching it
./run.sh --print-cmd
```

## Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `BIND` | `192.168.1.190` | Address passed to `llama-server --host`. |
| `PORT` | `8000` | Port passed to `llama-server --port` (1–65535). |
| `MODEL_DIR` | `./models` | Directory checked for both GGUF files and used as `hf download --local-dir`. |
| `MODEL_ALIAS` | `NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4` | API model ID/name exposed through `LLAMA_ARG_ALIAS` instead of the full GGUF path. |
| `CTX_SIZE` | `1048576` | Context length passed to `chonk_launch.py --ctx` (the model's native 1M-token context). |
| `CHONK_BIN` | unset | Existing `chonk` executable to use instead of `PATH` lookup or auto-install. |
| `CHONK_HOME` | `./.chonk` | Local runtime root for the auto-installed prebuilt or portable build, its CLI shim, and logs. |
| `CHONK_VERSION` | `latest` | `chonk.cpp` release tag passed to the upstream installer for the prebuilt attempt. |
| `CHONK_INSTALLER_URL` | upstream `scripts/install.sh` on `main` | Override the installer URL (for mirrors or testing). |
| `CHONK_REPO_URL` | `https://github.com/V3sr/chonk.cpp.git` | Upstream git repository used for the portable fallback build. |
| `CHONK_SOURCE_REV` | `18c72893f4c44b520a93840b260b1ea29c7e1ce7` | Upstream commit built when the portable fallback is needed. |
| `CHONK_CUDA_ARCHS` | `75` | CUDA architecture for the portable build (`75` = RTX 8000; use `75;86` to also support the RTX A5000). |
| `HF_REVISION` | `649a2530021bdb01180685b5c223af1cac309688` | Pinned Hugging Face model revision. |
| `HF_TOKEN` | unset | Optional Hugging Face token; not required for this public repository. |
| `VERIFY_SHA256` | `0` | Set to `1` to SHA-256-verify both model files before every launch. |

Extra command-line arguments are forwarded to `chonk_launch.py`. Run `./run.sh --help` for a summary.

## GPU selection on this machine

`run.sh` always sets:

```bash
export CUDA_DEVICE_ORDER=FASTEST_FIRST
export CUDA_VISIBLE_DEVICES=1
```

and passes `--gpu-index 1 --vram-tier 48GB` to `chonk_launch.py`.

This matters on the reference dual-GPU host:

- `nvidia-smi` lists **GPU 0 as the 48 GB Quadro RTX 8000** and **GPU 1 as the 24 GB RTX A5000**.
- CUDA's `FASTEST_FIRST` ordering instead exposes the **A5000 as CUDA device 0** and the **RTX 8000 as CUDA device 1**, so `CUDA_VISIBLE_DEVICES=1` selects the RTX 8000.
- `chonk_launch.py` writes `CUDA_VISIBLE_DEVICES` from its `--gpu-index` argument, so both the exported variable and `--gpu-index 1` must stay in sync.
- The launcher's automatic VRAM detection would query `nvidia-smi --id=1`, which is the 24 GB A5000. Passing `--vram-tier 48GB` forces the correct RTX 8000 profile while CUDA still runs only on the RTX 8000.

No other CUDA device is visible to `llama-server`; the RTX A5000 is not used. Do not switch `CUDA_DEVICE_ORDER` to `PCI_BUS_ID`, because under that ordering device 1 is the A5000.

## Serving profile

With the forced 48 GB Linux tier, `chonk_launch.py` launches `llama-server` with its tuned defaults, including:

- `-ngl all -fit off -fa on`, Q8_0 K/V cache, 1,048,576-token context (`CTX_SIZE`), 4,096 batch/ubatch, one parallel slot.
- MoE expert cache with `--moe-cache-fit -fitt 2560 -cmoe -lm none`. At the default 1M context the fit calculation reserves ~6.8 GiB for context and ~27.5 GiB for compute buffers, leaving a ~4.1 GiB VRAM expert cache. Lowering `CTX_SIZE` (for example `32768`) shrinks the compute reservation and raises the cache to roughly 35 GiB, which improves prefill speed.
- MTP-2 speculative decoding (`--spec-type draft-mtp`, depth 2, draft ubatch 512, greedy drafting).
- Greedy sampling (`--temp 0`, seed `35028`) and CPU threads set to physical cores available to the process.
- `LLAMA_CHONK_MOE_PREFETCH=1`, compact GDP3 state, and the other NemoChonk defaults from the upstream launcher.

The model is a reasoning model: responses may contain a separate `reasoning_content` field in addition to `content`.

## API

Once the server reports healthy (model loading can take a while on first start):

```bash
curl http://192.168.1.190:8000/health
curl http://192.168.1.190:8000/v1/models
```

`run.sh` exports `LLAMA_ARG_ALIAS="${MODEL_ALIAS}"`, so `/v1/models` reports `NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4` as the model ID instead of the full GGUF path. Override it with `MODEL_ALIAS=my-model ./run.sh`.

Chat completion:

```bash
curl -s http://192.168.1.190:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4",
    "messages": [
      {"role": "user", "content": "Explain MoE expert offloading in two sentences."}
    ],
    "max_tokens": 256
  }'
```

If you changed `BIND` to `0.0.0.0`, connect through `127.0.0.1` or the machine's LAN address instead.

## Security

The default `BIND=192.168.1.190` exposes `llama-server` to your local network **without authentication**. Anyone who can reach that address and port can submit inference requests. Use `BIND=127.0.0.1`, a firewall, or an authenticating reverse proxy if you do not want LAN access. This wrapper does not configure an API key.

## Updating or removing local installs

- **Upgrade chonk.cpp:** remove `./.chonk` and re-run `./run.sh` (optionally with `CHONK_VERSION=<tag>`). If the current prebuilt still crashes on this CPU, the portable source build is selected again automatically.
- **Use a system install instead:** install chonk.cpp with its [upstream instructions](https://github.com/V3sr/chonk.cpp#installation), make sure `chonk` is on `PATH` or set `CHONK_BIN`, and re-run. A caller-supplied `chonk` is used as-is and is not smoke-tested or rebuilt.
- **Free disk space:** remove `./models` and `./.chonk`; both are ignored by git.
- **Logs:** `./.chonk/smoke-test.log` holds the latest startup smoke-test output and `./.chonk/portable-build.log` holds the latest portable build and ISA-verification log.

### Upstream prebuilt caveat

Upstream [issue #6](https://github.com/V3sr/chonk.cpp/issues/6) reports that the current prebuilt Linux CUDA release (`v1.2.1`) was compiled with native CPU flags, leaking host-only instructions (AVX-512, opmask, VBMI) into `libggml-cpu.so`. On CPUs without AVX-512, including this host's Intel i9-14900K, the prebuilt `llama-server` dies with `SIGILL` during startup. The fix is on `main` in commit `18c7289` and is expected in the next prebuilt release.

`run.sh` handles this automatically:

1. After installing the official prebuilt, it starts `llama-server` against a deliberately nonexistent model path. A compatible build exits cleanly with a non-zero error; a crash (exit code from a signal such as `SIGILL`) or hang is treated as incompatible.
2. On failure, it fetches the pinned upstream commit `18c72893f4c44b520a93840b260b1ea29c7e1ce7` and builds with `./scripts/build_linux_cuda.sh --portable --v1.2 --bundle-cuda-libs --cuda-archs 75`.
3. The staged bundle is checked with upstream's `verify_linux_bundle_isa.py`, smoke-tested again, and atomically swapped into `./.chonk/runtime` with a local CLI shim.

If the build toolchain (`git`, CMake, C++ compiler, `nvcc`) is unavailable, `run.sh` stops with an error pointing to the build log instead of launching a broken server.

## Why a dedicated wrapper?

- Fixes the GPU/tier mismatch between `nvidia-smi` indexing and CUDA device ordering on this host.
- Works around the upstream v1.2.1 prebuilt's AVX-512 startup crash by smoke-testing and automatically building a portable runtime.
- Pins the Q8_0-MXFP4 target and MTP-2 draft so the launch recipe cannot silently drift to another quant.
- Keeps the 51.5 GiB model download and local runtime out of git via `.gitignore`.

## Attribution and licenses

- [`chonk.cpp`](https://github.com/V3sr/chonk.cpp) is MIT-licensed.
- The GGUF weights are a derivative of `mistralai/NemoChonk-Nano-95B-A7B-Preview` and are distributed under the **Mistral 5 Ecosystem Open-Weight License**. Review the model repository's `LICENSE.md` before downloading or using the weights.
- Model files are served from [`V3sr/NemoChonk-Nano-95B-A7B-chonk-GGUF`](https://huggingface.co/V3sr/NemoChonk-Nano-95B-A7B-chonk-GGUF).

## License

Released under the **MIT + NO CLAUDE License (`MITNC-1.0`, `LicenseRef-MITNC-1.0`)** — see [`LICENSE`](LICENSE). Permissive MIT-style rights (use, copy, modify, merge, publish, distribute, sublicense, and/or sell, including commercial and research use) are granted to everyone except Excluded Parties as defined in Section 2 of [`LICENSE`](LICENSE).
