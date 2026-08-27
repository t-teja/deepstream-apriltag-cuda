#include "cuda_utils.h"
#include <cuda_runtime.h>
#include <cuda_egl_interop.h>

__global__ void rgba_to_yuyv_kernel(const uchar4* rgba, uint8_t* yuyv, int width, int height, int rgba_pitch) {
    int x = blockIdx.x * blockDim.x + threadIdx.x;
    int y = blockIdx.y * blockDim.y + threadIdx.y;

    if (x < width && y < height) {
        int rgba_idx = y * (rgba_pitch / sizeof(uchar4)) + x;
        int yuyv_idx = (y * width + x) * 2;

        uchar4 pixel = rgba[rgba_idx];
        uint8_t gray = static_cast<uint8_t>(0.299f * pixel.x + 0.587f * pixel.y + 0.114f * pixel.z);
        yuyv[yuyv_idx] = gray;
        yuyv[yuyv_idx + 1] = 128;
    }
}

cudaError_t cuda_rgba_to_yuyv(const void* rgba_ptr, uint8_t* yuyv_ptr,
                               int width, int height, int rgba_pitch,
                               cudaStream_t stream) {
    dim3 block(16, 16);
    dim3 grid((width + block.x - 1) / block.x, (height + block.y - 1) / block.y);

    rgba_to_yuyv_kernel<<<grid, block, 0, stream>>>(
        reinterpret_cast<const uchar4*>(rgba_ptr),
        yuyv_ptr, width, height, rgba_pitch
    );

    return cudaGetLastError();
}

CudaEglFrame::CudaEglFrame() : egl_frame_{}, resource_(nullptr), registered_(false) {}

CudaEglFrame::~CudaEglFrame() {
    unregister_resource();
}

bool CudaEglFrame::register_image(EGLImageKHR egl_image) {
    if (registered_) {
        unregister_resource();
    }
    
    CUresult result = cuGraphicsEGLRegisterImage(
        &resource_,
        egl_image,
        CU_GRAPHICS_MAP_RESOURCE_FLAGS_READ_ONLY
    );
    
    if (result != CUDA_SUCCESS) {
        return false;
    }
    
    registered_ = true;
    return true;
}

bool CudaEglFrame::map_resource(cudaStream_t stream) {
    if (!registered_) return false;
    
    CUresult result = cuGraphicsResourceGetMappedEglFrame(&egl_frame_, resource_, 0, 0);
    return result == CUDA_SUCCESS;
}

void CudaEglFrame::unmap_resource() {
}

void CudaEglFrame::unregister_resource() {
    if (registered_) {
        cuGraphicsUnregisterResource(resource_);
        registered_ = false;
        resource_ = nullptr;
    }
}

void* CudaEglFrame::get_device_ptr() const {
    return egl_frame_.frame.pPitch[0];
}

int CudaEglFrame::get_pitch() const {
    return egl_frame_.pitch;
}

int CudaEglFrame::get_width() const {
    return egl_frame_.width;
}

int CudaEglFrame::get_height() const {
    return egl_frame_.height;
}

bool NvmmCudaAccess::map(NvBufSurface *surface, int index) {
    unmap();
    if (!surface || index < 0 ||
        index >= static_cast<int>(surface->numFilled)) {
        return false;
    }

    surface_ = surface;
    index_ = index;
    NvBufSurfaceParams *params = &surface->surfaceList[index];

    // Jetson SURFACE_ARRAY (and DEFAULT-on-Jetson, where dataPtr is null) need
    // EGL interop. dGPU CUDA_DEVICE / UNIFIED already expose a device pointer.
    const bool use_egl =
        surface->memType == NVBUF_MEM_SURFACE_ARRAY || params->dataPtr == nullptr;

    if (use_egl) {
        if (NvBufSurfaceMapEglImage(surface, index) != 0) {
            surface_ = nullptr;
            return false;
        }
        mapped_egl_ = true;

        if (!egl_frame_.register_image(params->mappedAddr.eglImage) ||
            !egl_frame_.map_resource()) {
            unmap();
            return false;
        }

        device_ptr_ = egl_frame_.get_device_ptr();
        pitch_ = egl_frame_.get_pitch();
        return device_ptr_ != nullptr;
    }

    device_ptr_ = params->dataPtr;
    pitch_ = static_cast<int>(params->pitch);
    return device_ptr_ != nullptr && pitch_ > 0;
}

void NvmmCudaAccess::unmap() {
    if (mapped_egl_ && surface_) {
        egl_frame_.unmap_resource();
        egl_frame_.unregister_resource();
        NvBufSurfaceUnMapEglImage(surface_, index_);
        mapped_egl_ = false;
    }
    surface_ = nullptr;
    index_ = 0;
    device_ptr_ = nullptr;
    pitch_ = 0;
}

