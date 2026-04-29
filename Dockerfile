FROM nvcr.io/nvidia/deepstream:7.1-samples-multiarch

ENV DEBIAN_FRONTEND=noninteractive

# System dependencies
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      build-essential pkg-config git wget gnupg ca-certificates \
      libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
      libgoogle-glog-dev libgtest-dev \
      python3 python3-gi python3-gst-1.0 gir1.2-gstreamer-1.0 && \
    rm -rf /var/lib/apt/lists/*

# CMake 3.28 (DeepStream base image ships an older version)
RUN wget -qO- https://github.com/Kitware/CMake/releases/download/v3.28.0/cmake-3.28.0-linux-aarch64.tar.gz | tar -xz -C /opt && \
    ln -sf /opt/cmake-3.28.0-linux-aarch64/bin/cmake /usr/local/bin/cmake && \
    ln -sf /opt/cmake-3.28.0-linux-aarch64/bin/ctest /usr/local/bin/ctest && \
    ln -sf /opt/cmake-3.28.0-linux-aarch64/bin/cpack /usr/local/bin/cpack

# CUDA 12.6 toolkit (nvcc + dev headers) from NVIDIA repo
RUN wget -qO- https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/arm64/3bf863cc.pub | apt-key add - && \
    echo "deb https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/arm64/ /" > /etc/apt/sources.list.d/cuda.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends cuda-nvcc-12-6 cuda-cudart-dev-12-6 && \
    rm -rf /var/lib/apt/lists/*

# Build and install the apriltag C library (cgpadwick fork, tag 3.3.0)
WORKDIR /opt/apriltag_build
RUN git clone --depth 1 --branch 3.3.0 https://github.com/cgpadwick/apriltag.git && \
    cd apriltag && mkdir build && cd build && \
    cmake -DCMAKE_BUILD_TYPE=Release -DBUILD_EXAMPLES=OFF .. && \
    make -j$(nproc) && make install && \
    ldconfig

# Clone NVIDIA CCCL (CUB + Thrust + libcudacxx headers)
RUN git clone --depth 1 --branch v2.3.2 https://github.com/NVIDIA/cccl.git /opt/cccl

# Build the apriltag_cuda library (minimal build - no OpenCV/WPILib/NetworkTables)
WORKDIR /workspace
COPY apriltags_cuda /workspace/apriltags_cuda

WORKDIR /workspace/apriltags_cuda
ENV PATH=/usr/local/cuda/bin:${PATH}
ENV LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH}
ENV CUDAToolkit_ROOT=/usr/local/cuda

# Use CMakeLists_minimal.txt which strips out all non-essential dependencies
RUN cp CMakeLists_minimal.txt CMakeLists.txt && \
    mkdir -p build && cd build && \
    cmake -DCMAKE_BUILD_TYPE=Release \
          -DCMAKE_CUDA_ARCHITECTURES=87 \
          -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc \
          -DCCCL_DIR=/opt/cccl \
          .. && \
    make -j$(nproc) && \
    make install

# Stub NvBufSurface libs for link resolution inside Docker
# (the real implementations are provided by the Jetson driver stack at runtime)
RUN mkdir -p /opt/nvbuf_stubs && \
    echo 'void NvBufSurfaceMapEglImage() {} void NvBufSurfaceUnMapEglImage() {} void NvBufSurfaceDestroy() {} void NvBufSurfaceCreate() {}' | \
    gcc -x c -shared -o /opt/nvbuf_stubs/libnvbufsurface.so - && \
    echo 'void NvBufSurfTransformSetSessionParams() {} void NvBufSurfTransform() {}' | \
    gcc -x c -shared -o /opt/nvbuf_stubs/libnvbufsurftransform.so -

# Build and install the GStreamer DeepStream plugin
WORKDIR /workspace/plugin
COPY plugin /workspace/plugin

RUN mkdir -p build && cd build && \
    cmake .. && \
    make -j$(nproc) && \
    make install

COPY src /workspace/src
RUN chmod +x /workspace/src/start_pipelines.sh

ENV GST_PLUGIN_PATH=/opt/nvidia/deepstream/deepstream/lib/gst-plugins

CMD ["/workspace/src/start_pipelines.sh"]

