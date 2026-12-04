# Carafe Docker Specification

## Overview

This repository builds a Docker image for running Carafe in a controlled Ubuntu-based environment.
It is a packaging repository, not the Carafe application source repository.

The image bundles:

- Ubuntu 24.04
- Java 25 (headless JRE; the major version is the `JAVA_VERSION` build argument)
- A Carafe release archive downloaded from GitHub during image build, with the native binaries for other operating systems removed
- A prebuilt Carafe Python virtual environment installed under `/opt/carafe-home/.carafe` by Carafe's bundled `main.java.util.PyInstaller` bootstrapper during image build
- A uv-managed CPython installation rooted under `/opt/carafe-home/uv-python` so the Carafe venv does not depend on `/root` or `/tmp`
- The peptdeep pretrained models, pre-downloaded to `/data/peptdeep`
- A record of the Python packages that were actually installed, at `/opt/carafe-home/python-packages.txt`

The image does **not** contain a system Python, `pip`, uv, or uv's download cache. Carafe's installer brings its own Python, and the install-time tooling is discarded with the builder stage.

### Image variants

The same `Dockerfile` builds two variants, selected by the `TORCH_VARIANT` build argument:

| Variant | `TORCH_VARIANT` | Image tag | PyTorch | Approximate size |
|---|---|---|---|---|
| CPU (default) | `cpu` | `<version>` | `2.5.1+cpu` | 2.4 GB |
| GPU | `cu121` | `<version>-gpu` | `2.5.1+cu121` (CUDA 12.1) | 6.8 GB |

They are separate images because the CUDA libraries add roughly 4.4 GB that CPU-only users should not have to pull. Everything else about the two variants is identical.

Carafe's default is `-device gpu`. At run time it asks PyTorch whether a usable GPU is present, uses it if so, and otherwise reports that no GPU is available and falls back to CPU on its own. Consequently:

- the CPU image always runs on CPU, with or without `-device cpu`
- the GPU image runs on a GPU when one is exposed to the container, and behaves exactly like the CPU image when none is (same output as the CPU image)

Results computed on a GPU are not bit-identical to results computed on CPU, because the two use different numerical kernels.

At runtime, image-level environment variables prepend Carafe's shared virtual environment to `PATH` and force Java's `user.home` to `/opt/carafe-home` by default. The container entrypoint then simply executes the command passed to it without Conda activation.

## Repository Purpose

The project exists to:

- Build a Docker image for Carafe execution
- Package Carafe together with its Java runtime and Carafe-managed Python dependencies
- Publish the image to one or more container registries
- Provide a thin operational wrapper around the Carafe runtime environment

This repository does **not** contain:

- The Carafe source code
- Tests for Carafe behavior
- A complete release pipeline

## Specification Maintenance Rule

`SPECIFICATION.md` is part of the project, not optional supporting documentation.

If the project changes, this file must be updated in the same change whenever the change affects:

- build inputs
- build steps
- image contents
- runtime behavior
- versioning
- publishing targets
- required tools
- onboarding steps
- known risks or operational assumptions

Any developer or LLM agent working in this repository should treat keeping this specification current as a required acceptance criterion for project changes.

`README.md` is the short, user-facing counterpart of this file. Update it in the same change whenever published tags, the way the images are run, GPU host requirements, or the build and test commands change.

## Repository Contents

The repository is intentionally small. The current tracked files are:

- `Dockerfile`: three-stage image build definition (`base`, `builder`, final)
- `entrypoint.sh`: minimal container entrypoint that simply executes the requested command
- `build.sh`: helper script that requires a Carafe version, builds matching image tags, can write the Docker build output to a log file, and optionally pushes images
- `test/test_carafe_image.sh`: builds the image (forwarding build flags and build-log output to `build.sh`), then runs a structural smoke test and an end-to-end Carafe run inside the container
- `test/tiny.fasta`: 25 synthetic protein sequences used as the input of the end-to-end run
- `test/run_test_data_in_container.sh`: helper that mounts `test-data/` into the built container and runs `test-data/test-carafe.sh`
- `test-data/`: working directory for a mounted-data Carafe run on real DIA data. Only `test-carafe.sh` is tracked. It expects three untracked input files next to it: `test_data.mzML` (one DIA run), `carafe_input.parquet` (the DIA-NN report for that run), and `test_data.fasta` (the protein database). The mzML is passed to Carafe as a single file, so its name does not have to match the run name inside the report
- `.github/workflows/ci.yml`: GitHub Actions workflow that runs `test/test_carafe_image.sh` (image build, structural smoke test, end-to-end run) on push
- `README.md`: user-facing overview: what the two images are, how to pull and run them (including on a GPU), and a build/test quickstart
- `LICENSE`: Apache 2.0 license text
- `.gitignore`: ignores `test-data/*` except `test-data/test-carafe.sh` so binary test inputs are not tracked; includes a note that Carafe release archives are downloaded during build
- `SPECIFICATION.md`: this file — project specification and onboarding document

## High-Level Architecture

The build uses three Docker stages:

1. `base`: operating system and Java runtime
2. `builder`: downloads Carafe and provisions everything Carafe needs
3. final image: `base` plus three directories copied from `builder`

The rule that shapes this layout: **anything only needed at install time stays in `builder`**. The final stage contains no `RUN` instructions, so download caches, installer tooling, and temp files cannot leak into the image.

### Base Stage

Starts from `ubuntu:24.04` and:

- Sets `LANG`, `LC_ALL`, `CARAFE_RUNTIME_HOME=/opt/carafe-home`, and `CARAFE_UV_PYTHON_INSTALL_DIR=/opt/carafe-home/uv-python`
- Installs `ca-certificates` and `openjdk-${JAVA_VERSION}-jre-headless`. `JAVA_VERSION` is a build argument that defaults to `25`, because Carafe 2.2.0 requires Java 25.0.2 or newer. Carafe 2.0.x was released for Java 21 and can be built with `--build-arg JAVA_VERSION=21`
- Removes the apt lists and anything the package install left in `/tmp`

Nothing in this stage depends on the Carafe version. Its layer is therefore identical across Carafe image tags that use the same Java version and is reused by Docker's build cache and by registries.

### Builder Stage

Starts from `base` and:

- Installs `wget` and `unzip`
- Requires the Docker build argument `CARAFE_VERSION`
- Downloads `carafe-${CARAFE_VERSION}.zip` from the matching GitHub release URL and unpacks it into `/opt/carafe`
- Fails the build if `/opt/carafe/carafe-<version>/carafe-<version>.jar` is not present afterwards
- Deletes `macos` and `windows` directories under `bin/` (native binaries the Linux image cannot use)
- Normalises permissions on `/opt/carafe` to `u=rwX,go=rX` (the release zip ships `0777`/`0666` modes) and marks files under `bin/` executable, so non-root users can run bundled tools like `timsquery_cli` but cannot modify the distribution
- For a CUDA variant only, creates a stand-in `/usr/local/bin/nvidia-smi` that prints an NVIDIA driver version (see "How the PyTorch build is selected" below)
- Runs `java -cp carafe-<version>.jar main.java.util.PyInstaller /opt/carafe-home/.carafe` from the unpacked release directory with `HOME=/opt/carafe-home`, `UV_PYTHON_INSTALL_DIR=/opt/carafe-home/uv-python`, and `JAVA_TOOL_OPTIONS=-Duser.home=/opt/carafe-home`, so the venv and its interpreter symlinks stay inside the shared runtime root
- Fails the build unless the installed PyTorch version ends in `+${TORCH_VARIANT}`
- Writes `pip freeze` output for the new venv to `/opt/carafe-home/python-packages.txt`
- Deletes `/opt/carafe-home/.cache` (uv's download cache) and `/opt/carafe-home/.carafe/uv` (the uv binary and its tarball), which are only used during installation
- Deletes `*.js.map` files under `/opt/carafe-home` (JavaScript source maps shipped by packages with browser GUIs such as plotly and pydeck; about 60 MB that a headless image never reads)
- Pre-downloads the peptdeep pretrained models by importing `peptdeep.pretrained_models` with `HOME=/data`, and fails the build if `/data/peptdeep/pretrained_models/pretrained_models.zip` was not produced
- Marks `/opt/carafe-home` and `/data/peptdeep` world-readable so arbitrary runtime UIDs can use them

The download URL format is:

- `https://github.com/Noble-Lab/Carafe/releases/download/v${CARAFE_VERSION}/carafe-${CARAFE_VERSION}.zip`

For example, `CARAFE_VERSION=2.2.0` downloads:

- `https://github.com/Noble-Lab/Carafe/releases/download/v2.2.0/carafe-2.2.0.zip`

Outputs of the builder stage, and the only things copied out of it:

- `/opt/carafe`
- `/opt/carafe-home`
- `/data/peptdeep`

Expected Carafe layout inside the image:

- `/opt/carafe/carafe-<version>/carafe-<version>.jar`

### How the PyTorch build is selected

This repository does not install PyTorch itself; Carafe's installer does, and it decides which build to install by running `nvidia-smi --query-gpu=driver_version --format=csv,noheader`. In Carafe 2.0.0 and 2.2.0 the rule is:

- driver version 531.14 or newer: CUDA 12.1 wheels (`cu121`)
- driver version 522.06 or newer: CUDA 11.8 wheels (`cu118`)
- otherwise, or if `nvidia-smi` cannot be run: CPU wheels

There is never a GPU during `docker build`, so left alone the installer always picks CPU wheels. To build a CUDA variant, the builder stage places a small stand-in `nvidia-smi` on `PATH` that prints a driver version in the range for the requested variant (`535.00` for `cu121`, `525.00` for `cu118`). The installer is otherwise unmodified.

Two safeguards keep this honest:

- the build fails if the PyTorch that was installed does not match `TORCH_VARIANT`, which is what would happen if a future Carafe release changed its selection rule
- the stand-in lives only in the builder stage and is never copied into the image; the tests check that the image contains no `nvidia-smi`. At run time the NVIDIA container runtime supplies the real one.

`build.sh --gpu` uses `cu121`. `cu118` is accepted by the `Dockerfile` for hosts with older drivers but is not built, tagged, or tested by the scripts.

### Final Stage

Starts from `base` and:

- Sets `CARAFE_VERSION`, `CARAFE_TORCH_VARIANT`, `HOME=/tmp`, `HF_HOME=/tmp/huggingface`, `PATH=/opt/carafe-home/.carafe/.venv/bin:${PATH}`, and `JAVA_TOOL_OPTIONS=-Duser.home=/opt/carafe-home` at the image level
- Copies `/opt/carafe`, `/opt/carafe-home`, and `/data/peptdeep` from the builder
- Copies `entrypoint.sh` into `/usr/local/bin/` with mode `755`
- Sets `WORKDIR /app`
- Uses `entrypoint.sh` as the image entrypoint

`/tmp/huggingface` is deliberately **not** created at build time. `/tmp` is world-writable, so the directory is created on demand by whichever UID runs the container. Creating it during the build would leave it owned by root and unwritable for everyone else.

### Why the pretrained models are baked in

When Carafe cannot find the pretrained models it tries to download them, and if that fails it **continues with untrained models, exits 0, and still writes a spectral library**. A build or runtime environment without the models therefore fails silently. To prevent this:

- the models are downloaded at build time into `/data/peptdeep`, a location Carafe checks regardless of `HOME` and one that Apptainer's `/tmp` overlay does not hide
- the build fails if the model archive is missing
- the end-to-end test runs with networking disabled and inspects Carafe's log to confirm the models were loaded from `/data/peptdeep`

## Runtime Behavior

Container startup is intentionally simple.

`entrypoint.sh` does the following:

1. Enables `set -euo pipefail`
2. Replaces the shell with the user-provided command via `exec "$@"`

Implications:

- The container does not depend on Conda or on a system Python
- Carafe's default `~/.carafe/.venv` lookup resolves against `/opt/carafe-home`, not the runtime user's actual home directory
- Arbitrary numeric UIDs can still use the prebuilt Carafe Python environment because it is not stored under `/root`
- The Python path and Java `user.home` defaults survive runtimes that do not honor Docker entrypoints, as long as they preserve image environment variables
- The container does not define a default command in the Dockerfile
- The caller must provide the command to run unless the orchestration environment injects one

The expected Carafe invocation inside the container is:

```bash
java -Djava.awt.headless=true -jar /opt/carafe/carafe-<version>/carafe-<version>.jar <arguments>
```

### Running on a GPU

The GPU image needs the host to provide, in addition to the image itself:

- an NVIDIA GPU supported by PyTorch 2.5.1's CUDA 12.1 build. That build supports compute capabilities `sm_50` through `sm_90`, which covers roughly the GTX 900 series through the RTX 40 series and their data-center counterparts. **Newer architectures, such as the RTX 50 series, are not supported by this PyTorch version**; on such a card Carafe cannot use the GPU. This is fixed by Carafe's pin of `torch==2.5.1`, not by this repository.
- an NVIDIA driver new enough for CUDA 12.1. NVIDIA's CUDA release notes list 530.30.02 as the Linux driver corresponding to CUDA 12.1 (531.14 on Windows, which is the threshold Carafe's installer uses), and 525 as the minimum driver branch for CUDA 12.x compatibility. Recommend 530.30.02 or newer. The CUDA libraries themselves are inside the image; the host does not need a CUDA toolkit.
- a container runtime that exposes the GPU: the NVIDIA Container Toolkit for Docker (`docker run --gpus all ...`), or `--nv` for Apptainer.

Example:

```bash
docker run --rm --gpus all -v "$PWD:/work" -w /work mriffle/carafe:<version>-gpu \
    java -Djava.awt.headless=true -jar /opt/carafe/carafe-<version>/carafe-<version>.jar <arguments>
```

Carafe prints `GPU is enabled!` when it will use a GPU and `GPU is not available! Use CPU instead.` when it will not. Because the fallback is silent in every other respect, check for one of these lines when it matters which device was used. A GPU that is present but unusable (driver too old, unsupported architecture, runtime not configured) results in the CPU fallback, not an error.

GPU execution has been verified on one machine only (an RTX 4090 on WSL2), with the published `2.2.0-gpu` image, under two runtimes:

- Docker with `--gpus all`
- Apptainer 1.4.5. On WSL2, `--nv` alone exposed `nvidia-smi` and `/dev/dxg` but not a usable driver, so PyTorch reported no GPU and Carafe fell back to CPU. Adding `--bind /usr/lib/wsl:/usr/lib/wsl --env LD_LIBRARY_PATH=/usr/lib/wsl/lib` made the GPU usable, and the result was byte-identical to the Docker GPU run. This is a property of WSL2, where the driver libraries live in `/usr/lib/wsl/lib`, not of the image

Other GPUs and drivers, and Apptainer's `--nv` on a native Linux host, are expected to work under the requirements above but have not been tested.

The published `2.2.0` CPU image has also been run under Apptainer from `docker://mriffle/carafe:2.2.0`. Note that Apptainer sets `HOME` to the user's own home directory rather than the image's `/tmp`; the image does not depend on `HOME`, because Java's `user.home` is fixed by `JAVA_TOOL_OPTIONS` and the models are found under `/data/peptdeep`.

What to expect from a GPU, from that one machine and one dataset (a single human Lumos DIA run, fine-tuning both models and predicting a library for a 20,661-protein FASTA; 12 CPU cores versus the RTX 4090):

- about 49 minutes on CPU and about 8 minutes on the GPU
- Carafe sizes its number of parallel prediction jobs from the GPU's memory (7 jobs on that 24 GB card), so cards with less memory will gain less
- two GPU runs produced byte-identical libraries, and two CPU runs (in different image builds) produced byte-identical libraries
- the GPU library is not identical to the CPU library but agrees closely: 99.99% of 3.3 million precursors in common, retention-time correlation 0.99999, median per-precursor spectrum cosine 0.9996 with 99.7% of precursors at 0.99 or above, and equivalent fine-tuned model quality. A few dozen precursors differ substantially (spectrum cosine below 0.90)
- for prediction with the pretrained models only (no fine-tuning), GPU and CPU agree to rounding

## Required Build Inputs

A fresh clone of this repository is sufficient to build the image. Carafe itself is downloaded during `docker build`, and the image no longer requires any local model archive.

## Versioning Model

There are two separate version concepts in this repository.

### Carafe payload version

This is controlled by the required Docker build argument:

- `CARAFE_VERSION`

There is no default value in the Dockerfile or `build.sh`.

This value affects:

- which Carafe GitHub release URL is downloaded
- which version tag is applied to the built image
- the `CARAFE_VERSION` environment variable in the final image

### Published image tags

`build.sh` always tags the built image with the version supplied on the command line.

For each registry name:

- `mriffle/carafe`
- `quay.io/protio/carafe`

`./build.sh 2.2.0` produces:

- `mriffle/carafe:2.2.0`
- `quay.io/protio/carafe:2.2.0`

If `--latest-tag` is supplied, the script also adds:

- `mriffle/carafe:latest`
- `quay.io/protio/carafe:latest`

`--latest-tag` is a separate option, rather than automatic, only so that rebuilding an older Carafe release cannot move `latest` backwards. See "Tagging policy" below for when to use it.

With `--gpu`, every tag gets a `-gpu` suffix and the image is built with `TORCH_VARIANT=cu121`. `./build.sh 2.2.0 --gpu --latest-tag` produces:

- `mriffle/carafe:2.2.0-gpu` and `mriffle/carafe:latest-gpu`
- `quay.io/protio/carafe:2.2.0-gpu` and `quay.io/protio/carafe:latest-gpu`

One invocation of `build.sh` builds one variant. Publishing both variants of a release takes two invocations.

### Tagging policy

These rules describe what is published, on both registries:

- **`latest` always points at the CPU image of the newest Carafe version published from this repository, and `latest-gpu` at its GPU image.** Whenever a new Carafe version is published, both must be moved to it in the same release. `latest` is never left on an older version.
- A version tag is published for every image: `<version>` for the CPU image and `<version>-gpu` for the GPU image.
- **Published version tags are never overwritten**, because a rebuild does not reproduce the earlier image (see External Dependencies). If an image for an already-published Carafe version has to be rebuilt, it gets a revision suffix: `<version>-1`, `<version>-2`, and so on, with `-gpu` after the revision for the GPU image (`<version>-1-gpu`). `build.sh` does not produce revision suffixes; build as usual, then apply and push the suffixed tags with `docker tag` and `docker push`.
- If the rebuilt image belongs to the newest Carafe version, `latest` (or `latest-gpu`) moves to the rebuild. A rebuild of an older Carafe version never moves `latest`.

Publishing a new Carafe version therefore looks like this, after both images have passed their tests:

```bash
./build.sh <version> --push --latest-tag
./build.sh <version> --gpu --push --latest-tag
```

## Build Workflow

There are two supported ways to build the image:

1. Use `build.sh`
2. Run `docker build` manually

### Option 1: Build with `build.sh`

The helper script:

- Enables Docker BuildKit
- Requires the Carafe version as a positional argument
- Passes `CARAFE_VERSION` and `TORCH_VARIANT` into the Docker build
- Builds the CPU variant by default, or the GPU variant with `--gpu`
- Builds versioned tags for each configured registry
- Optionally tees Docker build output to a log file
- Optionally pushes all tags
- Optionally adds `latest` tags

Basic build:

```bash
./build.sh 2.2.0
```

Build and push:

```bash
./build.sh 2.2.0 --push
```

Build the GPU variant:

```bash
./build.sh 2.2.0 --gpu
```

Build and capture the Docker build log:

```bash
./build.sh 2.2.0 --build-log /tmp/carafe-build.log
```

Build, tag as both `2.2.0` and `latest`, and push:

```bash
./build.sh 2.2.0 --push --latest-tag
```

### What `build.sh` actually does

The script constructs and executes a command equivalent to:

```bash
DOCKER_BUILDKIT=1 docker build \
  --build-arg CARAFE_VERSION=2.2.0 \
  --build-arg TORCH_VARIANT=cpu \
  -t mriffle/carafe:2.2.0 \
  -t quay.io/protio/carafe:2.2.0 \
  .
```

If `--latest-tag` is also supplied, the build additionally includes:

- `-t mriffle/carafe:latest`
- `-t quay.io/protio/carafe:latest`

If `--push` is supplied, the script pushes the version tag for each registry and pushes `latest` too when `--latest-tag` is enabled.

If `--build-log <path>` is supplied, the script writes the Docker build stdout and stderr stream to the specified file while still streaming it to the terminal.

### Option 2: Build manually

If you want explicit control, use `docker build` directly.

Example for Carafe `2.2.0`:

```bash
DOCKER_BUILDKIT=1 docker build \
  --build-arg CARAFE_VERSION=2.2.0 \
  -t carafe:2.2.0 \
  .
```

Add `--build-arg TORCH_VARIANT=cu121` for the GPU variant. `TORCH_VARIANT` defaults to `cpu`.

The Dockerfile downloads Carafe from:

- `https://github.com/Noble-Lab/Carafe/releases/download/v${CARAFE_VERSION}/carafe-${CARAFE_VERSION}.zip`

For example:

- `--build-arg CARAFE_VERSION=2.1.1`
- downloads `https://github.com/Noble-Lab/Carafe/releases/download/v2.1.1/carafe-2.1.1.zip`

## Test Workflow

This repository includes a test script that verifies image construction, image structure, and a real Carafe run.

### Local smoke test and end-to-end run

Run:

```bash
./test/test_carafe_image.sh 2.2.0
```

To capture the Docker build log while running the tests:

```bash
./test/test_carafe_image.sh 2.2.0 --build-log /tmp/carafe-build.log
```

To build and test the GPU variant instead (requires an NVIDIA GPU usable by Docker):

```bash
./test/test_carafe_image.sh 2.2.0 --gpu
```

On a host without a GPU, add `--no-gpu-run`. The GPU image is then still built and tested on CPU, but GPU execution is not tested, and the script says so.

The script first builds the image by calling `./build.sh <version>` (with `--gpu` if given), then runs containers as the non-root numeric UID `12345`.

**Structural smoke test** (Docker entrypoint explicitly bypassed):

1. Verifies the image does not expose the old `/opt/conda` installation path or a `CONDA_DEFAULT_ENV`
2. Verifies both `python` and `python3` resolve
3. Verifies the shared Carafe virtual environment exists at `/opt/carafe-home/.carafe/.venv` and resolves to an interpreter inside `/opt/carafe-home`
4. Verifies `python` comes from that virtual environment and can import `torch`, and that both `CARAFE_TORCH_VARIANT` and the installed PyTorch build match the variant under test
5. Verifies the baked-in `JAVA_TOOL_OPTIONS` configures Java to use `/opt/carafe-home` as `user.home`
6. Verifies uv and its cache are not in the image (`/opt/carafe-home/.cache`, `/opt/carafe-home/.carafe/uv`) and that no `*.js.map` files remain under `/opt/carafe-home`, and that no `nvidia-smi` is baked into the image
7. Verifies `/opt/carafe-home/python-packages.txt` exists and is not empty
8. Verifies the pretrained model archive exists under `/data/peptdeep/pretrained_models/`
9. Verifies a non-root user cannot write into the Carafe distribution directory
10. Verifies a non-root user can create and write to `HF_HOME`
11. Verifies the packaged Carafe JAR exists at `/opt/carafe/carafe-<version>/carafe-<version>.jar`
12. Runs the JAR with `-h` and confirms the help output contains expected Carafe CLI text

**End-to-end run** (through the Docker entrypoint, with `--network none` and no GPU exposed):

1. Mounts `test/tiny.fasta` read-only and runs Carafe's pretrained-model library generation on it, leaving Carafe on its default device setting so that its GPU detection and CPU fallback are exercised (no DIA data is involved)
2. Fails if Carafe exits non-zero
3. Fails if `carafe_spectral_library.tsv` is missing or empty
4. Fails if Carafe's log reports that the pretrained models were not found or could not be downloaded
5. Fails unless Carafe's log names `/data/peptdeep/pretrained_models/pretrained_models.zip` as the model source
6. Fails unless Carafe's log says it fell back to CPU (`GPU is not available! Use CPU instead.`)
7. Fails if the library has fewer than 1000 rows

This run is the same for both variants. For the GPU image it confirms that the image still works on a host without a GPU.

**On-GPU end-to-end run** (only with `--gpu`, unless `--no-gpu-run` is given):

1. Fails if Docker cannot expose an NVIDIA GPU to a container on this host
2. Repeats the end-to-end run with `--gpus all`
3. Applies the same checks, except that Carafe's log must say `GPU is enabled!`

Checks 4, 5, and 6, and the GPU message, match text that Carafe prints. They exist because Carafe otherwise succeeds silently with untrained models or on the wrong device. If a new Carafe release rewords those messages, update the patterns in the script.

The end-to-end run takes roughly ten seconds. It exercises the Java-to-Python handoff, the Python environment, and the baked-in models. It does **not** exercise fine-tuning on DIA data or timsTOF input; the mounted test-data run below covers fine-tuning.

### Mounted test-data run

The repository also includes a mounted-data test path that runs a real Carafe command against files stored under `test-data/`.

Run:

```bash
./test/run_test_data_in_container.sh 2.2.0
```

This helper does the following:

1. Builds `mriffle/carafe:<version>` unless `--skip-build` is supplied (`mriffle/carafe:<version>-gpu` with `--gpu`)
2. Starts the container as the invoking host UID and GID
3. Mounts `./test-data` into the container at `/test-data`
4. Sets `CARAFE_VERSION=<version>` in the container so `test-data/test-carafe.sh` can pick the matching JAR path, and `CARAFE_DEVICE` (`cpu`, or `gpu` with `--gpu`) which the script passes to Carafe as `-device`. With `--gpu` the container is also started with `--gpus all`
5. Runs `bash ./test-carafe.sh` with `/test-data` as the working directory
6. Leaves `carafe.stdout`, `carafe.stderr`, and all of Carafe's outputs (including a multi-gigabyte `carafe_spectral_library.tsv`) in the mounted `test-data/` directory on the host

The helper only reports Carafe's exit status. After a run, read `carafe.stdout` to confirm that the models were loaded from `/data/peptdeep` and which device was used, for the reasons given under "Why the pretrained models are baked in" and "Running on a GPU".

### GitHub Actions CI

GitHub Actions runs `test/test_carafe_image.sh` on every push using:

- `.github/workflows/ci.yml`

CI builds and tests the CPU variant only. GitHub-hosted runners have no GPU, so GPU execution cannot be tested there, and the GPU build needs well over 12 GB of disk for the image and its build stage. The GPU variant must be tested on a machine with an NVIDIA GPU before it is published.

The workflow currently tests Carafe version:

- `2.2.0`

That value is defined in the workflow environment as:

- `CARAFE_TEST_VERSION`

When the project moves to a new Carafe release for CI validation, update:

1. `.github/workflows/ci.yml`
2. this specification if the documented test version or process changes

## Build Prerequisites

To build successfully, a developer should have:

- Docker installed
- Permission to run Docker directly
- Network access during build for:
  - Ubuntu package installation
  - Carafe release download from GitHub
  - the downloads performed by Carafe's bundled `PyInstaller` (uv, a uv-managed CPython, and Python packages)
  - the peptdeep pretrained model archive

To run `test/test_carafe_image.sh`, a developer should also have:

- Docker available to the current user

To run the mounted test-data helper, a developer should also have:

- Docker available to the current user
- the three input files expected by `test-data/test-carafe.sh` present in `test-data/` (see Repository Contents)
- for `--gpu`, an NVIDIA GPU usable by Docker

## Expected Build Sequence

From a clean checkout, the expected onboarding flow is:

1. Clone this repository
2. Choose the Carafe release version you want to build, for example `2.2.0`
3. Run `./build.sh <version>` or a manual `docker build --build-arg CARAFE_VERSION=<version>`
4. Run `./test/test_carafe_image.sh <version>` for the structural smoke test and the end-to-end run
5. Optionally run `./test/run_test_data_in_container.sh <version>` to execute the mounted sample-data command
6. To publish, push both variants with `--push`, adding `--latest-tag` when this is the newest Carafe version (see "Tagging policy")

## External Dependencies

This repository depends on several systems outside the repo:

- Ubuntu package repositories
- GitHub-hosted Carafe release archives following the `v<version>/carafe-<version>.zip` convention
- The sources contacted by Carafe's bundled `PyInstaller`. For Carafe 2.0.0 and 2.2.0 these are:
  - the **latest** uv release on GitHub
  - a uv-managed CPython build
  - PyPI and the PyTorch CPU wheel index, with only some packages pinned
  - `peptdeep` installed from the **`main` branch** archive of `wenbostar/alphapeptdeep_dia`
- The peptdeep pretrained model archive hosted on GitHub

Because these are external and several are unpinned, **the build is not reproducible**: building the same Carafe version on different days yields different Python package versions. Consequences:

- Treat a pushed image tag as immutable. If an image for an already-published Carafe version must be rebuilt, publish it under a new tag rather than overwriting the old one.
- `/opt/carafe-home/python-packages.txt` in each image records what that particular build installed. Compare these files to see how two builds differ.

## Paths and Environment Inside the Image

Important filesystem paths:

- `/opt/carafe`: unpacked Carafe distribution
- `/opt/carafe-home/.carafe`: Carafe-managed Python environment root
- `/opt/carafe-home/.carafe/.venv/bin/python3`: default Python executable Carafe resolves at runtime
- `/opt/carafe-home/uv-python`: uv-managed CPython installation root used by the Carafe virtual environment
- `/opt/carafe-home/python-packages.txt`: `pip freeze` of the Carafe virtual environment as built
- `/data/peptdeep/pretrained_models/pretrained_models.zip`: pre-downloaded peptdeep pretrained models
- `/usr/local/bin/entrypoint.sh`: runtime entrypoint
- `/tmp/huggingface`: Hugging Face cache location; not present in the image, created on demand by the runtime user
- `/app`: working directory

Important environment variables:

- `LANG=C.UTF-8`
- `LC_ALL=C.UTF-8`
- `CARAFE_RUNTIME_HOME=/opt/carafe-home`
- `CARAFE_UV_PYTHON_INSTALL_DIR=/opt/carafe-home/uv-python`
- `HOME=/tmp`
- `HF_HOME=/tmp/huggingface`
- `PATH=/opt/carafe-home/.carafe/.venv/bin:${PATH}`
- `CARAFE_VERSION=<build arg value in final stage>`
- `CARAFE_TORCH_VARIANT=<cpu or cu121>`: which PyTorch build the image contains
- `JAVA_TOOL_OPTIONS=-Duser.home=/opt/carafe-home`

## Current Design Assumptions

A new developer or agent should understand these assumptions before making changes:

- The repo assumes Carafe is distributed as a GitHub release zip, not built from source here
- The repo assumes future Carafe releases follow the `v<version>/carafe-<version>.zip` convention
- The repo assumes Carafe's bundled `main.java.util.PyInstaller` remains the supported way to provision Carafe's Python dependencies during image build
- The repo assumes installing Carafe's Python environment into `/opt/carafe-home/.carafe` remains compatible with Carafe's runtime lookup when Java is launched with `-Duser.home=/opt/carafe-home`
- The repo assumes directing uv's managed CPython installation into `/opt/carafe-home/uv-python` keeps the venv self-contained enough for container runtimes that replace `/tmp` or use arbitrary UIDs
- The repo assumes setting `PATH=/opt/carafe-home/.carafe/.venv/bin:${PATH}` in the image is sufficient for Carafe helper code that still invokes plain `python`
- The repo assumes Carafe keeps falling back to `/data/peptdeep/pretrained_models/` when the models are not under the runtime `HOME`
- The repo assumes Carafe does not need uv, uv's cache, or a system Python after installation
- The repo assumes Carafe's installer keeps choosing the PyTorch build from the driver version printed by `nvidia-smi`, with the thresholds described above (the build fails if this stops being true)
- The repo assumes Carafe keeps deciding at run time whether to use a GPU by asking PyTorch, and keeps falling back to CPU when it cannot
- The repo assumes the virtual environment created by Carafe's installer contains `pip` (used to write `python-packages.txt`)
- The repo assumes container callers know what command to execute
- The repo assumes publishing to both Docker Hub and Quay

## Operational Gaps and Risks

These are current project realities, not theoretical concerns:

- CI currently validates a fixed Carafe version, `2.2.0`, which will need to be updated over time as releases change
- The Dockerfile uses mutable upstreams:
  - `ubuntu:24.04`
  - GitHub-hosted Carafe release assets
  - the upstream dependency sources contacted by Carafe's bundled `PyInstaller`, including an unpinned branch archive for `peptdeep`
- Rebuilding an existing Carafe version does not reproduce the earlier image (see External Dependencies)
- Carafe silently falls back to untrained models when the pretrained models are unavailable; the build check and the end-to-end test are the only guards against shipping such an image
- GPU execution has been tested on a single machine and GPU model; see "Running on a GPU" for what a host must provide and which GPUs the pinned PyTorch version cannot use
- The GPU variant is not built or tested by CI
- A GPU that is present but unusable makes Carafe fall back to CPU without an error, so a misconfigured GPU host shows up only as a slow run
- The automated end-to-end run covers pretrained-model library generation only. Fine-tuning on DIA data is covered only by the mounted test-data run, whose input files are not in the repository and which CI does not run
- The Java major version is a build argument defaulting to 25. Check the Java version each new Carafe release requires before building it, and that Ubuntu 24.04 packages it

## How to Modify the Project Safely

When updating this repository, check these areas together:

### If you change the Carafe version

- Pass the desired version on the command line or through `--build-arg CARAFE_VERSION=...`
- Ensure the upstream Carafe release follows the expected GitHub URL convention
- Update the build logic only if the release naming convention changes
- Update the CI test version if CI should validate a newer release
- Update the version numbers, image sizes, and examples in `README.md`
- Publish both variants and move `latest` and `latest-gpu` to them (see "Tagging policy")
- Confirm the end-to-end test's log checks still match the messages the new release prints
- Update this specification

### If you change GPU support

- The selection of the PyTorch build belongs to Carafe's installer; inspect `main.java.util.PyInstaller` in the release JAR (its string constants include the driver thresholds and wheel index URLs) before changing the stand-in driver versions in the `Dockerfile`
- Keep the GPU variant's tag suffix in `build.sh` and in both test scripts in sync
- Re-run `./test/test_carafe_image.sh <version> --gpu` on a machine with an NVIDIA GPU
- Update this specification

### If you change registries or image names

- Update the `image_names` array in `build.sh`
- Verify authentication for each registry before pushing
- Update onboarding documentation
- Update this specification

### If you change runtime behavior

- Prefer image-level `ENV` in the `Dockerfile` over logic in `entrypoint.sh`, because some runtimes bypass the entrypoint
- Verify the container still forwards commands correctly and does not depend on removed bootstrap state
- Document the expected container command pattern
- Update this specification

### If you change Python dependency provisioning

- Review the current Carafe release documentation for `main.java.util.PyInstaller`
- Check the installer's log at `/opt/carafe-home/.carafe/logs/install.log` in a built image to see exactly what it downloaded and ran
- Verify the builder stage still removes everything that is only needed at install time, and that the final stage still copies everything that is needed at runtime
- Consider pinning or documenting more of the upstream dependency resolution performed by Carafe's installer for reproducibility
- Update this specification

## Recommended Validation Checklist

After making changes, validate at least the following:

1. `bash -n build.sh`
2. `bash -n entrypoint.sh`
3. `bash -n test/test_carafe_image.sh`
4. `bash -n test/run_test_data_in_container.sh`
5. `bash -n test-data/test-carafe.sh`
6. Run a Docker build with an explicit `CARAFE_VERSION`
7. Run `./test/test_carafe_image.sh <version>`, and `./test/test_carafe_image.sh <version> --gpu` on a machine with an NVIDIA GPU if the change can affect the GPU variant
8. If appropriate, run `./test/run_test_data_in_container.sh <version>`
9. If applicable, verify pushed tags exist in the target registries

## Suggested Future Improvements

These are the most useful improvements for maintainability:

- Add a lightweight automated test of the fine-tuning path if a small enough DIA dataset becomes available
- Evaluate removing PyTorch's C++ headers and test binaries and the bundled `tests/` directories from the virtual environment (roughly 250 MB) once the fine-tuning path can be tested
- Give `build.sh` a way to produce revision-suffixed tags for rebuilds of an already-published Carafe version
- Document or pin more of the dependency resolution performed by Carafe's bundled `PyInstaller`

## Quickstart for a New Developer or Agent

If you need to work on this repo without reading the source files first, use this checklist:

1. Understand that this repo only packages Carafe into a Docker image
2. Choose the Carafe release version you want to build
3. Ensure Docker works in your environment
4. Run `./build.sh <version>`
5. Run `./test/test_carafe_image.sh <version>` to verify the built image and run Carafe end to end on `test/tiny.fasta`
6. Run `./test/run_test_data_in_container.sh <version>` if you need to exercise the mounted sample-data workflow
7. When publishing the newest Carafe version, always pass `--latest-tag` so that `latest` and `latest-gpu` follow it; never pass it when rebuilding an older version
8. If the build or test helpers fail, first check Docker permissions, network access, upstream release availability, and whether the expected `test-data/` files are present
9. Treat `Dockerfile`, `build.sh`, `entrypoint.sh`, `test/test_carafe_image.sh`, `test/run_test_data_in_container.sh`, and `.github/workflows/ci.yml` as the key operational codepaths in the repo
10. Never assume a Carafe run was correct just because it exited 0 and wrote a library; see "Why the pretrained models are baked in"

That is the full current system.
