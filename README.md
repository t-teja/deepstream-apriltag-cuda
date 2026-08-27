# deepstream-apriltag-cuda

NVIDIA DeepStream GStreamer plugin for AprilTag detection on CUDA (`nvdsapriltagcuda`).

The detection pipeline (threshold, connected-component labeling, quad fitting, decode) runs on the GPU. Based on [apriltags_cuda](https://github.com/Team766/apriltags_cuda) by FRC Team 766 / Team 971.

## Status

| Platform | Status |
|---|---|
| Jetson Orin NX / AGX (JetPack 6, DeepStream 7.1) | Tested. 8× 1080p RTSP on Orin NX 16 GB: CPU &lt; 20%, GPU ~40%. |
| x86_64 + NVIDIA dGPU (DeepStream 7.1) | **Untested.** Build and NVMM mapping support is in this branch. Not verified on hardware. |

x86_64 support is experimental. CUDA kernels are the same; the dGPU path uses `NvBufSurface.dataPtr` instead of Jetson EGL interop. Reports and logs welcome.

## Requirements

- DeepStream 7.1, CUDA 12.x, CMake 3.18+
- Jetson: JetPack 6.x, compute capability `sm_87`
- x86: NVIDIA dGPU (Turing / Ampere / Ada, e.g. RTX 4060 `sm_89`), Ubuntu 22.04

DeepStream 7.1 targets Ubuntu 22.04. On Ubuntu 20.04, use Docker. The host still needs a recent NVIDIA driver (535+; NVIDIA documents 560.35.03 for RTX GPUs with DS 7.1).

## Build (Docker)

```bash
docker build -t nvds-apriltag-cuda:latest .
docker run --rm --runtime=nvidia --gpus all nvds-apriltag-cuda:latest
```

The Dockerfile selects CUDA architectures from the build machine: `87` on Jetson, `75;80;86;89` on x86.

## Build (native)

```bash
sudo apt-get install -y build-essential pkg-config git wget \
  libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev libgoogle-glog-dev

git clone --depth 1 --branch 3.3.0 https://github.com/cgpadwick/apriltag.git
cd apriltag && mkdir build && cd build
cmake -DCMAKE_BUILD_TYPE=Release -DBUILD_EXAMPLES=OFF ..
make -j$(nproc) && sudo make install && sudo ldconfig && cd ../../

git clone --depth 1 --branch v2.3.2 https://github.com/NVIDIA/cccl.git /opt/cccl

cd apriltags_cuda
cp CMakeLists_minimal.txt CMakeLists.txt
mkdir build && cd build
cmake -DCMAKE_BUILD_TYPE=Release -DCCCL_DIR=/opt/cccl ..
make -j$(nproc) && sudo make install && sudo ldconfig && cd ../../

cd plugin && mkdir build && cd build
cmake ..
make -j$(nproc) && sudo make install
```

Optional: `-DCMAKE_CUDA_ARCHITECTURES=87` (Orin) or `89` (Ada / RTX 4060).

```bash
export GST_PLUGIN_PATH=/opt/nvidia/deepstream/deepstream/lib/gst-plugins:$GST_PLUGIN_PATH
gst-inspect-1.0 nvdsapriltagcuda
```

## Run

Jetson:

```bash
gst-launch-1.0 \
  rtspsrc location=rtsp://<ip>:<port>/<path> latency=100 ! \
  rtph264depay ! h264parse ! nvv4l2decoder ! \
  nvstreammux name=mux batch-size=1 width=1920 height=1080 ! \
  nvdsapriltagcuda detection-interval=3 ! \
  nvdsosd ! nvegltransform ! nveglglessink
```

x86 (no `nvegltransform`):

```bash
gst-launch-1.0 \
  rtspsrc location=rtsp://<ip>:<port>/<path> latency=100 ! \
  rtph264depay ! h264parse ! nvv4l2decoder ! \
  nvstreammux name=mux batch-size=1 width=1920 height=1080 ! \
  nvdsapriltagcuda detection-interval=3 ! \
  nvdsosd ! nveglglessink
```

`detection-interval=1` runs every frame. Higher values reuse the last result for OSD.

Detections are also written as JSON to `/tmp/apriltag_detections_<CAMERA_ID>` (`CAMERA_ID` env, default `0`).

## Credits

GPU detector: [apriltags_cuda](https://github.com/Team766/apriltags_cuda) (MIT). DeepStream plugin and Jetson/dGPU integration by [t-teja](https://github.com/t-teja). Companion VPI/PVA plugin: [deepstream-apriltag-vpi](https://github.com/t-teja/deepstream-apriltag-vpi).
