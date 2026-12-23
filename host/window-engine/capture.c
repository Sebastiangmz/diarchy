// A Host window for the Mac: Hyprland draws it into surfaces of the video encoder, and the encoded pictures go out.
#include "engine.h"

#include <math.h>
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
// A window that does not change is still captured each time anything on its canvas is drawn. After this many pictures
// that encode to almost nothing, the next one is held back, longer each time. "Nothing" is measured: an unchanged picture
// takes 38 bytes at 500x350 and 53 at 2800x1800, a single changed digit already 70 and more.
enum { STILL_BYTES = 64, STILL_PIXELS_PER_BYTE = 200000, STILL_PICTURES = 3, FIRST_PAUSE_MS = 12, LONGEST_PAUSE_MS = 100 };
enum { ENCODER_MINIMUM = 128 }; // Intel's HEVC encoder takes nothing narrower or lower
enum { FAILURE_LIMIT = 30 }; // captures in a row

struct buffer {
    AVFrame *surface;
    struct wl_buffer *proxy;
    enum { FREE, CAPTURING, HELD } state;
    uint64_t captured_at;
};

struct capture {
    struct capture *next_capture;
    uint32_t stream;
    struct input_target input; // and where the window is

    struct ext_image_copy_capture_session_v1 *session;
    struct ext_image_copy_capture_frame_v1 *frame; // asked for, not here yet
    bool delivered;                                // the session has given a picture
    // What the session offers; it can change at any time.
    uint32_t offered_width, offered_height, offered_format;
    // Of the surfaces the window is captured into.
    uint32_t width, height, format;
    uint64_t modifiers[MODIFIERS];
    int modifier_count;

    // Rebuilt whenever the size changes.
    AVBufferRef *surfaces;
    struct buffer buffers[BUFFERS];
    // `newest` waits for the encoder; `last` went through it and serves again for a key frame of a still window.
    struct buffer *capturing, *newest, *last;
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    AVCodecContext *encoder;
    AVFrame *converted;
    AVPacket *packet;
    bool want_key;

    uint32_t sequence; // of the next picture
    int in_flight;
    int still;          // pictures in a row without a visible change
    struct timer pause; // while it runs, `newest` waits
    int failures;
};
static struct capture *captures;

static void request_frame(struct capture *c);
// Ends the stream from this side: nothing of it may follow the `X`.
static void end_stream(struct capture *c, const char *reason) {
    c->newest = NULL;
    timer_stop(&c->pause);
    stream_end(c->stream, reason);
}
static void start_session(struct capture *c);

static void free_pictures(struct capture *c) {
    avfilter_graph_free(&c->graph);
    avcodec_free_context(&c->encoder);
    for (int i = 0; i < BUFFERS; i++) {
        if (c->buffers[i].proxy) wl_buffer_destroy(c->buffers[i].proxy);
        av_frame_free(&c->buffers[i].surface);
        c->buffers[i] = (struct buffer){0};
    }
    av_buffer_unref(&c->surfaces);
    c->capturing = c->newest = c->last = NULL;
    c->still = 0;
    timer_stop(&c->pause);
}

// What is encoded of a captured picture: an even number of columns and rows, which 4:2:0 can say, and not less than the
// encoder takes. A smaller window is magnified, in proportion.
static void encoded_size(int width, int height, int *encoded_width, int *encoded_height) {
    width &= ~1, height &= ~1;
    double factor = fmax(1, fmax((double)ENCODER_MINIMUM / width, (double)ENCODER_MINIMUM / height));
    *encoded_width = ((int)ceil(width * factor) + 1) & ~1;
    *encoded_height = ((int)ceil(height * factor) + 1) & ~1;
}

static int build_filters(struct capture *c, int width, int height, int encoded_width, int encoded_height) {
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
    char conversion[192];
    snprintf(conversion, sizeof conversion,
             "w=%d:h=%d:format=nv12:out_color_matrix=bt709:out_range=limited:out_color_primaries=bt709:"
             "out_color_transfer=bt709",
             encoded_width, encoded_height);
    if ((error = avfilter_graph_create_filter(&convert, avfilter_get_by_name("scale_vaapi"), "convert", conversion, NULL,
                                              c->graph)) < 0 ||
        (error = avfilter_graph_create_filter(&c->sink, avfilter_get_by_name("buffersink"), "encoder", NULL, NULL,
                                              c->graph)) < 0 ||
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
    int width = c->width = c->offered_width, height = c->height = c->offered_height;
    c->format = c->offered_format;
    if (width < 2 || height < 2) return end_stream(c, "The window is too small to show"), false;
    c->surfaces = gpu_surfaces(c->offered_format, width, height, BUFFERS, c->modifiers, c->modifier_count);
    if (!c->surfaces) return end_stream(c, gpu_problem()[0] ? gpu_problem() : "The picture does not fit the encoder"), false;
    for (int i = 0; i < BUFFERS; i++) {
        c->buffers[i].surface = av_frame_alloc();
        if (!c->buffers[i].surface || av_hwframe_get_buffer(c->surfaces, c->buffers[i].surface, 0) < 0 ||
            !(c->buffers[i].proxy = gpu_wl_buffer(c->buffers[i].surface, c->offered_format)))
            return end_stream(c, "The host's graphics card is out of memory"), false;
    }
    int encoded_width, encoded_height;
    encoded_size(width, height, &encoded_width, &encoded_height);
    int error = build_filters(c, width, height, encoded_width, encoded_height);
    if (error >= 0) error = build_encoder(c, encoded_width, encoded_height);
    if (error < 0) {
        note("cannot encode %dx%d: %s", width, height, av_err2str(error));
        return end_stream(c, "The host's graphics card cannot encode this window"), false;
    }
    c->want_key = true;
    return true;
}

static void pace(struct capture *c, const AVPacket *packet) {
    int nothing = STILL_BYTES + c->encoder->width * c->encoder->height / STILL_PIXELS_PER_BYTE;
    bool still = !(packet->flags & AV_PKT_FLAG_KEY) && packet->size < nothing;
    c->still = still ? c->still + 1 : 0;
    if (c->still < STILL_PICTURES) return;
    int steps = FFMIN(c->still - STILL_PICTURES, 8);
    timer_start(&c->pause, FFMIN(FIRST_PAUSE_MS << steps, LONGEST_PAUSE_MS));
}

static void encode_newest(struct capture *c) {
    if (!c->newest || c->in_flight >= IN_FLIGHT_LIMIT || c->pause.due_us) return;
    struct buffer *buffer = c->newest;
    c->newest = NULL;
    AVFrame *surface = buffer->surface;
    surface->pts = now_us();
    surface->crop_right = surface->width & 1;
    surface->crop_bottom = surface->height & 1;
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
        return end_stream(c, "The host's graphics card stopped encoding");
    }
    uint8_t head[17];
    put_u32(head, c->sequence++);
    put_u64(head + 4, buffer->captured_at);
    put_u16(head + 12, c->encoder->width);
    put_u16(head + 14, c->encoder->height);
    head[16] = !!(c->packet->flags & AV_PKT_FLAG_KEY);
    wire_send('V', c->stream, head, sizeof head, c->packet->data, c->packet->size);
    pace(c, c->packet);
    av_packet_unref(c->packet);
    c->in_flight++;
    if (c->last && c->last != buffer) c->last->state = FREE;
    c->last = buffer;
    if (!c->frame) request_frame(c);
}

static void pause_over(void *data) { encode_newest(data); }

// The waiting of a still window is over.
static void wake(struct capture *c) {
    c->still = 0;
    timer_stop(&c->pause);
    encode_newest(c);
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
    if (c->newest && c->newest != c->last) c->newest->state = FREE;
    c->newest = c->capturing;
    c->newest->state = HELD;
    c->newest->captured_at = wall_us();
    c->capturing = NULL;
    c->failures = 0;
    c->delivered = true;
    // Asked for at once even while the window is still: Hyprland answers only what was asked before it draws, so a
    // change made during a pause would be lost.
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
    if (reason != EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_UNKNOWN) return;
    if (++c->failures > FAILURE_LIMIT) return end_stream(c, "The host could not capture this window");
    request_frame(c);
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
    // Before the encoding that follows: Hyprland answers only what it has when it draws.
    wl_display_flush(wayland.display);
}

static void drop_frame(struct capture *c) {
    if (!c->frame) return;
    ext_image_copy_capture_frame_v1_destroy(c->frame);
    c->frame = NULL;
    c->capturing->state = FREE;
    c->capturing = NULL;
}

static void session_size(void *data, struct ext_image_copy_capture_session_v1 *s, uint32_t width, uint32_t height) {
    (void)s;
    ((struct capture *)data)->offered_width = width;
    ((struct capture *)data)->offered_height = height;
}
static void session_shm(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t f) { (void)d, (void)s, (void)f; }
static void session_device(void *d, struct ext_image_copy_capture_session_v1 *s, struct wl_array *a) {
    (void)d, (void)s, (void)a;
}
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
    // Sent again when nothing that matters changed, for instance after a change of the monitor.
    if (c->encoder && c->offered_width == c->width && c->offered_height == c->height && c->offered_format == c->format)
        return request_frame(c);
    // A new size: only a new session makes Hyprland draw again for a window that draws nothing by itself.
    if (c->delivered) return start_session(c);
    drop_frame(c);
    if (build_pictures(c)) request_frame(c);
}
static void session_stopped(void *data, struct ext_image_copy_capture_session_v1 *s) {
    (void)s;
    end_stream(data, "closed");
}
static const struct ext_image_copy_capture_session_v1_listener session_listener = {
    session_size, session_shm, session_device, session_format, session_done, session_stopped,
};

// Hyprland answers a capture when it next draws the canvas, and draws on its own only for the first capture of a session
// or after half a second without one. So a new session gets a picture now, of a covered and still window too.
static void start_session(struct capture *c) {
    struct ext_foreign_toplevel_handle_v1 *toplevel = toplevel_with_id(c->input.window.toplevel);
    if (!toplevel) return; // closed, as the running session will say
    drop_frame(c);
    if (c->session) ext_image_copy_capture_session_v1_destroy(c->session);
    struct ext_image_capture_source_v1 *source =
        ext_foreign_toplevel_image_capture_source_manager_v1_create_source(wayland.toplevel_source, toplevel);
    c->session = ext_image_copy_capture_manager_v1_create_session(wayland.capture, source, 0);
    ext_image_capture_source_v1_destroy(source);
    ext_image_copy_capture_session_v1_add_listener(c->session, &session_listener, c);
    c->delivered = false;
}

static void send_title(struct capture *c) {
    const char *title = toplevel_title(c->input.window.toplevel);
    if (title) wire_send('T', c->stream, title, strlen(title), NULL, 0);
}

void captures_titled(const char *toplevel) {
    for (struct capture *c = captures; c; c = c->next_capture)
        if (!strcmp(c->input.window.toplevel, toplevel)) send_title(c);
}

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
        if (!c->newest) c->newest = c->last;
        wake(c);
        break;
    case 'G': {
        struct placement moved;
        if (!placement_read(message, &moved)) break;
        c->input.window = moved;
        c->still = 0;
        timer_stop(&c->pause);
        start_session(c);
        break;
    }
    case 'M':
    case 'L':
    case 'B':
    case 'W':
    case 'K':
    case 'N':
    case 'F':
        input_message(&c->input, message);
        wake(c);
        break;
    }
}

static void capture_destroy(void *self) {
    struct capture *c = self;
    struct capture **at = &captures;
    while (*at != c) at = &(*at)->next_capture;
    *at = c->next_capture;
    // Before the input lets go of the window, which waits for Hyprland: no picture may be encoded any more.
    drop_frame(c);
    if (c->session) ext_image_copy_capture_session_v1_destroy(c->session);
    free_pictures(c);
    input_forget(&c->input);
    av_frame_free(&c->converted);
    av_packet_free(&c->packet);
    free(c);
}

const struct stream_kind capture_kind = {capture_message, capture_destroy};

void *capture_open(uint32_t stream, const struct message *message, const char **reason) {
    struct placement window;
    if (!placement_read(message, &window)) return *reason = "usage", NULL;
    if (!gpu_device()) return *reason = gpu_problem(), NULL;
    // The Mac can hear of a new window before this connection does.
    if (!toplevel_with_id(window.toplevel)) wl_display_roundtrip(wayland.display);
    if (!toplevel_with_id(window.toplevel)) return *reason = "closed", NULL;
    struct capture *c = calloc(1, sizeof *c);
    if (!c || !(c->converted = av_frame_alloc()) || !(c->packet = av_packet_alloc())) die("out of memory");
    c->stream = stream;
    c->input.window = window;
    c->pause = (struct timer){.fire = pause_over, .data = c};
    c->next_capture = captures;
    captures = c;
    start_session(c);
    send_title(c);
    return c;
}
