#ifndef CUDA_UTILS_H
#define CUDA_UTILS_H

#include <cuda_runtime.h>
#include <cuda.h>
#include <cudaEGL.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <cstdint>

#pragma push_macro("__noinline__")
#undef __noinline__
#include <nvbufsurface.h>
#pragma pop_macro("__noinline__")

cudaError_t cuda_rgba_to_yuyv(const void* rgba_ptr, uint8_t* yuyv_ptr,
                               int width, int height, int rgba_pitch,
                               cudaStream_t stream = 0);

class CudaEglFrame {
public:
    CudaEglFrame();
    ~CudaEglFrame();
    
    bool register_image(EGLImageKHR egl_image);
    bool map_resource(cudaStream_t stream = 0);
    void unmap_resource();
    void unregister_resource();
    
    void* get_device_ptr() const;
    int get_pitch() const;
    int get_width() const;
    int get_height() const;

private:
    CUeglFrame egl_frame_;
    CUgraphicsResource resource_;
    bool registered_;
};

// Maps an NvBufSurface frame to a CUDA device pointer on both Jetson and dGPU.
// Jetson SURFACE_ARRAY buffers go through EGL interop; x86 CUDA_DEVICE /
// CUDA_UNIFIED buffers expose dataPtr directly.
class NvmmCudaAccess {
public:
    NvmmCudaAccess() = default;
    ~NvmmCudaAccess() { unmap(); }
    NvmmCudaAccess(const NvmmCudaAccess &) = delete;
    NvmmCudaAccess &operator=(const NvmmCudaAccess &) = delete;

    bool map(NvBufSurface *surface, int index);
    void unmap();

    void *device_ptr() const { return device_ptr_; }
    int pitch() const { return pitch_; }

private:
    NvBufSurface *surface_ = nullptr;
    int index_ = 0;
    bool mapped_egl_ = false;
    CudaEglFrame egl_frame_;
    void *device_ptr_ = nullptr;
    int pitch_ = 0;
};

#endif

