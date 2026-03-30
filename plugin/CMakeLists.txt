cmake_minimum_required(VERSION 3.18)
project(nvdsapriltagcuda LANGUAGES CXX CUDA)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CUDA_STANDARD 20)
set(CMAKE_CUDA_STANDARD_REQUIRED ON)

set(CMAKE_CUDA_FLAGS "${CMAKE_CUDA_FLAGS} --std c++20 --expt-relaxed-constexpr -O3")
set(CMAKE_SHARED_LINKER_FLAGS "${CMAKE_SHARED_LINKER_FLAGS} -Wl,--allow-shlib-undefined")

find_package(PkgConfig REQUIRED)
pkg_check_modules(GSTREAMER REQUIRED gstreamer-1.0 gstreamer-base-1.0 gstreamer-video-1.0)
find_package(CUDA REQUIRED)
find_package(glog REQUIRED)

set(DEEPSTREAM_DIR "/opt/nvidia/deepstream/deepstream")

add_definitions(-DPACKAGE="nvdsapriltagcuda")

include_directories(
    ${GSTREAMER_INCLUDE_DIRS}
    ${CUDA_INCLUDE_DIRS}
    ${DEEPSTREAM_DIR}/sources/includes
    /usr/local/include/apriltag_cuda
    /usr/local/include/apriltag
    /usr/local/include/apriltag/common
)

add_library(nvdsapriltagcuda SHARED
    gstnvdsapriltagcuda.cu
    cuda_utils.cu
)

set_target_properties(nvdsapriltagcuda PROPERTIES
    CUDA_SEPARABLE_COMPILATION ON
)

target_link_directories(nvdsapriltagcuda PRIVATE
    ${DEEPSTREAM_DIR}/lib
    /usr/local/lib
    /usr/lib/aarch64-linux-gnu/tegra
    /opt/nvbuf_stubs
    /usr/local/cuda/targets/aarch64-linux/lib/stubs
)

target_link_libraries(nvdsapriltagcuda
    ${GSTREAMER_LIBRARIES}
    ${CUDA_LIBRARIES}
    apriltag_cuda
    apriltag
    glog::glog
    nvbufsurface
    nvbufsurftransform
    nvdsgst_meta
    EGL
    cudart
    cuda
)

install(TARGETS nvdsapriltagcuda
    LIBRARY DESTINATION ${DEEPSTREAM_DIR}/lib/gst-plugins
)

