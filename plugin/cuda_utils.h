#ifndef CUDA_UTILS_H
#define CUDA_UTILS_H

#include <cuda_runtime.h>
#include <cuda.h>
#include <cudaEGL.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <cstdint>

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

#endif

