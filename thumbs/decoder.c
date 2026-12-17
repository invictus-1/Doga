// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

// doga-thumbs.exe: takes one picture out of one video, for Explorer.
//
// The video may be made to do harm, so this program is started by doga-thumbs.dll (thumbs/src) in an
// AppContainer without any rights: no files, no network, no windows, no other programs, a limit on memory
// and time. It never learns the video's name. All it has is two pipes:
//   in:  "DOGT" · u32 size of the picture wanted · u64 length of the video, then the pieces asked for
//   out: 'R' · u64 offset · u32 length   (answered with u32 length · bytes; 0 = end or error)
//        'P' · u32 width · u32 height · BGRA rows   (the picture, the last thing said)
//        'N'                                        (there is none)

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>

#include "libavcodec/avcodec.h"
#include "libavformat/avformat.h"
#include "libavutil/display.h"
#include "libavutil/imgutils.h"
#include "libavutil/pixdesc.h"
#include "libswscale/swscale.h"

enum {
    PIECE = 256 << 10,    // what is read at once; the other side refuses more
    MAX_SIDE = 16384,     // a video larger than this, either way, gets no picture
    TRIES = 4,            // places looked at for a picture that isn't black
    PACKETS = 3000,       // read in one place before giving up on it
    FRAMES = 60,          // decoded in one place
    SEEK_MS = 700,        // for finding a place: a file without an index would be read from end to end
    ENOUGH_MS = 900,      // after this, whatever there is will do
    WATCH_MS = 700,       // for going through a video that starts black
    GOOD = 12,            // what a picture has to be worth (see shrink) to stop looking
};
static const int64_t MAX_PIXELS = 64 << 20;

static HANDLE in, out;
static ULONGLONG started, until;   // `until`: when the current step is to be given up (0 = no limit)

static int get(void *to, DWORD n)
{
    char *p = to;
    while (n) {
        DWORD k = 0;
        if (!ReadFile(in, p, n, &k, NULL) || !k)
            return 0;
        p += k;
        n -= k;
    }
    return 1;
}

static int put(const void *from, DWORD n)
{
    const char *p = from;
    while (n) {
        DWORD k = 0;
        if (!WriteFile(out, p, n, &k, NULL) || !k)
            return 0;
        p += k;
        n -= k;
    }
    return 1;
}

typedef struct Video {
    int64_t size, at;
} Video;

static int stop(void *unused)
{
    return until && GetTickCount64() > until;
}

static int read_piece(void *opaque, uint8_t *buf, int n)
{
    Video *v = opaque;
    uint8_t ask[13] = { 'R' };
    uint64_t at = v->at;
    uint32_t want = (uint32_t)FFMIN3(n, PIECE, v->size - v->at), got = 0;
    if (v->at >= v->size)
        return AVERROR_EOF;
    if (stop(NULL))
        return AVERROR_EXIT;
    memcpy(ask + 1, &at, 8);
    memcpy(ask + 9, &want, 4);
    if (!put(ask, sizeof ask) || !get(&got, 4) || got > want || !get(buf, got))
        ExitProcess(2);     // the other side has gone
    if (!got)
        return AVERROR(EIO);
    v->at += got;
    return got;
}

static int64_t seek_to(void *opaque, int64_t to, int whence)
{
    Video *v = opaque;
    if (whence & AVSEEK_SIZE)
        return v->size;
    whence &= ~AVSEEK_FORCE;
    if (whence == SEEK_CUR)
        to += v->at;
    else if (whence == SEEK_END)
        to += v->size;
    else if (whence != SEEK_SET)
        return AVERROR(EINVAL);
    if (to < 0 || to > v->size)
        return AVERROR(EINVAL);
    return v->at = to;
}

// A video may name other files. None of them is opened.
static int no_other_file(AVFormatContext *s, AVIOContext **pb, const char *url, int flags, AVDictionary **options)
{
    *pb = NULL;
    return AVERROR(EPERM);
}

typedef struct Picture {
    uint8_t *bgra;
    int w, h;
    double worth;   // how much there is to see: 0 for one plain colour
} Picture;

// ---------------------------------------------------------------- HDR

// Brightness (1 = the white of a normal video, 203 nits) for the top 12 bits of a PQ or HLG value.
static float *hdr_table(int hlg)
{
    float *t = av_malloc(4096 * sizeof *t);
    if (!t)
        return NULL;
    for (int i = 0; i < 4096; i++) {
        double e = i / 4095.0, nits;
        if (hlg) {
            double s = e <= 0.5 ? e * e / 3 : (exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12;
            nits = 1000 * pow(s, 1.2);
        } else {
            double p = pow(e, 1 / 78.84375);
            nits = 10000 * pow(FFMAX(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125);
        }
        t[i] = (float)(nits / 203);
    }
    return t;
}

static float soften(float x)
{
    const float knee = 0.6f;    // as it is up to here, then bent so that highlights still fit
    return x <= knee ? x : knee + (1 - knee) * (1 - expf(-(x - knee) / (1.6f * (1 - knee))));
}

static uint8_t to_srgb(const uint8_t *table, float v)
{
    return table[(int)(av_clipf(v, 0, 1) * 4095 + 0.5f)];
}

// Wide, very bright colours (BT.2020) into what a normal picture can show.
static int from_hdr(const uint16_t *rgb, int stride, Picture *p, int hlg)
{
    float *bright = hdr_table(hlg);
    uint8_t srgb[4096];
    if (!bright)
        return 0;
    for (int i = 0; i < 4096; i++) {
        double v = i / 4095.0;
        srgb[i] = (uint8_t)(255 * (v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) + 0.5);
    }
    for (int y = 0; y < p->h; y++) {
        const uint16_t *s = (const uint16_t *)((const uint8_t *)rgb + (size_t)y * stride);
        uint8_t *d = p->bgra + (size_t)y * p->w * 4;
        for (int x = 0; x < p->w; x++, s += 3, d += 4) {
            float r = bright[s[0] >> 4], g = bright[s[1] >> 4], b = bright[s[2] >> 4];
            float top = FFMAX3(r, g, b), k = top > 0 ? soften(top) / top : 0;
            float r7 = (1.6605f * r - 0.5876f * g - 0.0728f * b) * k;
            float g7 = (-0.1246f * r + 1.1329f * g - 0.0083f * b) * k;
            float b7 = (-0.0182f * r - 0.1006f * g + 1.1187f * b) * k;
            d[0] = to_srgb(srgb, b7);
            d[1] = to_srgb(srgb, g7);
            d[2] = to_srgb(srgb, r7);
        }
    }
    av_free(bright);
    return 1;
}

// ---------------------------------------------------------------- from a frame to a picture

static double worth(const Picture *p)
{
    double sum = 0, sq = 0, n = (double)p->w * p->h;
    for (int64_t i = 0; i < (int64_t)p->w * p->h; i++) {
        const uint8_t *c = p->bgra + i * 4;
        double l = 0.114 * c[0] + 0.587 * c[1] + 0.299 * c[2];
        sum += l;
        sq += l * l;
    }
    return sqrt(FFMAX(sq / n - sum / n * (sum / n), 0));
}

// The frame, in the shape it is shown in, no larger than `side` either way.
static int shrink(const AVFrame *f, AVRational sar, int side, Picture *p)
{
    const AVPixFmtDescriptor *d = av_pix_fmt_desc_get(f->format);
    int hdr = f->color_trc == AVCOL_TRC_SMPTE2084 ? 1 : f->color_trc == AVCOL_TRC_ARIB_STD_B67 ? 2 : 0;
    double w = f->width, h = f->height, k;
    int space = f->colorspace, ok = 0;
    struct SwsContext *sws;
    uint8_t *wide = NULL;
    if (!d || f->width <= 0 || f->height <= 0 || f->width > MAX_SIDE || f->height > MAX_SIDE || f->flags & AV_FRAME_FLAG_CORRUPT || f->decode_error_flags)
        return 0;
    if (f->sample_aspect_ratio.num > 0 && f->sample_aspect_ratio.den > 0)
        sar = f->sample_aspect_ratio;
    if (sar.num > 0 && sar.den > 0 && av_q2d(sar) > 0.1 && av_q2d(sar) < 10)
        w *= av_q2d(sar);
    k = FFMIN(1, side / FFMAX(w, h));
    p->w = av_clip((int)lrint(w * k), 1, side);
    p->h = av_clip((int)lrint(h * k), 1, side);
    p->bgra = av_mallocz((size_t)p->w * p->h * 4 + 64);
    sws = sws_getContext(f->width, f->height, f->format, p->w, p->h, hdr ? AV_PIX_FMT_RGB48LE : AV_PIX_FMT_BGRA,
                         k < 1 ? SWS_AREA : SWS_BICUBIC, NULL, NULL, NULL);
    if (p->bgra && sws) {
        int full = f->color_range == AVCOL_RANGE_JPEG || d->flags & AV_PIX_FMT_FLAG_RGB;
        if (space == AVCOL_SPC_UNSPECIFIED || space == AVCOL_SPC_RGB)
            space = hdr ? AVCOL_SPC_BT2020_NCL : f->height >= 720 || f->width >= 1280 ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M;
        sws_setColorspaceDetails(sws, sws_getCoefficients(space), full, sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
        if (hdr) {
            int stride = FFALIGN(p->w * 6, 64);
            wide = av_mallocz((size_t)stride * p->h + 64);
            ok = wide && sws_scale(sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, (uint8_t *[]){ wide }, (int[]){ stride }) == p->h
                && from_hdr((const uint16_t *)wide, stride, p, hdr == 2);
        } else {
            ok = sws_scale(sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, (uint8_t *[]){ p->bgra }, (int[]){ p->w * 4 }) == p->h;
        }
    }
    av_free(wide);
    sws_freeContext(sws);
    if (!ok) {
        av_freep(&p->bgra);
        return 0;
    }
    for (int64_t i = 0; i < (int64_t)p->w * p->h; i++)
        p->bgra[i * 4 + 3] = 255;
    p->worth = worth(p);
    return 1;
}

// A phone held upright films sideways and says so in the file.
static void turn(Picture *p, const int32_t *matrix)
{
    // where the picture's right and down go, only their direction
    int a = (matrix[0] > 0) - (matrix[0] < 0), b = (matrix[1] > 0) - (matrix[1] < 0);
    int c = (matrix[3] > 0) - (matrix[3] < 0), d = (matrix[4] > 0) - (matrix[4] < 0);
    int across = !a && !d && b && c;
    int w = across ? p->h : p->w, h = across ? p->w : p->h;
    uint8_t *to;
    if (!across && (b || c || !a || !d || (a > 0 && d > 0)))
        return;
    if (!(to = av_malloc((size_t)w * h * 4 + 64)))
        return;
    for (int y = 0; y < p->h; y++)
        for (int x = 0; x < p->w; x++) {
            int tx = across ? (c > 0 ? y : p->h - 1 - y) : (a > 0 ? x : p->w - 1 - x);
            int ty = across ? (b > 0 ? x : p->w - 1 - x) : (d > 0 ? y : p->h - 1 - y);
            memcpy(to + ((size_t)ty * w + tx) * 4, p->bgra + ((size_t)y * p->w + x) * 4, 4);
        }
    av_free(p->bgra);
    p->bgra = to;
    p->w = w;
    p->h = h;
}

// ---------------------------------------------------------------- finding a picture

// The first whole frame from where the file stands now. Key frames only, unless there are none.
static int next_frame(AVFormatContext *f, AVCodecContext *c, int stream, int keys_only, AVPacket *pkt, AVFrame *frame)
{
    int frames = 0, draining = 0;
    c->skip_frame = keys_only ? AVDISCARD_NONKEY : AVDISCARD_DEFAULT;
    avcodec_flush_buffers(c);
    for (int i = 0; i < PACKETS && frames < FRAMES; i++) {
        int r;
        if (!draining) {
            if (stop(NULL) || av_read_frame(f, pkt) < 0) {
                avcodec_send_packet(c, NULL);
                draining = 1;
            } else if (pkt->stream_index != stream || (keys_only && !(pkt->flags & AV_PKT_FLAG_KEY))) {
                av_packet_unref(pkt);
                continue;
            } else {
                frames++;
                r = avcodec_send_packet(c, pkt);
                av_packet_unref(pkt);
                if (r < 0 && r != AVERROR(EAGAIN))
                    continue;
                if (keys_only) {            // nothing after this one is needed to show it
                    avcodec_send_packet(c, NULL);
                    draining = 1;
                }
            }
        }
        while ((r = avcodec_receive_frame(c, frame)) >= 0) {
            if (!(frame->flags & AV_FRAME_FLAG_CORRUPT) && !frame->decode_error_flags)
                return 1;
            av_frame_unref(frame);
        }
        if (draining) {
            if (!keys_only || stop(NULL))
                return 0;
            avcodec_flush_buffers(c);       // that key frame was no good: on to the next
            draining = 0;
        }
    }
    return 0;
}

typedef struct Open {
    AVFormatContext *f;
    AVCodecContext *c;
    int stream;
} Open;

// `one`: only single pictures are wanted, not a stretch of the video.
static int open_video(Video *v, Open *o, int one)
{
    const AVCodec *codec = NULL;
    AVFormatContext *f = avformat_alloc_context();
    AVCodecContext *c;
    uint8_t *buf = av_malloc(PIECE);

    v->at = 0;
    if (!f || !buf || !(f->pb = avio_alloc_context(buf, PIECE, 0, v, read_piece, NULL, seek_to)))
        return 0;
    f->flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_DISCARD_CORRUPT;
    f->io_open = no_other_file;
    f->interrupt_callback.callback = stop;
    f->probesize = 4 << 20;
    f->max_analyze_duration = AV_TIME_BASE;
    f->max_streams = 64;
    f->max_index_size = 64 << 20;
    until = GetTickCount64() + 2000;
    if (avformat_open_input(&f, NULL, NULL, NULL) < 0 || avformat_find_stream_info(f, NULL) < 0)
        return 0;
    o->stream = av_find_best_stream(f, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
    if (o->stream < 0 || !codec || f->streams[o->stream]->disposition & AV_DISPOSITION_ATTACHED_PIC)
        return 0;
    for (unsigned i = 0; i < f->nb_streams; i++)
        f->streams[i]->discard = (int)i == o->stream ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    if (!(c = avcodec_alloc_context3(codec)) || avcodec_parameters_to_context(c, f->streams[o->stream]->codecpar) < 0)
        return 0;
    c->pkt_timebase = f->streams[o->stream]->time_base;
    c->thread_count = 4;
    c->thread_type = one ? FF_THREAD_SLICE : FF_THREAD_FRAME;   // several frames at once only delay the first
    c->max_pixels = MAX_PIXELS;
    if (c->width > 1920 || c->height > 1920)
        c->skip_loop_filter = AVDISCARD_ALL;
    if (avcodec_open2(c, codec, NULL) < 0)
        return 0;
    o->f = f;
    o->c = c;
    return 1;
}

// Whether it is good enough to stop looking. If not, the better of the two is kept.
static int keep_better(Open *o, const AVFrame *frame, int side, Picture *best)
{
    AVStream *st = o->f->streams[o->stream];
    const AVPacketSideData *m = av_packet_side_data_get(st->codecpar->coded_side_data, st->codecpar->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
    Picture p = { 0 };
    if (!shrink(frame, av_guess_sample_aspect_ratio(o->f, st, NULL), side, &p))
        return 0;
    if (best->bgra && p.worth <= best->worth) {
        av_free(p.bgra);
        return 0;
    }
    if (m && m->size >= 9 * sizeof(int32_t))
        turn(&p, (const int32_t *)m->data);
    av_free(best->bgra);
    *best = p;
    return p.worth >= GOOD;
}

// Goes through the video in order and looks at about four pictures of every second, until one is good, and
// then for one second more: it may be fading in.
static void watch(Open *o, AVPacket *pkt, AVFrame *frame, int side, Picture *best)
{
    AVRational rate = av_guess_frame_rate(o->f, o->f->streams[o->stream], NULL);
    int every = rate.num > 0 && rate.den > 0 ? (int)av_clip64(rate.num / (4LL * rate.den), 1, 30) : 6, n = 0, more = 4;

    o->c->skip_frame = AVDISCARD_NONREF;    // the ones nothing else is made from aren't missed
    until = GetTickCount64() + WATCH_MS;
    while (!stop(NULL) && av_read_frame(o->f, pkt) >= 0) {
        int ours = pkt->stream_index == o->stream;
        if (ours)
            avcodec_send_packet(o->c, pkt);
        av_packet_unref(pkt);
        while (ours && avcodec_receive_frame(o->c, frame) >= 0) {
            int look = !(frame->flags & AV_FRAME_FLAG_CORRUPT) && !frame->decode_error_flags && ++n % every == 0;
            if (look)
                keep_better(o, frame, side, best);
            av_frame_unref(frame);
            if (look && best->worth >= GOOD && !more--)
                return;
        }
    }
}

// Nothing is tidied up in here: the program ends right after.
static int find(Video *v, int side, Picture *best)
{
    Open o = { 0 };
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    int64_t length, first;
    int fresh = 1;

    if (!pkt || !frame || !open_video(v, &o, 1))
        return 0;
    length = o.f->duration > 0 ? o.f->duration : 0;
    first = o.f->start_time != AV_NOPTS_VALUE ? o.f->start_time : 0;

    // A tenth of the way in, then further on while it is black or empty there.
    for (int i = 0; i < TRIES && length >= 2 * AV_TIME_BASE && GetTickCount64() - started < ENOUGH_MS; i++) {
        static const double places[TRIES] = { 0.1, 0.3, 0.5, 0.75 };
        int64_t to = first + (int64_t)(length * places[i]);
        fresh = 0;
        until = GetTickCount64() + SEEK_MS;
        if (avformat_seek_file(o.f, -1, INT64_MIN, to, to + length / 10, 0) < 0)
            break;                          // no index: only the beginning is left
        o.f->pb->error = o.f->pb->eof_reached = 0;
        until = GetTickCount64() + 1500;
        if (next_frame(o.f, o.c, o.stream, 1, pkt, frame) && keep_better(&o, frame, side, best))
            return 1;
        av_frame_unref(frame);
    }
    // The beginning, with a key frame first and then with anything.
    for (int keys = 1; keys >= 0 && !best->bgra; keys--) {
        if (!fresh && !open_video(v, &o, 1))
            return 0;
        fresh = 0;
        until = GetTickCount64() + 1500;
        if (next_frame(o.f, o.c, o.stream, keys, pkt, frame))
            keep_better(&o, frame, side, best);
        av_frame_unref(frame);
    }
    // Still black or empty: a video that fades in and has no other place to jump to. Watch it from the start.
    if (best->bgra && best->worth < GOOD && open_video(v, &o, 0))
        watch(&o, pkt, frame, side, best);
    return best->bgra != NULL;
}

int main(void)
{
    struct { char magic[4]; uint32_t side; uint64_t size; } job;
    Video v = { 0 };
    Picture p = { 0 };
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
    in = GetStdHandle(STD_INPUT_HANDLE);
    out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!get(&job, sizeof job) || memcmp(job.magic, "DOGT", 4) || job.side < 16 || job.side > 2560 || job.size > INT64_MAX)
        return 1;
    started = GetTickCount64();
    v.size = job.size;
    av_log_set_level(AV_LOG_QUIET);
    if (find(&v, job.side, &p)) {
        uint32_t head[2] = { p.w, p.h };
        if (put("P", 1) && put(head, 8))
            put(p.bgra, (DWORD)p.w * p.h * 4);
    } else
        put("N", 1);
    ExitProcess(0);     // everything goes with it, and nothing of the video is run through once more
}
