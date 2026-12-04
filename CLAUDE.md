# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A packaging-only repo: it builds a Docker image around a released [Carafe](https://github.com/Noble-Lab/Carafe) zip (a Java CLI with a Python/PyTorch backend for building DIA spectral libraries). Carafe's source is not here; nothing is compiled. The whole system is `Dockerfile`, `build.sh`, `entrypoint.sh`, two test scripts, and one CI workflow.

`SPECIFICATION.md` is the detailed reference. **It must be updated in the same change** whenever build inputs, image contents, runtime behavior, versioning, publishing targets, or known risks change. Where the spec and the `Dockerfile` disagree, the `Dockerfile` is the truth and the spec needs fixing.

## Commands

The Carafe version is always a required positional argument; there is no default anywhere.

```bash
./build.sh 2.2.0                               # build mriffle/carafe:2.2.0 and quay.io/protio/carafe:2.2.0
./build.sh 2.2.0 --build-log /tmp/build.log    # same, teeing docker build output to a file
./build.sh 2.2.0 --gpu                         # GPU variant instead: tags get a -gpu suffix (2.2.0-gpu)
./test/test_carafe_image.sh 2.2.0              # build + structural smoke test + end-to-end run on test/tiny.fasta (this is what CI runs)
./test/test_carafe_image.sh 2.2.0 --gpu        # same for the GPU variant, plus an on-GPU run; needs an NVIDIA GPU (--no-gpu-run to skip that part)
./test/run_test_data_in_container.sh 2.2.0 --skip-build   # real Carafe run against test-data/, reusing the built image (add --gpu for the GPU variant)
```

- There is no linter. The syntax check is `bash -n` on each script (`build.sh`, `entrypoint.sh`, `test/*.sh`, `test-data/test-carafe.sh`).
- Both test scripts rebuild the image by calling `build.sh` (only `run_test_data_in_container.sh` has `--skip-build`) and then run against `mriffle/carafe:<version>`.
- `--push` and `--latest-tag` publish public tags to Docker Hub and Quay. The test scripts forward these flags to `build.sh`, so they can publish too. Only use them when explicitly asked.
- Tagging policy (details in `SPECIFICATION.md`): `latest` and `latest-gpu` must always point at the newest published Carafe version, so a release of a new version pushes both variants with `--latest-tag`. Published version tags are never overwritten; a rebuild of an already-published version is pushed as `<version>-N` (`<version>-N-gpu`), tagged by hand since `build.sh` has no revision option.
- `README.md` is the user-facing summary (tags, run commands, GPU requirements). Keep it in step with `SPECIFICATION.md`.
- `test-data/` inputs (mzML, parquet, FASTA) are gitignored; only `test-data/test-carafe.sh` is tracked. The mounted-data test cannot run on a fresh clone until those files are supplied.
- CI (`.github/workflows/ci.yml`) runs `test/test_carafe_image.sh` on every push against the version pinned in `CARAFE_TEST_VERSION`. It covers the CPU variant only; the GPU variant has to be tested by hand on a machine with an NVIDIA GPU.
- A real-data run uses every CPU core. Do not run builds or other tests alongside one if its wall time matters.
- The end-to-end part of that script needs no external data and takes about ten seconds: it runs Carafe's pretrained-model library generation on `test/tiny.fasta` with `--network none`. It does not cover fine-tuning on DIA data; only the mounted `test-data/` run does.

## Architecture

Three stages on `ubuntu:24.04`:

1. **`base`**: OS plus headless JRE (`JAVA_VERSION` build arg, default 25, which Carafe 2.2.0 requires). Nothing here depends on the Carafe version, so the layer is shared across image tags. Keep version-specific work out of it.
2. **`builder`**: downloads `https://github.com/Noble-Lab/Carafe/releases/download/v${CARAFE_VERSION}/carafe-${CARAFE_VERSION}.zip` to `/opt/carafe`, then runs Carafe's own bundled installer (`java -cp carafe-<version>.jar main.java.util.PyInstaller <dir>`). That installer downloads uv, a uv-managed CPython, and the Python packages (torch, peptdeep, ...) into `/opt/carafe-home`. The stage then pre-downloads the peptdeep models to `/data/peptdeep`.
3. **final**: `base` plus `COPY --from=builder` of exactly `/opt/carafe`, `/opt/carafe-home`, and `/data/peptdeep`. It has no `RUN` instructions.

The rule: anything needed only at install time (uv, uv's cache, `wget`, `unzip`, temp files) stays in `builder`. There is no system Python in the image; `python` is the venv's. If a new runtime dependency lives outside those three directories, it must be copied explicitly or it will be missing.

The Python dependency set is decided by the upstream installer, not by this repo, and it is not reproducible: it pulls the latest uv, a `main`-branch archive of peptdeep, and partly unpinned packages. Each image records what it got in `/opt/carafe-home/python-packages.txt`. The installer's own log is at `/opt/carafe-home/.carafe/logs/install.log`.

### Two variants from one Dockerfile

`TORCH_VARIANT` (default `cpu`) selects the image variant: the slim CPU image (`<version>`, about 2.4 GB) or the GPU image (`cu121`, tagged `<version>-gpu`, about 6.8 GB). They are separate because the CUDA libraries add over 4 GB.

This repo never installs torch directly. Carafe's installer picks the torch build from the driver version printed by `nvidia-smi` (>= 531.14 gives cu121, >= 522.06 gives cu118, anything else or no `nvidia-smi` gives CPU). There is no GPU during `docker build`, so for a CUDA variant the builder stage puts a stand-in `nvidia-smi` on `PATH` that prints a suitable version. The build then asserts the installed torch matches `TORCH_VARIANT`, and the stand-in never leaves the builder stage (the tests check this).

At run time Carafe defaults to `-device gpu`, asks torch whether CUDA is usable, and silently falls back to CPU if not. So the GPU image works on hosts without a GPU, and "it ran" does not mean "it ran on the GPU": look for `GPU is enabled!` versus `GPU is not available! Use CPU instead.` in Carafe's output. GPU and CPU results differ in the last digits; they are not bit-identical.

The image is meant to run on other people's machines and clusters. GPU support has only been exercised on one GPU here (Docker and Apptainer, both on WSL2, where Apptainer's `--nv` needs the WSL driver libraries bound in as well), and Carafe's pin of torch 2.5.1 cannot use the newest GPU architectures (see "Running on a GPU" in `SPECIFICATION.md`). Do not describe GPU support more broadly than that without testing it.

### The constraint that shapes the Dockerfile

The image is run by workflow engines (Nextflow, Apptainer) as **arbitrary non-root UIDs**, sometimes **without honoring the Docker entrypoint**, and with `/tmp` replaced by an overlay. Every unusual choice follows from that:

- Carafe looks for its venv at `~/.carafe/.venv`. The venv is built under `/opt/carafe-home` (not `/root`), and `JAVA_TOOL_OPTIONS=-Duser.home=/opt/carafe-home` makes Java resolve `~` there for any UID.
- `UV_PYTHON_INSTALL_DIR=/opt/carafe-home/uv-python` at install time keeps the venv's interpreter symlinks inside the shared root instead of pointing into root's home.
- The venv's `bin` is prepended to `PATH` as an image `ENV` because Carafe helper code shells out to plain `python`.
- All of this is set with `ENV`, not in `entrypoint.sh`, so it survives runtimes that skip the entrypoint. `entrypoint.sh` is deliberately just `exec "$@"`; do not move setup into it.
- `HOME=/tmp` and `HF_HOME=/tmp/huggingface` give unprivileged users a writable home/cache. Do not create `/tmp/huggingface` at build time: it would be root-owned and unwritable for the runtime user.
- peptdeep pretrained models are baked into `/data/peptdeep`. Carafe falls back to `/data/peptdeep/pretrained_models/` regardless of `HOME`, and `/data` is not hidden by Apptainer's `/tmp` overlay.
- Permissions are set in `builder` (a `chmod` in a later layer would duplicate the files): `/opt/carafe` is `u=rwX,go=rX` because the release zip ships world-writable modes; `/opt/carafe-home` and `/data/peptdeep` are `a+rX`.

### Carafe fails silently without the models

If Carafe cannot find or download the pretrained models, it continues with **untrained** models, exits 0, and writes a plausible-looking library. Exit status and the presence of output therefore prove nothing. The `Dockerfile` fails the build if the model archive is missing, and the end-to-end test greps Carafe's log for the model source. Keep both guards, and apply the same suspicion when validating any change by hand.

The tests encode all of the above: they run as UID `12345`, the structural part with the entrypoint bypassed, the end-to-end part with networking disabled and with a check of which device Carafe reported using. If you change any of these guarantees, change the tests and the spec with it.

### Running Carafe in the image

There is no default `CMD`; callers pass the full command:

```bash
java -jar /opt/carafe/carafe-<version>/carafe-<version>.jar <carafe args>
```

`CARAFE_VERSION` is exported in the image so scripts can construct the jar path (see `test-data/test-carafe.sh`).

## Moving to a new Carafe release

A version bump is normally just a different argument to `build.sh`, but check these against the new upstream release first, since the build silently depends on them:

- the release asset still resolves at the `v<version>/carafe-<version>.zip` URL and unpacks to `carafe-<version>/carafe-<version>.jar`
- `main.java.util.PyInstaller` still exists, still accepts an install directory, and still leaves `pip` in the venv
- the installer's torch selection rule (driver thresholds, torch version) is unchanged; its string constants in the JAR show the rule
- the messages the end-to-end test greps for in Carafe's log are unchanged
- the Java version upstream requires versus the `JAVA_VERSION` default in the `Dockerfile`, and whether Ubuntu 24.04 packages that version
- the peptdeep model fallback path is unchanged

Then update `CARAFE_TEST_VERSION` in `.github/workflows/ci.yml` and the version references in `SPECIFICATION.md`.
