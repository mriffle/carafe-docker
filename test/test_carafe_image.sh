#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
carafe_version=""
image_tag=""
build_args=()
gpu_variant=false
run_on_gpu=true

print_usage() {
    cat <<'EOF'
Usage: ./test/test_carafe_image.sh <carafe-version> [--gpu [--no-gpu-run]] [--push] [--latest-tag] [--build-log <path>]

Builds the Carafe image and runs in-container tests as a non-root UID:
- a structural smoke test: Python environment, Java settings, file permissions,
  baked-in models, and the packaged Carafe JAR's -h output
- an end-to-end run with no GPU exposed and networking disabled: Carafe builds a
  spectral library from test/tiny.fasta using the pretrained models, on CPU

Options:
  --gpu          Build and test the GPU variant of the image (<version>-gpu) instead
                 of the default CPU-only image. In addition to the tests above (which
                 confirm the GPU image still works on a host without a GPU), this runs
                 the end-to-end test a second time on a GPU and fails unless Carafe
                 reports that it used the GPU. Requires an NVIDIA GPU usable by Docker.
  --no-gpu-run   With --gpu: skip the on-GPU end-to-end run, for hosts without a GPU.
                 GPU execution is then NOT tested.

Any `--push`, `--latest-tag`, or `--build-log <path>` options are forwarded to `./build.sh`.
EOF
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --gpu)
            gpu_variant=true
            build_args+=("$1")
            ;;
        --no-gpu-run)
            run_on_gpu=false
            ;;
        --push|--latest-tag)
            build_args+=("$1")
            ;;
        --build-log)
            if [[ "$#" -lt 2 ]]; then
                echo "--build-log requires a path argument." >&2
                print_usage
                exit 1
            fi
            build_args+=("$1" "$2")
            shift
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        -*)
            echo "Unknown option: $1" >&2
            print_usage
            exit 1
            ;;
        *)
            if [[ -n "${carafe_version}" ]]; then
                echo "Carafe version already set to ${carafe_version}; unexpected extra argument: $1" >&2
                print_usage
                exit 1
            fi
            carafe_version="$1"
            build_args=("${carafe_version}" "${build_args[@]}")
            ;;
    esac
    shift
done

if [[ -z "${carafe_version}" ]]; then
    print_usage
    exit 1
fi

if [[ "${gpu_variant}" != true && "${run_on_gpu}" != true ]]; then
    echo "--no-gpu-run only applies together with --gpu." >&2
    print_usage
    exit 1
fi

(
    cd "${repo_root}"
    ./build.sh "${build_args[@]}"
)

if [[ "${gpu_variant}" == true ]]; then
    image_tag="mriffle/carafe:${carafe_version}-gpu"
    expected_torch_variant="cu121"
else
    image_tag="mriffle/carafe:${carafe_version}"
    expected_torch_variant="cpu"
fi

docker run --rm --entrypoint /bin/bash --user 12345:12345 \
    -e EXPECTED_TORCH_VARIANT="${expected_torch_variant}" \
    "${image_tag}" -lc '
    set -euo pipefail

    test ! -d /opt/conda
    command -v python >/dev/null 2>&1
    command -v python3 >/dev/null 2>&1
    test -z "${CONDA_DEFAULT_ENV:-}"
    test -x /opt/carafe-home/.carafe/.venv/bin/python3

    resolved_python="$(readlink -f /opt/carafe-home/.carafe/.venv/bin/python3)"
    case "${resolved_python}" in
        /opt/carafe-home/*) ;;
        *)
            echo "Expected Carafe venv python to resolve inside /opt/carafe-home, got: ${resolved_python}" >&2
            exit 1
            ;;
    esac

    python -c "import sys, torch; print(sys.executable); print(torch.__version__)" > /tmp/python-check.txt
    grep -q "^/opt/carafe-home/.carafe/.venv/bin/python" /tmp/python-check.txt

    # The image carries the PyTorch build it claims to (CPU-only or CUDA).
    test "${CARAFE_TORCH_VARIANT:-}" = "${EXPECTED_TORCH_VARIANT}"
    if ! grep -q -- "+${EXPECTED_TORCH_VARIANT}\$" /tmp/python-check.txt; then
        echo "Expected a +${EXPECTED_TORCH_VARIANT} PyTorch build, found:" >&2
        cat /tmp/python-check.txt >&2
        exit 1
    fi

    test "${JAVA_TOOL_OPTIONS:-}" = "-Duser.home=/opt/carafe-home"
    java -XshowSettings:properties -version > /tmp/java-settings.txt 2>&1
    grep -q "user.home = /opt/carafe-home" /tmp/java-settings.txt

    # Install-time tooling and caches must not ship in the image.
    test ! -e /opt/carafe-home/.cache
    test ! -e /opt/carafe-home/.carafe/uv
    if [[ -n "$(find /opt/carafe-home -type f -name "*.js.map" -print -quit)" ]]; then
        echo "JavaScript source maps were not removed from /opt/carafe-home" >&2
        exit 1
    fi

    # The stand-in nvidia-smi used to steer the installer must stay in the builder
    # stage. At runtime nvidia-smi is supplied by the NVIDIA container runtime.
    if command -v nvidia-smi >/dev/null 2>&1; then
        echo "nvidia-smi is present in the image without a GPU being exposed" >&2
        exit 1
    fi

    # The record of installed Python packages is present.
    test -s /opt/carafe-home/python-packages.txt

    # The pretrained models are baked in at the location Carafe falls back to.
    test -s /data/peptdeep/pretrained_models/pretrained_models.zip

    # The Carafe distribution is readable but not writable by an arbitrary UID.
    if touch "/opt/carafe/carafe-'"${carafe_version}"'/.write-test" 2>/dev/null; then
        echo "/opt/carafe is writable by a non-root user" >&2
        exit 1
    fi

    # The Hugging Face cache location is usable by an arbitrary UID.
    mkdir -p "${HF_HOME}"
    touch "${HF_HOME}/.write-test"

    jar_path="/opt/carafe/carafe-'"${carafe_version}"'/carafe-'"${carafe_version}"'.jar"
    if [[ ! -f "${jar_path}" ]]; then
        echo "Expected Carafe JAR was not found at ${jar_path}" >&2
        exit 1
    fi

    java -Djava.awt.headless=true -jar "${jar_path}" -h > /tmp/carafe-help.txt 2>&1

    grep -qi "usage:" /tmp/carafe-help.txt
    grep -q -- "-db" /tmp/carafe-help.txt
'

echo "Structural smoke test passed."

# End-to-end run: build a spectral library from a tiny synthetic FASTA using the
# pretrained models only (no DIA data). Networking is disabled, so the run only
# succeeds if the Python environment and the models are fully baked into the image.
#
# Carafe is left on its default device setting ("gpu"), which makes it probe for a
# usable GPU and fall back to CPU when there is none. The first argument states
# which of the two must happen: "cpu" or "gpu". Any further arguments are passed
# to `docker run` (for example `--gpus all`).
run_end_to_end() {
    local expected_device="$1"
    shift

    docker run --rm --network none --user 12345:12345 "$@" \
        -e EXPECTED_DEVICE="${expected_device}" \
        -v "${repo_root}/test/tiny.fasta:/input/tiny.fasta:ro" \
        "${image_tag}" \
        /bin/bash -c '
        set -euo pipefail

        out_dir=/tmp/carafe-out
        log=/tmp/carafe-run.log
        library="${out_dir}/carafe_spectral_library.tsv"

        if ! java -Djava.awt.headless=true \
            -jar "/opt/carafe/carafe-${CARAFE_VERSION}/carafe-${CARAFE_VERSION}.jar" \
            -db /input/tiny.fasta \
            -o "${out_dir}" \
            -mode general \
            -enzyme 2 -miss_c 1 -fixMod 1 -varMod 0 -maxVar 1 \
            -minLength 7 -maxLength 35 -min_pep_mz 400 -max_pep_mz 1000 -min_mz 200 \
            -lf_type diann -lf_top_n_frag 20 -lf_frag_n_min 2 \
            -nce 27 -ms_instrument Lumos -seed 2000 \
            > "${log}" 2>&1; then
            echo "Carafe end-to-end run failed. Last lines of output:" >&2
            tail -n 60 "${log}" >&2
            exit 1
        fi

        if [[ ! -s "${library}" ]]; then
            echo "Carafe finished but did not produce ${library}. Last lines of output:" >&2
            tail -n 60 "${log}" >&2
            exit 1
        fi

        # The checks below match text that Carafe prints. Revisit them if a new
        # release rewords these messages.

        # Carafe exits 0 and still writes a library when it cannot load the pretrained
        # models (it falls back to untrained models), so exit status and output alone
        # do not prove the models were used. Check the log for where they came from.
        if grep -qE "No pretrained models found|Pretrained models not found|Downloading model failed" "${log}"; then
            echo "Carafe could not load the baked-in pretrained models. Matching output:" >&2
            grep -E "pretrained|Pretrained|Downloading model" "${log}" >&2
            exit 1
        fi

        if ! grep -q "/data/peptdeep/pretrained_models/pretrained_models.zip" "${log}"; then
            echo "Carafe did not report loading models from /data/peptdeep. Last lines of output:" >&2
            tail -n 60 "${log}" >&2
            exit 1
        fi

        # Carafe also falls back from GPU to CPU without failing, so confirm which
        # device it actually used.
        case "${EXPECTED_DEVICE}" in
            gpu) device_message="GPU is enabled!" ;;
            cpu) device_message="GPU is not available! Use CPU instead." ;;
            *) echo "Unknown expected device: ${EXPECTED_DEVICE}" >&2; exit 1 ;;
        esac
        if ! grep -qF "${device_message}" "${log}"; then
            echo "Expected Carafe to run on ${EXPECTED_DEVICE} and print \"${device_message}\". Device-related output:" >&2
            grep -iE "gpu|cuda" "${log}" >&2 || echo "(none)" >&2
            exit 1
        fi

        library_rows="$(($(wc -l < "${library}") - 1))"
        if (( library_rows < 1000 )); then
            echo "Spectral library has only ${library_rows} rows; expected at least 1000." >&2
            exit 1
        fi

        echo "End-to-end run on ${EXPECTED_DEVICE} passed: spectral library has ${library_rows} rows."
    '
}

# No GPU exposed: this is what a host without a GPU sees, for either image variant.
run_end_to_end cpu

if [[ "${gpu_variant}" == true ]]; then
    if [[ "${run_on_gpu}" == true ]]; then
        if ! docker run --rm --gpus all --entrypoint /bin/bash "${image_tag}" -c 'nvidia-smi >/dev/null 2>&1'; then
            echo "Docker could not expose an NVIDIA GPU to the container on this host." >&2
            echo "Use --no-gpu-run to skip the on-GPU test (GPU execution will then not be tested)." >&2
            exit 1
        fi
        run_end_to_end gpu --gpus all
    else
        echo "WARNING: --no-gpu-run was given. GPU execution was NOT tested."
    fi
fi
