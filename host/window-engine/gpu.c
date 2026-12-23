#include "engine.h"

#include <stdio.h>
#include <stdlib.h>

#include <drm_fourcc.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_drm.h>
#include <libavutil/hwcontext_vaapi.h>
#include <va/va_drmcommon.h>

#include "linux-dmabuf-v1.h"

static char problem[256];

const char *gpu_problem(void) { return problem; }

AVBufferRef *gpu_device(void) {
    static AVBufferRef *device;
    static bool tried;
    if (tried) return device;
    tried = true;
    const char *node = getenv("DIARCHY_RENDER_NODE");
    int error = av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VAAPI, node, NULL, 0);
    if (error < 0)
        snprintf(problem, sizeof problem, "The host's graphics card has no video encoder that Diarchy can use (%s)",
                 av_err2str(error));
    return device;
}

AVBufferRef *gpu_surfaces(uint32_t format, int width, int height, int count, const uint64_t *modifiers, int modifier_count) {
    enum AVPixelFormat pixels = format == DRM_FORMAT_XBGR2101010 || format == DRM_FORMAT_ABGR2101010 ? AV_PIX_FMT_X2BGR10
                                : format == DRM_FORMAT_XBGR8888 || format == DRM_FORMAT_ABGR8888     ? AV_PIX_FMT_RGB0
                                                                                                     : AV_PIX_FMT_BGR0;
    AVBufferRef *device = gpu_device(), *surfaces = device ? av_hwframe_ctx_alloc(device) : NULL;
    if (!surfaces) return NULL;
    AVHWFramesContext *context = (AVHWFramesContext *)surfaces->data;
    context->format = AV_PIX_FMT_VAAPI;
    context->sw_format = pixels;
    context->width = width;
    context->height = height;
    context->initial_pool_size = count;
    VADRMFormatModifierList list = {.num_modifiers = modifier_count, .modifiers = (uint64_t *)modifiers};
    VASurfaceAttrib attribute = {
        .type = VASurfaceAttribDRMFormatModifiers,
        .flags = VA_SURFACE_ATTRIB_SETTABLE,
        .value = {.type = VAGenericValueTypePointer, .value.p = &list},
    };
    AVVAAPIFramesContext *vaapi = context->hwctx;
    vaapi->attributes = &attribute;
    vaapi->nb_attributes = modifier_count > 0;
    int error = av_hwframe_ctx_init(surfaces);
    if (error < 0) {
        note("cannot allocate %d surfaces of %dx%d: %s", count, width, height, av_err2str(error));
        av_buffer_unref(&surfaces);
    }
    return surfaces;
}

struct wl_buffer *gpu_wl_buffer(AVFrame *surface, uint32_t format) {
    AVFrame *exported = av_frame_alloc();
    if (!exported) return NULL;
    exported->format = AV_PIX_FMT_DRM_PRIME;
    struct wl_buffer *buffer = NULL;
    int error = av_hwframe_map(exported, surface, AV_HWFRAME_MAP_READ | AV_HWFRAME_MAP_WRITE);
    if (error < 0) {
        note("cannot share a surface: %s", av_err2str(error));
    } else {
        const AVDRMFrameDescriptor *drm = (const AVDRMFrameDescriptor *)exported->data[0];
        const AVDRMLayerDescriptor *layer = &drm->layers[0];
        struct zwp_linux_buffer_params_v1 *params = zwp_linux_dmabuf_v1_create_params(wayland.dmabuf);
        for (int i = 0; i < layer->nb_planes; i++) {
            const AVDRMPlaneDescriptor *plane = &layer->planes[i];
            const AVDRMObjectDescriptor *object = &drm->objects[plane->object_index];
            zwp_linux_buffer_params_v1_add(params, object->fd, i, plane->offset, plane->pitch, object->format_modifier >> 32,
                                           object->format_modifier & UINT32_MAX);
        }
        buffer = zwp_linux_buffer_params_v1_create_immed(params, surface->width, surface->height, format, 0);
        zwp_linux_buffer_params_v1_destroy(params);
        // The file descriptors belong to `exported`; they must be sent before it goes.
        wl_display_flush(wayland.display);
    }
    av_frame_free(&exported);
    return buffer;
}
