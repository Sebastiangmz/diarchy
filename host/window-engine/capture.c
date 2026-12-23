// A Host window for the Mac: Hyprland draws it into surfaces of the video encoder, and the encoded pictures go out.
#include "engine.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <drm_fourcc.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavutil/opt.h>

#include "ext-foreign-toplevel-list-v1.h"
#include "ext-image-capture-source-v1.h"
#include "ext-image-copy-capture-v1.h"

enum { BUFFERS = 4, MODIFIERS = 64, IN_FLIGHT_LIMIT = 2 };

struct buffer {
    AVFrame *surface;
    struct wl_buffer *proxy;
    enum { FREE, CAPTURING, HELD } state;
    uint64_t captured_at;
};

struct capture {
    uint32_t stream;
    struct placement window;

    struct ext_image_copy_capture_session_v1 *session;
    struct ext_image_copy_capture_frame_v1 *frame; // asked for, not here yet
    // What the session offers; it can change at any time.
    uint32_t offered_width, offered_height, offered_format;
    uint64_t modifiers[MODIFIERS];
    int modifier_count;

    // Rebuilt whenever the size changes.
    AVBufferRef *surfaces;
    struct buffer buffers[BUFFERS];
    struct buffer *capturing, *newest; // `newest` waits for the encoder
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    AVCodecContext *encoder;
    AVFrame *converted;
    AVPacket *packet;
    bool want_key;

    uint32_t sequence; // of the next picture
    int in_flight;
};

static void request_frame(struct capture *c);

static void free_pictures(struct capture *c) {
    avfilter_graph_free(&c->graph);
    avcodec_free_context(&c->encoder);
    for (int i = 0; i < BUFFERS; i++) {
        if (c->buffers[i].proxy) wl_buffer_destroy(c->buffers[i].proxy);
        av_frame_free(&c->buffers[i].surface);
        c->buffers[i] = (struct buffer){0};
    }
    av_buffer_unref(&c->surfaces);
    c->capturing = c->newest = NULL;
}

static int build_filters(struct capture *c, int width, int height) {
    int error;
    if (!(c->graph = avfilter_graph_alloc())) return AVERROR(ENOMEM);
    c->source = avfilter_graph_alloc_filter(c->graph, avfilter_get_by_name("buffer"), "window");
    AVBufferSrcParameters *parameters = av_buffersrc_parameters_alloc();
    if (!c->source || !parameters) return av_free(parameters), AVERROR(ENOMEM);
    parameters->format = AV_PIX_FMT_VAAPI;
    parameters->width = width;
    parameters->height = height;
    parameters->time_base = (AVRational){1, 1000000};
    parameters->hw_frames_ctx = c->surfaces;
    error = av_buffersrc_parameters_set(c->source, parameters);
    av_free(parameters);
    if (error < 0 || (error = avfilter_init_str(c->source, NULL)) < 0) return error;
    AVFilterContext *convert;
    if ((error = avfilter_graph_create_filter(&convert, avfilter_get_by_name("scale_vaapi"), "convert",
                                              "format=nv12:out_color_matrix=bt709:out_range=limited:"
                                              "out_color_primaries=bt709:out_color_transfer=bt709",
                                              NULL, c->graph)) < 0 ||
        (error = avfilter_graph_create_filter(&c->sink, avfilter_get_by_name("buffersink"), "encoder", NULL, NULL, c->graph)) < 0 ||
        (error = avfilter_link(c->source, 0, convert, 0)) < 0 || (error = avfilter_link(convert, 0, c->sink, 0)) < 0)
        return error;
    return avfilter_graph_config(c->graph, NULL);
}

static int build_encoder(struct capture *c, int width, int height) {
    const AVCodec *codec = avcodec_find_encoder_by_name("hevc_vaapi");
    if (!codec) return AVERROR_ENCODER_NOT_FOUND;
    if (!(c->encoder = avcodec_alloc_context3(codec))) return AVERROR(ENOMEM);
    AVCodecContext *e = c->encoder;
    e->width = width;
    e->height = height;
    e->time_base = (AVRational){1, 1000000};
    e->framerate = (AVRational){60, 1};
    e->pix_fmt = AV_PIX_FMT_VAAPI;
    e->hw_frames_ctx = av_buffer_ref(av_buffersink_get_hw_frames_ctx(c->sink));
    e->max_b_frames = 0;
    e->gop_size = 1 << 20;
    e->colorspace = AVCOL_SPC_BT709;
    e->color_primaries = AVCOL_PRI_BT709;
    e->color_trc = AVCOL_TRC_BT709;
    e->color_range = AVCOL_RANGE_MPEG;
    e->bit_rate = 15 * 1000 * 1000;
    e->rc_max_rate = 40 * 1000 * 1000;
    e->global_quality = 24;
    av_opt_set(e->priv_data, "rc_mode", "QVBR", 0);
    av_opt_set_int(e->priv_data, "async_depth", 1, 0);
    return avcodec_open2(e, codec, NULL);
}

// False when the stream cannot go on; it has been ended then.
static bool build_pictures(struct capture *c) {
    free_pictures(c);
    int width = c->offered_width, height = c->offered_height;
    c->surfaces = gpu_surfaces(c->offered_format, width, height, BUFFERS, c->modifiers, c->modifier_count);
    if (!c->surfaces) return stream_end(c->stream, gpu_problem()[0] ? gpu_problem() : "The picture does not fit the encoder"), false;
    for (int i = 0; i < BUFFERS; i++) {
        c->buffers[i].surface = av_frame_alloc();
        if (!c->buffers[i].surface || av_hwframe_get_buffer(c->surfaces, c->buffers[i].surface, 0) < 0 ||
            !(c->buffers[i].proxy = gpu_wl_buffer(c->buffers[i].surface, c->offered_format)))
            return stream_end(c->stream, "The host's graphics card is out of memory"), false;
    }
    int error = build_filters(c, width, height);
    if (error >= 0) error = build_encoder(c, width, height);
    if (error < 0) {
        note("cannot encode %dx%d: %s", width, height, av_err2str(error));
        return stream_end(c->stream, "The host's graphics card cannot encode this window"), false;
    }
    c->want_key = true;
    return true;
}

static void encode_newest(struct capture *c) {
    if (!c->newest || c->in_flight >= IN_FLIGHT_LIMIT) return;
    struct buffer *buffer = c->newest;
    c->newest = NULL;
    AVFrame *surface = buffer->surface;
    surface->pts = now_us();
    int error = av_buffersrc_add_frame_flags(c->source, surface, AV_BUFFERSRC_FLAG_KEEP_REF);
    if (error >= 0) error = av_buffersink_get_frame(c->sink, c->converted);
    if (error >= 0) {
        c->converted->pict_type = c->want_key ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
        c->want_key = false;
        error = avcodec_send_frame(c->encoder, c->converted);
        av_frame_unref(c->converted);
    }
    if (error >= 0) error = avcodec_receive_packet(c->encoder, c->packet);
    if (error < 0) {
        note("encoding failed: %s", av_err2str(error));
        return stream_end(c->stream, "The host's graphics card stopped encoding");
    }
    uint8_t head[17];
    put_u32(head, c->sequence++);
    put_u64(head + 4, buffer->captured_at);
    put_u16(head + 12, c->encoder->width);
    put_u16(head + 14, c->encoder->height);
    head[16] = !!(c->packet->flags & AV_PKT_FLAG_KEY);
    wire_send('V', c->stream, head, sizeof head, c->packet->data, c->packet->size);
    av_packet_unref(c->packet);
    c->in_flight++;
    buffer->state = FREE;
    if (!c->frame) request_frame(c);
}

static void frame_transform(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t t) { (void)d, (void)f, (void)t; }
static void frame_damage(void *d, struct ext_image_copy_capture_frame_v1 *f, int32_t x, int32_t y, int32_t w, int32_t h) {
    (void)d, (void)f, (void)x, (void)y, (void)w, (void)h;
}
static void frame_time(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t a, uint32_t b, uint32_t n) {
    (void)d, (void)f, (void)a, (void)b, (void)n;
}
static void frame_ready(void *data, struct ext_image_copy_capture_frame_v1 *frame) {
    struct capture *c = data;
    ext_image_copy_capture_frame_v1_destroy(frame);
    c->frame = NULL;
    if (c->newest) c->newest->state = FREE;
    c->newest = c->capturing;
    c->newest->state = HELD;
    c->newest->captured_at = wall_us();
    c->capturing = NULL;
    request_frame(c);
    encode_newest(c);
}
static void frame_failed(void *data, struct ext_image_copy_capture_frame_v1 *frame, uint32_t reason) {
    struct capture *c = data;
    ext_image_copy_capture_frame_v1_destroy(frame);
    c->frame = NULL;
    c->capturing->state = FREE;
    c->capturing = NULL;
    // A changed size arrives as new constraints, which start the next capture; a closed window as `stopped`.
    if (reason == EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN) request_frame(c);
}
static const struct ext_image_copy_capture_frame_v1_listener frame_listener = {
    frame_transform, frame_damage, frame_time, frame_ready, frame_failed,
};

// Hyprland answers when it draws the window's output next.
static void request_frame(struct capture *c) {
    struct buffer *buffer = NULL;
    for (int i = 0; i < BUFFERS && !buffer; i++)
        if (c->buffers[i].proxy && c->buffers[i].state == FREE) buffer = &c->buffers[i];
    if (!buffer || c->frame) return;
    buffer->state = CAPTURING;
    c->capturing = buffer;
    c->frame = ext_image_copy_capture_session_v1_create_frame(c->session);
    ext_image_copy_capture_frame_v1_add_listener(c->frame, &frame_listener, c);
    ext_image_copy_capture_frame_v1_attach_buffer(c->frame, buffer->proxy);
    ext_image_copy_capture_frame_v1_damage_buffer(c->frame, 0, 0, buffer->surface->width, buffer->surface->height);
    ext_image_copy_capture_frame_v1_capture(c->frame);
}

static void session_size(void *data, struct ext_image_copy_capture_session_v1 *s, uint32_t width, uint32_t height) {
    (void)s;
    ((struct capture *)data)->offered_width = width;
    ((struct capture *)data)->offered_height = height;
}
static void session_shm(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t f) { (void)d, (void)s, (void)f; }
static void session_device(void *d, struct ext_image_copy_capture_session_v1 *s, struct wl_array *a) { (void)d, (void)s, (void)a; }
static void session_format(void *data, struct ext_image_copy_capture_session_v1 *s, uint32_t format, struct wl_array *modifiers) {
    (void)s;
    struct capture *c = data;
    // Offered with and without alpha; the encoder has no use for alpha.
    if (format != DRM_FORMAT_XRGB8888 && format != DRM_FORMAT_XBGR8888 && format != DRM_FORMAT_XBGR2101010) return;
    c->offered_format = format;
    c->modifier_count = FFMIN(modifiers->size / sizeof(uint64_t), MODIFIERS);
    memcpy(c->modifiers, modifiers->data, c->modifier_count * sizeof(uint64_t));
}
static void session_done(void *data, struct ext_image_copy_capture_session_v1 *s) {
    (void)s;
    struct capture *c = data;
    if (c->frame) ext_image_copy_capture_frame_v1_destroy(c->frame);
    c->frame = NULL;
    if (build_pictures(c)) request_frame(c);
}
static void session_stopped(void *data, struct ext_image_copy_capture_session_v1 *s) {
    (void)s;
    stream_end(((struct capture *)data)->stream, "closed");
}
static const struct ext_image_copy_capture_session_v1_listener session_listener = {
    session_size, session_shm, session_device, session_format, session_done, session_stopped,
};

static void capture_message(void *self, const struct message *message) {
    struct capture *c = self;
    switch (message->type) {
    case 'A':
        if (c->in_flight) c->in_flight--;
        encode_newest(c);
        break;
    case 'I':
        // The pictures on the way are lost for the Mac. The next one, or the last one again, is a key frame.
        c->want_key = true;
        break;
    case 'G': placement_read(message, &c->window); break;
    default: input_message(&c->window, message);
    }
}

static void capture_destroy(void *self) {
    struct capture *c = self;
    input_forget(&c->window);
    if (c->frame) ext_image_copy_capture_frame_v1_destroy(c->frame);
    if (c->session) ext_image_copy_capture_session_v1_destroy(c->session);
    free_pictures(c);
    av_frame_free(&c->converted);
    av_packet_free(&c->packet);
    free(c);
}

const struct stream_kind capture_kind = {capture_message, capture_destroy};

void *capture_open(uint32_t stream, const struct message *message, const char **reason) {
    struct placement window;
    if (!placement_read(message, &window)) return *reason = "usage", NULL;
    if (!gpu_device()) return *reason = gpu_problem(), NULL;
    struct ext_foreign_toplevel_handle_v1 *toplevel = toplevel_with_id(window.toplevel);
    if (!toplevel) return *reason = "closed", NULL;
    struct capture *c = calloc(1, sizeof *c);
    if (!c || !(c->converted = av_frame_alloc()) || !(c->packet = av_packet_alloc())) die("out of memory");
    c->stream = stream;
    c->window = window;
    struct ext_image_capture_source_v1 *source =
        ext_foreign_toplevel_image_capture_source_manager_v1_create_source(wayland.toplevel_source, toplevel);
    c->session = ext_image_copy_capture_manager_v1_create_session(wayland.capture, source, 0);
    ext_image_capture_source_v1_destroy(source);
    ext_image_copy_capture_session_v1_add_listener(c->session, &session_listener, c);
    return c;
}
