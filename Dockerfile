# ---------------------------------------------------------------------------
# base: OS + Java runtime only.
# Nothing here depends on the Carafe version, so this layer is built once and
# shared by every Carafe image tag that uses the same Java version.
# ---------------------------------------------------------------------------
FROM ubuntu:24.04 AS base

# Major version of the OpenJDK runtime to install. Carafe 2.2.0 requires Java
# 25.0.2 or newer; Carafe 2.0.x was released for Java 21.
ARG JAVA_VERSION=25

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    CARAFE_RUNTIME_HOME=/opt/carafe-home \
    CARAFE_UV_PYTHON_INSTALL_DIR=/opt/carafe-home/uv-python

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates \
        "openjdk-${JAVA_VERSION}-jre-headless" \
    && rm -rf /var/lib/apt/lists/* /tmp/*

# ---------------------------------------------------------------------------
# builder: download Carafe, let its bundled installer provision the Python
# environment, and pre-download the pretrained models.
# Only /opt/carafe, /opt/carafe-home and /data/peptdeep leave this stage, so
# download caches, installer tooling and temp files never reach the image.
# ---------------------------------------------------------------------------
FROM base AS builder

ARG CARAFE_VERSION

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        wget \
        unzip \
    && rm -rf /var/lib/apt/lists/*

# Download and unpack the matching GitHub release.
# - Native binaries for other operating systems are dropped.
# - The release zip ships 0777/0666 modes, so permissions are normalised here:
#   readable by any UID, writable only by root.
RUN test -n "${CARAFE_VERSION}" || (echo "CARAFE_VERSION build arg is required" >&2; exit 1) \
    && wget -nv -O /tmp/carafe.zip "https://github.com/Noble-Lab/Carafe/releases/download/v${CARAFE_VERSION}/carafe-${CARAFE_VERSION}.zip" \
    && unzip -q /tmp/carafe.zip -d /opt/carafe \
    && rm /tmp/carafe.zip \
    && test -f "/opt/carafe/carafe-${CARAFE_VERSION}/carafe-${CARAFE_VERSION}.jar" \
    && find /opt/carafe -type d -path '*/bin/*' \( -name macos -o -name windows \) -prune -exec rm -rf {} + \
    && chmod -R u=rwX,go=rX /opt/carafe \
    && find /opt/carafe -type f -path '*/bin/*' -exec chmod a+x {} +

# PyTorch build to install: "cpu" (default, the slim image) or "cu121" / "cu118"
# (CUDA builds for NVIDIA GPUs, several GB larger).
ARG TORCH_VARIANT=cpu

# Carafe's installer chooses the PyTorch build from the NVIDIA driver version
# that `nvidia-smi` reports, and installs CPU wheels when nvidia-smi is absent.
# There is never a GPU during `docker build`, so for a CUDA variant a stand-in
# nvidia-smi reports a driver version in the range the installer maps to that
# variant (>= 531.14 -> cu121, >= 522.06 -> cu118). It exists only in this
# builder stage; at runtime the NVIDIA container runtime supplies the real one.
RUN case "${TORCH_VARIANT}" in \
        cpu)   exit 0 ;; \
        cu121) driver=535.00 ;; \
        cu118) driver=525.00 ;; \
        *) echo "Unsupported TORCH_VARIANT: ${TORCH_VARIANT} (expected cpu, cu121 or cu118)" >&2; exit 1 ;; \
    esac \
    && printf '#!/bin/sh\necho %s\n' "${driver}" > /usr/local/bin/nvidia-smi \
    && chmod +x /usr/local/bin/nvidia-smi

# Carafe's installer downloads uv, a uv-managed CPython and every Python
# dependency into ${CARAFE_RUNTIME_HOME}/.carafe. No system Python is needed.
# The torch check fails the build if the installer did not pick the requested
# PyTorch build (for example if a new Carafe release changes its selection rules).
# Afterwards: record what was actually installed (the upstream dependency set
# is not fully pinned), then remove uv and its download cache, which are only
# used at install time, and JavaScript source maps, which are debugging aids
# for the browser GUIs of some Python packages and unused in a headless image.
RUN mkdir -p "${CARAFE_RUNTIME_HOME}" "${CARAFE_UV_PYTHON_INSTALL_DIR}" \
    && cd "/opt/carafe/carafe-${CARAFE_VERSION}" \
    && HOME="${CARAFE_RUNTIME_HOME}" \
       UV_PYTHON_INSTALL_DIR="${CARAFE_UV_PYTHON_INSTALL_DIR}" \
       JAVA_TOOL_OPTIONS="-Duser.home=${CARAFE_RUNTIME_HOME}" \
        java -cp "carafe-${CARAFE_VERSION}.jar" main.java.util.PyInstaller "${CARAFE_RUNTIME_HOME}/.carafe" \
    && test -x "${CARAFE_RUNTIME_HOME}/.carafe/.venv/bin/python3" \
    && "${CARAFE_RUNTIME_HOME}/.carafe/.venv/bin/python3" -c "import sys, torch; v = torch.__version__; print('Installed torch', v); sys.exit(0 if v.endswith('+${TORCH_VARIANT}') else 'torch build does not match TORCH_VARIANT=${TORCH_VARIANT}')" \
    && "${CARAFE_RUNTIME_HOME}/.carafe/.venv/bin/python3" -m pip freeze > "${CARAFE_RUNTIME_HOME}/python-packages.txt" \
    && test -s "${CARAFE_RUNTIME_HOME}/python-packages.txt" \
    && rm -rf "${CARAFE_RUNTIME_HOME}/.cache" "${CARAFE_RUNTIME_HOME}/.carafe/uv" \
    && find "${CARAFE_RUNTIME_HOME}" -type f -name '*.js.map' -delete

# Pre-download the peptdeep pretrained models to /data/peptdeep.
# Carafe checks /data/peptdeep/pretrained_models/ as a fallback location
# regardless of HOME, and /data survives Apptainer's /tmp overlay.
# Importing the module triggers the download; the test fails the build if it
# did not actually produce the model archive.
RUN mkdir -p /data \
    && HOME=/data "${CARAFE_RUNTIME_HOME}/.carafe/.venv/bin/python3" -c "import peptdeep.pretrained_models" \
    && test -s /data/peptdeep/pretrained_models/pretrained_models.zip \
    && chmod -R a+rX "${CARAFE_RUNTIME_HOME}" /data/peptdeep

# ---------------------------------------------------------------------------
# final image
# ---------------------------------------------------------------------------
FROM base

ARG CARAFE_VERSION
ARG TORCH_VARIANT=cpu

# These are image-level ENV (not set in the entrypoint) so they still apply
# under runtimes that bypass the Docker entrypoint or run as an arbitrary UID.
ENV CARAFE_VERSION=${CARAFE_VERSION} \
    CARAFE_TORCH_VARIANT=${TORCH_VARIANT} \
    HOME=/tmp \
    HF_HOME=/tmp/huggingface \
    PATH="/opt/carafe-home/.carafe/.venv/bin:${PATH}" \
    JAVA_TOOL_OPTIONS="-Duser.home=/opt/carafe-home"

COPY --from=builder /opt/carafe /opt/carafe
COPY --from=builder /opt/carafe-home /opt/carafe-home
COPY --from=builder /data/peptdeep /data/peptdeep
COPY --chmod=755 entrypoint.sh /usr/local/bin/

# Set the working directory
WORKDIR /app

# Set the entrypoint
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
