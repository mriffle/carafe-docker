#!/usr/bin/env bash

set -euo pipefail

# Docker image names
image_names=("mriffle/carafe" "quay.io/protio/carafe")

# Build options
carafe_version=""
push=false
tag_latest=false
build_log=""

# PyTorch build installed into the image, and the suffix appended to image tags.
# The default is the slim CPU-only image; --gpu selects the CUDA build.
torch_variant="cpu"
tag_suffix=""
gpu_torch_variant="cu121"
gpu_tag_suffix="-gpu"

# Fully qualified image tags to build and optionally push; filled by collect_tags.
image_tags=()

print_usage() {
    cat <<'EOF'
Usage: ./build.sh <carafe-version> [--gpu] [--push] [--latest-tag] [--build-log <path>]

Arguments:
  <carafe-version>  Carafe release version, for example: 2.2.0

Options:
  --gpu             Build the GPU variant (CUDA PyTorch, several GB larger) instead of
                    the default CPU-only image. Tags get a "-gpu" suffix: <version>-gpu
  --push            Push images after building
  --latest-tag      Also tag and optionally push the images as :latest
                    (:latest-gpu with --gpu)
  --build-log       Write docker build output to the specified log file
  -h, --help        Show this help message

Examples:
  ./build.sh 2.2.0
  ./build.sh 2.2.0 --push
  ./build.sh 2.2.0 --push --latest-tag
  ./build.sh 2.2.0 --build-log /tmp/carafe-build.log
  ./build.sh 2.2.0 --gpu
EOF
}

collect_tags() {
    local name
    image_tags=()
    for name in "${image_names[@]}"; do
        image_tags+=("${name}:${carafe_version}${tag_suffix}")
        if [[ "${tag_latest}" == true ]]; then
            image_tags+=("${name}:latest${tag_suffix}")
        fi
    done
}

build_images() {
    local build_command=(
        docker
        build
        --build-arg
        "CARAFE_VERSION=${carafe_version}"
        --build-arg
        "TORCH_VARIANT=${torch_variant}"
    )

    local tag
    for tag in "${image_tags[@]}"; do
        build_command+=(-t "${tag}")
    done

    build_command+=(.)

    echo "Building images for Carafe ${carafe_version} (PyTorch build: ${torch_variant})..."
    printf 'Executing: DOCKER_BUILDKIT=1'
    printf ' %q' "${build_command[@]}"
    printf '\n'

    if [[ -n "${build_log}" ]]; then
        mkdir -p "$(dirname "${build_log}")"
        echo "Writing Docker build log to ${build_log}"
        env DOCKER_BUILDKIT=1 "${build_command[@]}" 2>&1 | tee "${build_log}"
    else
        DOCKER_BUILDKIT=1 "${build_command[@]}"
    fi
}

push_images() {
    local tag

    echo "Pushing images..."
    for tag in "${image_tags[@]}"; do
        echo "Pushing ${tag}"
        docker push "${tag}"
    done
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --gpu)
            torch_variant="${gpu_torch_variant}"
            tag_suffix="${gpu_tag_suffix}"
            ;;
        --push)
            push=true
            ;;
        --latest-tag)
            tag_latest=true
            ;;
        --build-log)
            if [[ "$#" -lt 2 ]]; then
                echo "--build-log requires a path argument." >&2
                print_usage
                exit 1
            fi
            build_log="$2"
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
            ;;
    esac
    shift
done

if [[ -z "${carafe_version}" ]]; then
    echo "A Carafe version is required." >&2
    print_usage
    exit 1
fi

collect_tags
build_images

if [[ "${push}" == true ]]; then
    push_images
fi
