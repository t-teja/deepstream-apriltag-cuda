#pragma push_macro("__noinline__")
#undef __noinline__
#include <gst/gst.h>
#include <gst/base/gstbasetransform.h>
#include <gst/video/video.h>
#include <nvbufsurface.h>
#include <nvbufsurftransform.h>
#include <gstnvdsmeta.h>
#include <nvdsmeta.h>
#pragma pop_macro("__noinline__")
#include <cuda_runtime.h>
#include <glog/logging.h>
#include <exception>
#include <cstdio>
#include <ctime>
#include <vector>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include "cuda_utils.h"
#include "apriltag_gpu.h"
extern "C" {
#include "apriltag.h"
#include "tag36h11.h"
#include "common/workerpool.h"
}

static int g_fifo_fd = -1;
static char g_fifo_path[256] = "/tmp/apriltag_detections";
static char g_camera_id[64] = "camera_0";

static void init_detection_fifo() {
    const char* camera_id = getenv("CAMERA_ID");
    if (camera_id && camera_id[0] != '\0') {
        snprintf(g_camera_id, sizeof(g_camera_id), "%s", camera_id);
    }
    struct stat st;
    if (stat(g_fifo_path, &st) == 0) {
        if (S_ISFIFO(st.st_mode)) {
            fprintf(stderr, "FIFO already exists, reusing: %s\n", g_fifo_path);
        } else {
            unlink(g_fifo_path);
            if (mkfifo(g_fifo_path, 0666) == -1) {
                fprintf(stderr, "Failed to create FIFO: %s\n", strerror(errno));
                return;
            }
        }
    } else {
        if (mkfifo(g_fifo_path, 0666) == -1 && errno != EEXIST) {
            fprintf(stderr, "Failed to create FIFO: %s\n", strerror(errno));
            return;
        }
    }
    g_fifo_fd = open(g_fifo_path, O_WRONLY | O_NONBLOCK);
    if (g_fifo_fd == -1) {
        fprintf(stderr, "FIFO writer open deferred (reader not ready): %s\n", g_fifo_path);
    } else {
        fprintf(stderr, "FIFO writer connected: %s\n", g_fifo_path);
    }
}

static void write_detection_to_fifo(int tag_id, const float corners[4][2], guint frame_num) {
    static bool first_write = true;
    if (g_fifo_fd == -1) {
        g_fifo_fd = open(g_fifo_path, O_WRONLY | O_NONBLOCK);
        if (g_fifo_fd == -1) return;
        fprintf(stderr, "FIFO writer reconnected\n");
    }

    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);

    char json_buf[512];
    int len = snprintf(json_buf, sizeof(json_buf),
        "{\"ts\":%ld.%03ld,\"frame\":%u,\"camera_id\":\"%s\",\"tag_id\":%d,"
        "\"center\":[%.1f,%.1f],"
        "\"corners\":[[%.1f,%.1f],[%.1f,%.1f],[%.1f,%.1f],[%.1f,%.1f]]}\n",
        ts.tv_sec, ts.tv_nsec / 1000000, frame_num, g_camera_id, tag_id,
        (corners[0][0] + corners[2][0]) / 2, (corners[0][1] + corners[2][1]) / 2,
        corners[0][0], corners[0][1], corners[1][0], corners[1][1],
        corners[2][0], corners[2][1], corners[3][0], corners[3][1]);

    ssize_t ret = write(g_fifo_fd, json_buf, len);
    if (ret > 0 && first_write) {
        fprintf(stderr, "FIFO: First detection written successfully\n");
        first_write = false;
    }
    if (ret == -1 && (errno == EPIPE || errno == EAGAIN)) {
        close(g_fifo_fd);
        g_fifo_fd = -1;
    }
}

struct CachedDetection {
    int tag_id;
    float corners[4][2];
};

static gboolean glog_initialized = FALSE;

GST_DEBUG_CATEGORY_STATIC(gst_nvdsapriltagcuda_debug);
#define GST_CAT_DEFAULT gst_nvdsapriltagcuda_debug

#define GST_TYPE_NVDSAPRILTAGCUDA (gst_nvdsapriltagcuda_get_type())
G_DECLARE_FINAL_TYPE(GstNvDsAprilTagCuda, gst_nvdsapriltagcuda, GST, NVDSAPRILTAGCUDA, GstBaseTransform)

enum {
    PROP_0,
    PROP_DETECTION_INTERVAL
};

#define DEFAULT_DETECTION_INTERVAL 1

struct _GstNvDsAprilTagCuda {
    GstBaseTransform parent;

    gint width;
    gint height;
    gboolean initialized;

    apriltag_family_t *tag_family;
    apriltag_detector_t *tag_detector;
    frc971::apriltag::GpuDetector *gpu_detector;

    uint8_t *yuyv_buffer_device;
    uint8_t *yuyv_buffer_host;
    cudaStream_t cuda_stream;

    NvBufSurface *inter_buf;

    guint detection_interval;
    guint frame_counter;
    std::vector<CachedDetection> *cached_detections;
};

#define NVDSAPRILTAGCUDA_CAPS \
    "video/x-raw(memory:NVMM), format=(string)RGBA"

static GstStaticPadTemplate sink_template = GST_STATIC_PAD_TEMPLATE(
    "sink", GST_PAD_SINK, GST_PAD_ALWAYS, GST_STATIC_CAPS(NVDSAPRILTAGCUDA_CAPS));

static GstStaticPadTemplate src_template = GST_STATIC_PAD_TEMPLATE(
    "src", GST_PAD_SRC, GST_PAD_ALWAYS, GST_STATIC_CAPS(NVDSAPRILTAGCUDA_CAPS));

G_DEFINE_TYPE(GstNvDsAprilTagCuda, gst_nvdsapriltagcuda, GST_TYPE_BASE_TRANSFORM)

static gboolean gst_nvdsapriltagcuda_set_caps(GstBaseTransform *trans, GstCaps *incaps, GstCaps *outcaps) {
    GstNvDsAprilTagCuda *self = GST_NVDSAPRILTAGCUDA(trans);
    GstVideoInfo vinfo;
    
    if (!gst_video_info_from_caps(&vinfo, incaps)) {
        GST_ERROR_OBJECT(self, "Failed to parse caps");
        return FALSE;
    }
    
    self->width = GST_VIDEO_INFO_WIDTH(&vinfo);
    self->height = GST_VIDEO_INFO_HEIGHT(&vinfo);
    
    GST_INFO_OBJECT(self, "Configured for %dx%d", self->width, self->height);
    return TRUE;
}

static gboolean gst_nvdsapriltagcuda_start(GstBaseTransform *trans) {
    GstNvDsAprilTagCuda *self = GST_NVDSAPRILTAGCUDA(trans);

    if (!glog_initialized) {
        google::InitGoogleLogging("nvdsapriltagcuda");
        FLAGS_logtostderr = 1;
        glog_initialized = TRUE;
    }

    self->tag_family = tag36h11_create();
    self->tag_detector = apriltag_detector_create();
    apriltag_detector_add_family(self->tag_detector, self->tag_family);

    self->tag_detector->quad_decimate = 2.0;
    self->tag_detector->quad_sigma = 0.0;
    self->tag_detector->nthreads = 1;
    self->tag_detector->debug = 0;
    self->tag_detector->refine_edges = 1;
    self->tag_detector->qtp.deglitch = 0;
    self->tag_detector->wp = workerpool_create(self->tag_detector->nthreads);

    cudaStreamCreate(&self->cuda_stream);

    init_detection_fifo();

    GST_INFO_OBJECT(self, "AprilTag CUDA detector started");
    return TRUE;
}

static gboolean gst_nvdsapriltagcuda_stop(GstBaseTransform *trans) {
    GstNvDsAprilTagCuda *self = GST_NVDSAPRILTAGCUDA(trans);
    
    if (self->gpu_detector) {
        delete self->gpu_detector;
        self->gpu_detector = nullptr;
    }
    
    if (self->yuyv_buffer_device) {
        cudaFree(self->yuyv_buffer_device);
        self->yuyv_buffer_device = nullptr;
    }

    if (self->yuyv_buffer_host) {
        cudaFreeHost(self->yuyv_buffer_host);
        self->yuyv_buffer_host = nullptr;
    }

    if (self->cuda_stream) {
        cudaStreamDestroy(self->cuda_stream);
        self->cuda_stream = nullptr;
    }
    
    if (self->tag_detector) {
        if (self->tag_detector->wp) {
            workerpool_destroy(self->tag_detector->wp);
            self->tag_detector->wp = nullptr;
        }
        apriltag_detector_destroy(self->tag_detector);
        self->tag_detector = nullptr;
    }
    
    if (self->tag_family) {
        tag36h11_destroy(self->tag_family);
        self->tag_family = nullptr;
    }
    
    if (self->inter_buf) {
        NvBufSurfaceDestroy(self->inter_buf);
        self->inter_buf = nullptr;
    }

    if (self->cached_detections) {
        delete self->cached_detections;
        self->cached_detections = nullptr;
    }

    self->initialized = FALSE;
    GST_INFO_OBJECT(self, "AprilTag CUDA detector stopped");
    return TRUE;
}

static void log_detection_with_timestamp(int tag_id, const float corners[4][2], guint frame_num) {
    write_detection_to_fifo(tag_id, corners, frame_num);
}

static void add_obj_meta(NvDsBatchMeta *batch_meta, NvDsFrameMeta *frame_meta,
                         const CachedDetection &det) {
    NvDsObjectMeta *obj_meta = nvds_acquire_obj_meta_from_pool(batch_meta);
    if (!obj_meta) return;

    float min_x = det.corners[0][0], max_x = det.corners[0][0];
    float min_y = det.corners[0][1], max_y = det.corners[0][1];
    for (int j = 1; j < 4; j++) {
        if (det.corners[j][0] < min_x) min_x = det.corners[j][0];
        if (det.corners[j][0] > max_x) max_x = det.corners[j][0];
        if (det.corners[j][1] < min_y) min_y = det.corners[j][1];
        if (det.corners[j][1] > max_y) max_y = det.corners[j][1];
    }

    float center_x = (min_x + max_x) / 2.0f;
    float center_y = (min_y + max_y) / 2.0f;

    obj_meta->unique_component_id = 0x100;
    obj_meta->class_id = 0;
    obj_meta->object_id = det.tag_id;
    obj_meta->confidence = 1.0f;

    NvOSD_RectParams *rect = &obj_meta->rect_params;
    rect->left = min_x;
    rect->top = min_y;
    rect->width = max_x - min_x;
    rect->height = max_y - min_y;
    rect->border_width = 3;
    rect->border_color = (NvOSD_ColorParams){0.0, 1.0, 0.0, 1.0};
    rect->has_bg_color = 0;

    NvOSD_TextParams *text = &obj_meta->text_params;
    text->display_text = g_strdup_printf("ID:%d C:(%.0f,%.0f)", det.tag_id, center_x, center_y);
    text->x_offset = min_x;
    text->y_offset = min_y > 25 ? min_y - 25 : min_y + rect->height + 5;
    text->font_params.font_name = (gchar*)"Serif";
    text->font_params.font_size = 14;
    text->font_params.font_color = (NvOSD_ColorParams){1.0, 1.0, 0.0, 1.0};
    text->set_bg_clr = 1;
    text->text_bg_clr = (NvOSD_ColorParams){0.0, 0.0, 0.0, 0.7};

    nvds_add_obj_meta_to_frame(frame_meta, obj_meta, NULL);
}

static GstFlowReturn gst_nvdsapriltagcuda_transform_ip(GstBaseTransform *trans, GstBuffer *buf) {
    GstNvDsAprilTagCuda *self = GST_NVDSAPRILTAGCUDA(trans);
    GstMapInfo map_info;
    NvBufSurface *surface = nullptr;

    self->frame_counter++;
    gboolean should_detect = (self->frame_counter % self->detection_interval == 0);

    if (!gst_buffer_map(buf, &map_info, GST_MAP_READ)) {
        GST_ERROR_OBJECT(self, "Failed to map buffer");
        return GST_FLOW_ERROR;
    }

    surface = (NvBufSurface *)map_info.data;
    gst_buffer_unmap(buf, &map_info);

    if (!surface || surface->numFilled == 0) {
        return GST_FLOW_OK;
    }

    NvBufSurfaceParams *surf_params = &surface->surfaceList[0];
    int width = surf_params->width;
    int height = surf_params->height;

    if (!self->initialized) {
        cudaSetDevice(0);
        cudaDeviceSynchronize();

        size_t yuyv_size = width * height * 2;
        cudaError_t err = cudaMalloc(&self->yuyv_buffer_device, yuyv_size);
        if (err != cudaSuccess) {
            GST_ERROR_OBJECT(self, "cudaMalloc failed: %s", cudaGetErrorString(err));
            return GST_FLOW_ERROR;
        }

        cudaError_t host_err = cudaMallocHost((void**)&self->yuyv_buffer_host, yuyv_size);
        if (host_err != cudaSuccess) {
            GST_ERROR_OBJECT(self, "cudaMallocHost failed: %s", cudaGetErrorString(host_err));
            return GST_FLOW_ERROR;
        }
        memset(self->yuyv_buffer_host, 0, yuyv_size);

        frc971::apriltag::CameraMatrix cam = {640.0, 640.0, 360.0, 360.0};
        frc971::apriltag::DistCoeffs dist = {0, 0, 0, 0, 0};

        GST_INFO_OBJECT(self, "Creating GpuDetector for %dx%d", width, height);
        self->gpu_detector = new frc971::apriltag::GpuDetector(
            width, height, self->tag_detector, cam, dist);
        GST_INFO_OBJECT(self, "GpuDetector created successfully");

        self->initialized = TRUE;
        GST_INFO_OBJECT(self, "GPU detector initialized for %dx%d (detection-interval=%u)",
                        width, height, self->detection_interval);
    }

    if (should_detect) {
        if (NvBufSurfaceMapEglImage(surface, 0) != 0) {
            GST_ERROR_OBJECT(self, "Failed to map EGL image");
            return GST_FLOW_ERROR;
        }

        CudaEglFrame egl_frame;
        EGLImageKHR egl_image = surf_params->mappedAddr.eglImage;

        if (!egl_frame.register_image(egl_image)) {
            GST_ERROR_OBJECT(self, "Failed to register EGL image");
            NvBufSurfaceUnMapEglImage(surface, 0);
            return GST_FLOW_ERROR;
        }

        if (!egl_frame.map_resource(self->cuda_stream)) {
            GST_ERROR_OBJECT(self, "Failed to map CUDA resource");
            NvBufSurfaceUnMapEglImage(surface, 0);
            return GST_FLOW_ERROR;
        }

        cuda_rgba_to_yuyv(egl_frame.get_device_ptr(), self->yuyv_buffer_device,
                          width, height, egl_frame.get_pitch(), self->cuda_stream);

        cudaError_t sync_err = cudaStreamSynchronize(self->cuda_stream);
        if (sync_err != cudaSuccess) {
            GST_ERROR_OBJECT(self, "cudaStreamSynchronize failed: %s", cudaGetErrorString(sync_err));
        }

        size_t yuyv_size = width * height * 2;
        cudaError_t copy_err = cudaMemcpy(self->yuyv_buffer_host, self->yuyv_buffer_device,
                                           yuyv_size, cudaMemcpyDeviceToHost);
        if (copy_err != cudaSuccess) {
            GST_ERROR_OBJECT(self, "cudaMemcpy D2H failed: %s", cudaGetErrorString(copy_err));
        }

        egl_frame.unmap_resource();
        egl_frame.unregister_resource();
        NvBufSurfaceUnMapEglImage(surface, 0);

        cudaDeviceSynchronize();

        try {
            self->gpu_detector->Detect(self->yuyv_buffer_host);
        } catch (const std::exception& e) {
            GST_ERROR_OBJECT(self, "Detect threw exception: %s", e.what());
            return GST_FLOW_ERROR;
        } catch (...) {
            GST_ERROR_OBJECT(self, "Detect threw unknown exception");
            return GST_FLOW_ERROR;
        }

        const zarray_t *detections = self->gpu_detector->Detections();
        int num_detections = zarray_size(detections);

        GST_DEBUG_OBJECT(self, "AprilTag detections: %d (frame %u)", num_detections, self->frame_counter);

        self->cached_detections->clear();
        for (int i = 0; i < num_detections; i++) {
            apriltag_detection_t *det;
            zarray_get(detections, i, &det);

            CachedDetection cached;
            cached.tag_id = det->id;
            for (int j = 0; j < 4; j++) {
                cached.corners[j][0] = det->p[j][0];
                cached.corners[j][1] = det->p[j][1];
            }
            self->cached_detections->push_back(cached);
        }

        self->gpu_detector->ReinitializeDetections();
    }

    if (!self->cached_detections->empty()) {
        NvDsBatchMeta *batch_meta = gst_buffer_get_nvds_batch_meta(buf);
        if (batch_meta && batch_meta->frame_meta_list) {
            NvDsFrameMeta *frame_meta = (NvDsFrameMeta *)batch_meta->frame_meta_list->data;

            for (const auto &cached : *self->cached_detections) {
                log_detection_with_timestamp(cached.tag_id, cached.corners, self->frame_counter);
                add_obj_meta(batch_meta, frame_meta, cached);
            }
        }
    }

    return GST_FLOW_OK;
}

static void gst_nvdsapriltagcuda_set_property(GObject *object, guint prop_id,
                                               const GValue *value, GParamSpec *pspec) {
    GstNvDsAprilTagCuda *self = GST_NVDSAPRILTAGCUDA(object);
    switch (prop_id) {
        case PROP_DETECTION_INTERVAL:
            self->detection_interval = g_value_get_uint(value);
            if (self->detection_interval < 1) self->detection_interval = 1;
            GST_INFO_OBJECT(self, "Detection interval set to %u", self->detection_interval);
            break;
        default:
            G_OBJECT_WARN_INVALID_PROPERTY_ID(object, prop_id, pspec);
            break;
    }
}

static void gst_nvdsapriltagcuda_get_property(GObject *object, guint prop_id,
                                               GValue *value, GParamSpec *pspec) {
    GstNvDsAprilTagCuda *self = GST_NVDSAPRILTAGCUDA(object);
    switch (prop_id) {
        case PROP_DETECTION_INTERVAL:
            g_value_set_uint(value, self->detection_interval);
            break;
        default:
            G_OBJECT_WARN_INVALID_PROPERTY_ID(object, prop_id, pspec);
            break;
    }
}

static void gst_nvdsapriltagcuda_class_init(GstNvDsAprilTagCudaClass *klass) {
    GObjectClass *gobject_class = G_OBJECT_CLASS(klass);
    GstElementClass *element_class = GST_ELEMENT_CLASS(klass);
    GstBaseTransformClass *transform_class = GST_BASE_TRANSFORM_CLASS(klass);

    gobject_class->set_property = gst_nvdsapriltagcuda_set_property;
    gobject_class->get_property = gst_nvdsapriltagcuda_get_property;

    g_object_class_install_property(gobject_class, PROP_DETECTION_INTERVAL,
        g_param_spec_uint("detection-interval", "Detection Interval",
            "Process detection every N frames (1 = every frame)",
            1, 60, DEFAULT_DETECTION_INTERVAL,
            (GParamFlags)(G_PARAM_READWRITE | G_PARAM_STATIC_STRINGS)));

    gst_element_class_add_static_pad_template(element_class, &sink_template);
    gst_element_class_add_static_pad_template(element_class, &src_template);

    gst_element_class_set_static_metadata(element_class,
        "NVIDIA DeepStream AprilTag CUDA Detector",
        "Filter/Video",
        "Detects AprilTags using CUDA acceleration",
        "DeepStream");

    transform_class->set_caps = GST_DEBUG_FUNCPTR(gst_nvdsapriltagcuda_set_caps);
    transform_class->start = GST_DEBUG_FUNCPTR(gst_nvdsapriltagcuda_start);
    transform_class->stop = GST_DEBUG_FUNCPTR(gst_nvdsapriltagcuda_stop);
    transform_class->transform_ip = GST_DEBUG_FUNCPTR(gst_nvdsapriltagcuda_transform_ip);

    transform_class->passthrough_on_same_caps = TRUE;
}

static void gst_nvdsapriltagcuda_init(GstNvDsAprilTagCuda *self) {
    self->width = 0;
    self->height = 0;
    self->initialized = FALSE;
    self->tag_family = nullptr;
    self->tag_detector = nullptr;
    self->gpu_detector = nullptr;
    self->yuyv_buffer_device = nullptr;
    self->yuyv_buffer_host = nullptr;
    self->cuda_stream = nullptr;
    self->inter_buf = nullptr;
    self->detection_interval = DEFAULT_DETECTION_INTERVAL;
    self->frame_counter = 0;
    self->cached_detections = new std::vector<CachedDetection>();

    gst_base_transform_set_in_place(GST_BASE_TRANSFORM(self), TRUE);
}

static gboolean plugin_init(GstPlugin *plugin) {
    GST_DEBUG_CATEGORY_INIT(gst_nvdsapriltagcuda_debug, "nvdsapriltagcuda", 0, "AprilTag CUDA");

    return gst_element_register(plugin, "nvdsapriltagcuda", GST_RANK_NONE, GST_TYPE_NVDSAPRILTAGCUDA);
}

GST_PLUGIN_DEFINE(
    GST_VERSION_MAJOR,
    GST_VERSION_MINOR,
    nvdsapriltagcuda,
    "NVIDIA DeepStream AprilTag CUDA Detector",
    plugin_init,
    "1.0",
    "Proprietary",
    "DeepStream",
    "https://developer.nvidia.com/deepstream-sdk"
)

