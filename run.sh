#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# Fixed best-quality upstream recipe: Q8_0 trunk + native MXFP4 experts, plus the
# compressed MTP-2 speculative draft used by chonk.cpp's verified launch recipe.
HF_REPO="V3sr/NemoChonk-Nano-95B-A7B-chonk-GGUF"
HF_REVISION="${HF_REVISION:-649a2530021bdb01180685b5c223af1cac309688}"
TARGET_FILE="NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4.gguf"
DRAFT_FILE="mtp-NemoChonk-Nano-Q3Kout-Q2Kexp.gguf"
TARGET_SIZE=53382838528
DRAFT_SIZE=1928586464
TARGET_SHA256="e79d2191f53f239f8e136d73a755d0cec24f28c12bf636005b4f5465d9cd474a"
DRAFT_SHA256="62d56f8c3599cdc8299c33f05ce162053ca425027100b1edefb8ef8080f9069e"

MODEL_DIR="${MODEL_DIR:-${SCRIPT_DIR}/models}"
MODEL_ALIAS="${MODEL_ALIAS:-NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4}"
CTX_SIZE="${CTX_SIZE:-1048576}"
BIND="${BIND:-192.168.1.190}"
PORT="${PORT:-8000}"

CHONK_HOME="${CHONK_HOME:-${SCRIPT_DIR}/.chonk}"
CHONK_VERSION="${CHONK_VERSION:-latest}"
CHONK_INSTALLER_URL="${CHONK_INSTALLER_URL:-https://raw.githubusercontent.com/V3sr/chonk.cpp/main/scripts/install.sh}"
CHONK_REPO_URL="${CHONK_REPO_URL:-https://github.com/V3sr/chonk.cpp.git}"
# Upstream commit containing the --portable CPU-baseline fix (issue #6).
CHONK_SOURCE_REV="${CHONK_SOURCE_REV:-18c72893f4c44b520a93840b260b1ea29c7e1ce7}"
CHONK_CUDA_ARCHS="${CHONK_CUDA_ARCHS:-75}"
VERIFY_SHA256="${VERIFY_SHA256:-0}"

# Use CUDA's default FASTEST_FIRST ordering, where the RTX 8000 is CUDA device 1
# on the reference dual-GPU host (CUDA device 0 is the A5000; nvidia-smi lists
# the RTX 8000 as GPU 0). The launcher is also given an explicit 48GB tier so
# its nvidia-smi-based autodetection cannot select the other GPU's 24GB profile.
export CUDA_DEVICE_ORDER=FASTEST_FIRST
export CUDA_VISIBLE_DEVICES=1

# llama-server otherwise uses the full --model path as the API model name.
# chonk_launch.py has no --alias flag but passes inherited LLAMA_ARG_ALIAS to
# llama-server, keeping the public model ID short.
export LLAMA_ARG_ALIAS="${MODEL_ALIAS}"

log() {
  printf '[run.sh] %s\n' "$*" >&2
}

die() {
  printf '[run.sh] error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<EOF
Usage: ./run.sh [chonk.cpp launcher options]

Checks for the Q8_0-MXFP4 target and MTP-2 draft in MODEL_DIR, downloads them
with uvx/hf if missing, installs the official prebuilt CUDA chonk.cpp runtime
into CHONK_HOME on first run if chonk is not available, and serves the model.

If the prebuilt runtime crashes during startup on this CPU, run.sh builds a
portable runtime from source instead (requires git, CMake, a C++ compiler and
the CUDA toolkit with nvcc; takes several minutes).

Environment:
  BIND                 Bind address (default: 192.168.1.190)
  PORT                 Listen port (default: 8000)
  MODEL_DIR            Directory for the two GGUF files (default: ./models)
  MODEL_ALIAS          API model ID/alias (default: NemoChonk-Nano-95B-A7B-Preview-Q8_0-MXFP4)
  CTX_SIZE             Context length (default: 1048576)
  CHONK_BIN            Existing chonk executable to use instead of auto-install
  CHONK_HOME           Local chonk.cpp runtime directory (default: ./.chonk)
  CHONK_VERSION        chonk.cpp release tag for prebuilt install (default: latest)
  CHONK_INSTALLER_URL  Override the upstream install.sh URL
  CHONK_REPO_URL       chonk.cpp git URL for portable source builds
  CHONK_SOURCE_REV     chonk.cpp git commit for portable source builds
  CHONK_CUDA_ARCHS     CUDA arch for portable builds (default: 75 = RTX 8000)
  HF_REVISION          Pinned Hugging Face model revision
  HF_TOKEN             Optional Hugging Face token (the repository is public)
  VERIFY_SHA256=1      Re-hash both GGUF files before serving

CUDA is forced to device 1 with the 48GB Quadro RTX 8000 profile. Extra arguments
supported by chonk_launch.py (for example --jinja, --temp 0.7, --ctx 8192)
are passed through. Use --print-cmd to inspect the resolved launch command.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ ! "${PORT}" =~ ^[0-9]{1,5}$ ]] || (( 10#${PORT} < 1 || 10#${PORT} > 65535 )); then
  die "PORT must be an integer between 1 and 65535 (got '${PORT}')"
fi
PORT="$((10#${PORT}))"

has_expected_size() {
  local path="$1" expected="$2"
  [[ -f "${path}" ]] && [[ "$(stat -c '%s' -- "${path}")" == "${expected}" ]]
}

model_files_ok() {
  has_expected_size "${MODEL_DIR}/${TARGET_FILE}" "${TARGET_SIZE}" \
    && has_expected_size "${MODEL_DIR}/${DRAFT_FILE}" "${DRAFT_SIZE}"
}

check_disk_space() {
  local need_bytes=0 avail_kib need_gib avail_gib

  if ! has_expected_size "${MODEL_DIR}/${TARGET_FILE}" "${TARGET_SIZE}"; then
    need_bytes=$((need_bytes + TARGET_SIZE))
  fi
  if ! has_expected_size "${MODEL_DIR}/${DRAFT_FILE}" "${DRAFT_SIZE}"; then
    need_bytes=$((need_bytes + DRAFT_SIZE))
  fi
  # Leave room for Hugging Face download metadata/incomplete-file staging.
  need_bytes=$((need_bytes + 2 * 1024 * 1024 * 1024))

  if avail_kib="$(df -Pk -- "${MODEL_DIR}" 2>/dev/null | awk 'NR == 2 { print $4 }')" \
    && [[ "${avail_kib}" =~ ^[0-9]+$ ]]; then
    if (( avail_kib * 1024 < need_bytes )); then
      need_gib=$(( (need_bytes + 1024 * 1024 * 1024 - 1) / (1024 * 1024 * 1024) ))
      avail_gib=$(( avail_kib / 1024 / 1024 ))
      die "not enough free disk space in ${MODEL_DIR}: need at least ${need_gib} GiB (including 2 GiB headroom), have ${avail_gib} GiB"
    fi
  fi
}

check_sha256() {
  local path="$1" expected="$2" actual
  log "verifying SHA-256 of $(basename -- "${path}") (this can take a minute)..."
  actual="$(sha256sum -- "${path}" | awk '{ print $1 }')"
  if [[ "${actual}" != "${expected}" ]]; then
    die "SHA-256 mismatch for ${path}: expected ${expected}, got ${actual}. Remove the file and re-run ./run.sh."
  fi
}

report_model_files() {
  local path
  for path in "${MODEL_DIR}/${TARGET_FILE}" "${MODEL_DIR}/${DRAFT_FILE}"; do
    if [[ -f "${path}" ]]; then
      log "  $(basename -- "${path}"): $(stat -c '%s' -- "${path}") bytes"
    else
      log "  $(basename -- "${path}"): missing"
    fi
  done
}

ensure_model() {
  local downloaded=0

  if ! model_files_ok; then
    command -v uvx >/dev/null 2>&1 \
      || die "uvx is required to download the model but was not found on PATH (install uv: https://docs.astral.sh/uv/)"
    mkdir -p -- "${MODEL_DIR}"
    check_disk_space
    log "model is missing or incomplete in ${MODEL_DIR}; downloading Q8_0-MXFP4 recipe with uvx/hf..."
    if ! uvx --from huggingface_hub hf download \
      "${HF_REPO}" \
      "${TARGET_FILE}" \
      "${DRAFT_FILE}" \
      --revision "${HF_REVISION}" \
      --local-dir "${MODEL_DIR}"; then
      die "model download failed; re-run ./run.sh to resume"
    fi
    downloaded=1
  fi

  if ! model_files_ok; then
    log "model files in ${MODEL_DIR} do not match the expected byte sizes:"
    report_model_files
    die "model verification failed; re-run ./run.sh to resume the download"
  fi

  if (( downloaded == 1 )) || [[ "${VERIFY_SHA256}" == "1" ]]; then
    command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required for model verification"
    check_sha256 "${MODEL_DIR}/${TARGET_FILE}" "${TARGET_SHA256}"
    check_sha256 "${MODEL_DIR}/${DRAFT_FILE}" "${DRAFT_SHA256}"
  fi

  log "model ready in ${MODEL_DIR} (Q8_0-MXFP4 target + MTP-2 draft)"
}

install_chonk_prebuilt() {
  local installer

  command -v curl >/dev/null 2>&1 || die "curl is required to install the chonk.cpp runtime"
  installer="$(mktemp)"
  log "chonk not found; installing official prebuilt CUDA runtime (${CHONK_VERSION}) into ${CHONK_HOME}..."
  if ! curl -fsSL --retry 3 --connect-timeout 20 "${CHONK_INSTALLER_URL}" -o "${installer}"; then
    rm -f -- "${installer}"
    die "failed to download the chonk.cpp installer from ${CHONK_INSTALLER_URL}"
  fi
  if ! bash "${installer}" \
    --backend cuda \
    --version "${CHONK_VERSION}" \
    --install-dir "${CHONK_HOME}/runtime" \
    --bin-dir "${CHONK_HOME}/bin"; then
    rm -f -- "${installer}"
    die "chonk.cpp runtime installation failed"
  fi
  rm -f -- "${installer}"

  if [[ ! -x "${CHONK_HOME}/bin/chonk" || ! -x "${CHONK_HOME}/runtime/bin/llama-server" ]]; then
    die "chonk.cpp installer completed but the runtime or ${CHONK_HOME}/bin/chonk is missing"
  fi
}

# Start llama-server just far enough to exercise CPU initialization. A missing
# model should produce a clean non-zero exit; a crash (rc >= 128, e.g. SIGILL
# from host-only AVX-512 instructions in the v1.2.1 prebuilt) or a hang fails.
runtime_smoke_test() {
  local bin_dir="$1" rc smoke_log="${CHONK_HOME}/smoke-test.log"
  local -a timeout_cmd=()

  mkdir -p -- "${CHONK_HOME}"
  if command -v timeout >/dev/null 2>&1; then
    timeout_cmd=(timeout 30)
  fi

  set +e
  LD_LIBRARY_PATH="${bin_dir}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
    CUDA_VISIBLE_DEVICES="" \
    "${timeout_cmd[@]}" "${bin_dir}/llama-server" \
    -m "${bin_dir}/.run-sh-smoke-missing.gguf" \
    --host 127.0.0.1 --port 65530 -t 2 >"${smoke_log}" 2>&1
  rc=$?
  set -e

  (( rc >= 1 && rc < 124 ))
}

# Build chonk.cpp from the pinned upstream commit with the portable AVX2/FMA
# CPU baseline (upstream issue #6) and stage it as a relocatable bundle with the
# same layout as the official runtime.
install_chonk_portable() {
  local src="${CHONK_HOME}/source"
  local stage="${CHONK_HOME}/runtime.stage.$$"
  local backup="${CHONK_HOME}/runtime.bak.$$"
  local runtime_dir="${CHONK_HOME}/runtime"
  local shim_dir="${CHONK_HOME}/bin"
  local shim_path="${shim_dir}/chonk"
  local shim_tmp="${shim_dir}/.chonk.tmp.$$"
  local build_log="${CHONK_HOME}/portable-build.log"
  local nvcc_bin="" nvcc_dir="" cuda_root python_bin bin build_bin broken

  command -v git >/dev/null 2>&1 || die "git is required to build the portable chonk.cpp runtime"
  command -v cmake >/dev/null 2>&1 || die "CMake is required to build the portable chonk.cpp runtime"
  if ! command -v g++ >/dev/null 2>&1 && ! command -v c++ >/dev/null 2>&1; then
    die "a C++ compiler (g++ or c++) is required to build the portable chonk.cpp runtime"
  fi
  python_bin="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
  [[ -n "${python_bin}" ]] || die "python3 is required to run chonk_launch.py"

  if [[ -n "${CUDACXX:-}" && -x "${CUDACXX}" ]]; then
    nvcc_bin="${CUDACXX}"
  elif [[ -x /usr/local/cuda/bin/nvcc ]]; then
    nvcc_bin="/usr/local/cuda/bin/nvcc"
  elif command -v nvcc >/dev/null 2>&1; then
    nvcc_bin="$(command -v nvcc)"
  else
    die "nvcc is required to build the portable chonk.cpp runtime (install the CUDA toolkit, 12.4+)"
  fi
  nvcc_dir="$(dirname -- "${nvcc_bin}")"
  cuda_root="$(cd -- "${nvcc_dir}/.." && pwd)"

  mkdir -p -- "${CHONK_HOME}" "${shim_dir}"
  rm -rf -- "${src}" "${stage}" "${backup}" "${shim_tmp}"

  log "building portable chonk.cpp (${CHONK_SOURCE_REV:0:12}, sm_${CHONK_CUDA_ARCHS}) from source..."
  log "this takes several minutes; build log: ${build_log}"

  if ! (
    set -euo pipefail
    export CUDACXX="${nvcc_bin}"
    export CUDAToolkit_ROOT="${CUDAToolkit_ROOT:-${cuda_root}}"
    export PATH="${nvcc_dir}:${PATH}"
    git init -q -- "${src}"
    git -C "${src}" remote add origin "${CHONK_REPO_URL}"
    git -C "${src}" fetch -q --depth 1 origin "${CHONK_SOURCE_REV}"
    git -C "${src}" checkout -q --detach FETCH_HEAD
    cd -- "${src}"
    ./scripts/build_linux_cuda.sh --portable --v1.2 --bundle-cuda-libs --cuda-archs "${CHONK_CUDA_ARCHS}"
  ) >"${build_log}" 2>&1; then
    tail -n 30 -- "${build_log}" >&2 || true
    rm -rf -- "${src}" "${stage}"
    die "portable chonk.cpp build failed; see ${build_log}"
  fi

  build_bin="${src}/llama_src/build/bin"
  mkdir -p -- "${stage}/bin" "${stage}/scripts"
  for bin in llama-server llama-cli llama-perplexity; do
    if [[ ! -x "${build_bin}/${bin}" ]]; then
      rm -rf -- "${src}" "${stage}"
      die "portable build did not produce ${bin}; see ${build_log}"
    fi
    cp -L -- "${build_bin}/${bin}" "${stage}/bin/${bin}"
    chmod +x -- "${stage}/bin/${bin}"
  done
  find "${build_bin}" -maxdepth 1 \( -type f -o -type l \) -name 'lib*.so*' \
    -exec cp -a {} "${stage}/bin/" \;
  cp -- "${src}/chonk_launch.py" "${stage}/chonk_launch.py"
  cp -- "${src}/scripts/run_chonk.sh" "${stage}/scripts/run_chonk.sh"
  chmod +x -- "${stage}/scripts/run_chonk.sh"
  {
    printf 'chonk.cpp portable source build\n'
    printf 'revision=%s\n' "${CHONK_SOURCE_REV}"
    printf 'backend=cuda\n'
    printf 'cuda_archs=%s\n' "${CHONK_CUDA_ARCHS}"
    printf 'cpu_isa=x86-64-avx2-fma\n'
  } > "${stage}/PORTABLE_BUILD.txt"

  broken="$(find "${stage}/bin" -xtype l -print -quit)"
  if [[ -n "${broken}" ]]; then
    rm -rf -- "${src}" "${stage}"
    die "portable runtime staging has a broken symlink: ${broken}"
  fi

  if [[ -f "${src}/scripts/verify_linux_bundle_isa.py" ]] && command -v objdump >/dev/null 2>&1; then
    if ! "${python_bin}" "${src}/scripts/verify_linux_bundle_isa.py" "${stage}" >>"${build_log}" 2>&1; then
      tail -n 15 -- "${build_log}" >&2 || true
      rm -rf -- "${src}" "${stage}"
      die "portable runtime failed the upstream ISA verification; see ${build_log}"
    fi
  fi

  if ! runtime_smoke_test "${stage}/bin"; then
    tail -n 20 -- "${CHONK_HOME}/smoke-test.log" >&2 || true
    rm -rf -- "${src}" "${stage}"
    die "portable runtime failed the startup smoke test; see ${CHONK_HOME}/smoke-test.log"
  fi
  : > "${stage}/.runsh-smoke-ok"

  cat > "${shim_tmp}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="\$(cd -- "\$(dirname -- "\${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="\$(cd -- "\${SCRIPT_DIR}/../runtime" && pwd)"
export LD_LIBRARY_PATH="\${INSTALL_DIR}/bin\${LD_LIBRARY_PATH:+:\${LD_LIBRARY_PATH}}"
exec $(printf '%q' "${python_bin}") -B "\${INSTALL_DIR}/chonk_launch.py" --bin-dir "\${INSTALL_DIR}/bin" --backend cuda "\$@"
EOF
  chmod +x -- "${shim_tmp}"

  if [[ -d "${runtime_dir}" ]]; then
    mv -- "${runtime_dir}" "${backup}"
  fi
  if ! mv -- "${stage}" "${runtime_dir}" || ! mv -f -- "${shim_tmp}" "${shim_path}"; then
    rm -rf -- "${runtime_dir}" "${shim_tmp}"
    if [[ -d "${backup}" ]]; then
      mv -- "${backup}" "${runtime_dir}" || true
    fi
    rm -rf -- "${src}"
    die "failed to install portable chonk.cpp runtime into ${CHONK_HOME}"
  fi
  rm -rf -- "${backup}" "${src}"
  log "portable chonk.cpp runtime installed in ${runtime_dir}"
}

ensure_local_chonk() {
  local runtime_dir="${CHONK_HOME}/runtime"
  local shim_path="${CHONK_HOME}/bin/chonk"

  if [[ ! -x "${shim_path}" || ! -x "${runtime_dir}/bin/llama-server" ]]; then
    install_chonk_prebuilt
    if runtime_smoke_test "${runtime_dir}/bin"; then
      : > "${runtime_dir}/.runsh-smoke-ok"
      log "installed prebuilt chonk.cpp runtime in ${runtime_dir}"
      CHONK_CMD="${shim_path}"
      return 0
    fi
    log "official prebuilt chonk.cpp runtime crashed during startup on this CPU (upstream issue #6)"
    install_chonk_portable
    CHONK_CMD="${shim_path}"
    return 0
  fi

  if [[ -f "${runtime_dir}/.runsh-smoke-ok" ]]; then
    CHONK_CMD="${shim_path}"
    return 0
  fi

  log "checking existing chonk.cpp runtime at ${runtime_dir}..."
  if runtime_smoke_test "${runtime_dir}/bin"; then
    : > "${runtime_dir}/.runsh-smoke-ok" 2>/dev/null || true
    CHONK_CMD="${shim_path}"
    return 0
  fi

  log "existing local chonk.cpp runtime crashed during startup on this CPU (upstream issue #6)"
  install_chonk_portable
  CHONK_CMD="${shim_path}"
}

CHONK_CMD=""
resolve_chonk() {
  local candidate

  if [[ -n "${CHONK_BIN:-}" ]]; then
    candidate="$(command -v -- "${CHONK_BIN}" 2>/dev/null || true)"
    [[ -n "${candidate}" ]] || die "CHONK_BIN is not an executable command: ${CHONK_BIN}"
    CHONK_CMD="${candidate}"
    return 0
  fi

  if candidate="$(command -v chonk 2>/dev/null)"; then
    CHONK_CMD="${candidate}"
    return 0
  fi

  ensure_local_chonk
}

ensure_model
resolve_chonk

log "serving via ${CHONK_CMD} on ${BIND}:${PORT} (model alias: ${MODEL_ALIAS}; context ${CTX_SIZE}; CUDA_VISIBLE_DEVICES=${CUDA_VISIBLE_DEVICES}, 48GB tier)"
exec "${CHONK_CMD}" \
  --model "${MODEL_DIR}/${TARGET_FILE}" \
  --draft "${MODEL_DIR}/${DRAFT_FILE}" \
  --host "${BIND}" \
  --port "${PORT}" \
  --ctx "${CTX_SIZE}" \
  --gpu-index 1 \
  --vram-tier 48GB \
  "$@"
