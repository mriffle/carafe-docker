# carafe-docker

Docker images for [Carafe](https://github.com/Noble-Lab/Carafe), a tool that builds experiment-specific in silico spectral libraries for DIA proteomics.

This repository only packages Carafe. It downloads an official Carafe release, lets Carafe's own installer set up its Python environment, bakes in the pretrained models, and publishes the result. The images are meant to be run by workflow engines such as Nextflow, under Docker or Apptainer, as any user ID.

## Images

Each Carafe release is published as two images, to both Docker Hub and Quay:

| Image | Tags | For | Size (download) |
|---|---|---|---|
| CPU | `<version>`, `latest` | Any x86-64 host | 2.4 GB (0.85 GB) |
| GPU | `<version>-gpu`, `latest-gpu` | Hosts with an NVIDIA GPU | 6.8 GB (3.5 GB) |

```
mriffle/carafe:2.2.0          quay.io/protio/carafe:2.2.0
mriffle/carafe:2.2.0-gpu      quay.io/protio/carafe:2.2.0-gpu
```

`latest` and `latest-gpu` always point at the newest Carafe version published here. For reproducible work, use a version tag.

The two images differ only in their PyTorch build. They are separate because the CUDA libraries add more than 4 GB.

## Running Carafe

The images have no default command. Pass the full Carafe command line; the JAR is at `/opt/carafe/carafe-<version>/carafe-<version>.jar`.

Show Carafe's help:

```bash
docker run --rm mriffle/carafe:2.2.0 \
    java -Djava.awt.headless=true -jar /opt/carafe/carafe-2.2.0/carafe-2.2.0.jar -h
```

Build a spectral library from a FASTA file using the pretrained models, with the current directory mounted for input and output:

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/work" -w /work mriffle/carafe:2.2.0 \
    java -Djava.awt.headless=true -jar /opt/carafe/carafe-2.2.0/carafe-2.2.0.jar \
    -db proteins.fasta -o library \
    -mode general -enzyme 2 -miss_c 1 -fixMod 1 -varMod 0 -maxVar 1 \
    -minLength 7 -maxLength 35 -min_pep_mz 400 -max_pep_mz 1000 -min_mz 200 \
    -lf_type diann -lf_top_n_frag 20 -lf_frag_n_min 2 \
    -nce 27 -ms_instrument Lumos
```

See the [Carafe documentation](https://github.com/Noble-Lab/Carafe) for all options, including fine-tuning the models on your own DIA data (`-i`, `-ms`).

Under Apptainer:

```bash
apptainer exec docker://mriffle/carafe:2.2.0 \
    java -Djava.awt.headless=true -jar /opt/carafe/carafe-2.2.0/carafe-2.2.0.jar -h
```

## Using a GPU

Use the `-gpu` image and expose the GPU to the container:

```bash
docker run --rm --gpus all --user "$(id -u):$(id -g)" -v "$PWD:/work" -w /work mriffle/carafe:2.2.0-gpu \
    java -Djava.awt.headless=true -jar /opt/carafe/carafe-2.2.0/carafe-2.2.0.jar <Carafe arguments>
```

With Apptainer, add `--nv`:

```bash
apptainer exec --nv docker://mriffle/carafe:2.2.0-gpu \
    java -Djava.awt.headless=true -jar /opt/carafe/carafe-2.2.0/carafe-2.2.0.jar <Carafe arguments>
```

On Windows Subsystem for Linux (WSL2), `--nv` alone does not give the container a working driver, and Carafe falls back to CPU. Bind the WSL driver libraries as well:

```bash
apptainer exec --nv --bind /usr/lib/wsl:/usr/lib/wsl --env LD_LIBRARY_PATH=/usr/lib/wsl/lib \
    docker://mriffle/carafe:2.2.0-gpu java ...
```

Carafe uses a GPU automatically when one is available. No Carafe option is needed.

**What the host must provide**

- An NVIDIA GPU from roughly the GTX 900 series through the RTX 40 series, or a data-center equivalent. Carafe pins PyTorch 2.5.1, which **cannot use newer architectures such as the RTX 50 series**.
- An NVIDIA driver for CUDA 12.1: version 530.30.02 or newer is recommended on Linux, and 525 is the minimum NVIDIA lists for CUDA 12. The CUDA libraries are inside the image; no CUDA toolkit is needed on the host.
- The [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/) for Docker, or `--nv` for Apptainer.

**Check that the GPU was actually used.** If Carafe cannot use the GPU for any reason (no GPU exposed, driver too old, unsupported card), it does not fail. It runs on CPU instead. Its output says which happened:

```
GPU is enabled!                            <- running on the GPU
GPU is not available! Use CPU instead.     <- running on CPU
```

The GPU image therefore also works on a host without a GPU, where it produces the same results as the CPU image.

**What to expect.** On one test, fine-tuning both models on a single human DIA run and predicting a library for a 20,661-protein FASTA took about 50 minutes on 12 CPU cores and about 8 minutes on an RTX 4090. Carafe scales its work to the GPU's memory, so smaller cards gain less. Libraries computed on a GPU are not bit-for-bit identical to those computed on CPU, but they agree closely; details are in [SPECIFICATION.md](SPECIFICATION.md#running-on-a-gpu).

GPU execution has been tested on that one machine, under Docker and under Apptainer, both on WSL2. Other GPUs, and Apptainer's `--nv` on a native Linux host, are expected to work but have not been tested.

## Notes for workflow authors

- The images run correctly as an arbitrary non-root user ID, and do not depend on the Docker entrypoint being honored.
- The pretrained models are inside the image, so Carafe needs no network access at run time.
- Under Docker, `HOME` is `/tmp` inside the container; under Apptainer it is your own home directory. Either way, write results to a mounted directory.
- `CARAFE_VERSION` is set in the image, so a script can refer to `/opt/carafe/carafe-${CARAFE_VERSION}/carafe-${CARAFE_VERSION}.jar`.
- `/opt/carafe-home/python-packages.txt` lists the Python packages in that particular image.
- The images are x86-64 only.

## Building and testing

Requires Docker. The Carafe version is always given explicitly.

```bash
./build.sh 2.2.0                         # build the CPU image
./build.sh 2.2.0 --gpu                   # build the GPU image

./test/test_carafe_image.sh 2.2.0        # build and test the CPU image
./test/test_carafe_image.sh 2.2.0 --gpu  # build and test the GPU image (needs an NVIDIA GPU)
```

The tests check the image's structure and run Carafe end to end on a small bundled FASTA, with networking disabled. CI runs the CPU test on every push.

Publishing a new Carafe version, both images, with `latest` and `latest-gpu` moved to it:

```bash
./build.sh <version> --push --latest-tag
./build.sh <version> --gpu --push --latest-tag
```

[SPECIFICATION.md](SPECIFICATION.md) describes the build, the tests, the tagging rules, and the reasons behind the design in detail.

## License

The contents of this repository are licensed under the Apache License 2.0; see [LICENSE](LICENSE). Carafe and the software inside the images have their own licenses.
