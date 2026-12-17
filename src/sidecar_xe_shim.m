// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 KSLengYu
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#include <IOKit/IOKitLib.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <os/log.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <libgen.h>
#include <pthread.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <immintrin.h>

static const char kSidecarFixXeMarker[] __attribute__((used)) = "SidecarFix-Xe";

typedef enum {
    XE_TIER_APPLE_VT = 0,
    XE_TIER_X264     = 1,
    XE_TIER_XE_H264  = 2,
    XE_TIER_XE_HEVC  = 3,
} SidecarTier;

static SidecarTier g_tier = XE_TIER_APPLE_VT;
static BOOL g_use_avx2_csc = YES;
static BOOL g_debug = NO;
static int g_maxKeyInt = 0;
static int g_maxBitrateBps = 22000000;

static const char *tier_name(SidecarTier t) {
    switch (t) {
        case XE_TIER_XE_HEVC: return "xe-hevc";
        case XE_TIER_XE_H264: return "xe-h264";
        case XE_TIER_X264:    return "x264";
        default:              return "apple-vt";
    }
}

static BOOL is_xe_tier(void) {
    return g_tier == XE_TIER_XE_H264 || g_tier == XE_TIER_XE_HEVC;
}

/* ---------------- Optional dynamic libx264 tier (zero compile-time dependency) ---------------- */

#define X264_CSP_NV12 0x0004
#define X264_TYPE_AUTO 0x0000
#define X264_TYPE_IDR  0x0001

typedef struct x264_t x264_t;

typedef struct {
    int i_ref_idc;
    int i_type;
    int b_long_startcode;
    int i_first_mb;
    int i_last_mb;
    int i_payload;
    uint8_t *p_payload;
    int i_padding;
} x264_nal_stub_t;

typedef struct {
    int i_csp;
    int i_plane;
    int i_stride[4];
    uint8_t *plane[4];
} x264_image_stub_t;

typedef struct {
    uint32_t cpu;
    int i_threads;
    int i_lookahead_threads;
    int b_sliced_threads;
    int b_deterministic;
    int b_cpu_independent;
    int i_sync_lookahead;
    int i_width;
    int i_height;
    int i_csp;
    int i_bitdepth;
    uint8_t _opaque_tail[2560];
} x264_param_stub_t;

typedef struct {
    int i_type;
    int i_qpplus1;
    int i_pic_struct;
    int b_keyframe;
    int64_t i_pts;
    int64_t i_dts;
    void *param;
    x264_image_stub_t img;
    uint8_t _opaque_tail[512];
} x264_picture_stub_t;

static void *g_x264_handle = NULL;
static BOOL g_x264_ready = NO;
static int g_x264_build = 0;

static int  (*fn_x264_param_default_preset)(x264_param_stub_t *, const char *, const char *) = NULL;
static int  (*fn_x264_param_parse)(x264_param_stub_t *, const char *, const char *) = NULL;
static int  (*fn_x264_param_apply_profile)(x264_param_stub_t *, const char *) = NULL;
static void (*fn_x264_param_cleanup)(x264_param_stub_t *) = NULL;
static void (*fn_x264_picture_init)(x264_picture_stub_t *) = NULL;
static x264_t *(*fn_x264_encoder_open)(x264_param_stub_t *) = NULL;
static int  (*fn_x264_encoder_encode)(x264_t *, x264_nal_stub_t **, int *, x264_picture_stub_t *, x264_picture_stub_t *) = NULL;
static void (*fn_x264_encoder_close)(x264_t *) = NULL;

static BOOL is_root_owned_safe(const char *path) {
    struct stat st;
    if (!path || lstat(path, &st) != 0 || !S_ISREG(st.st_mode)) return NO;
    if (st.st_uid != 0 || (st.st_mode & (S_IWGRP | S_IWOTH))) return NO;
    char dirbuf[1024];
    strlcpy(dirbuf, path, sizeof(dirbuf));
    char *d = dirname(dirbuf);
    struct stat dst;
    if (!d || lstat(d, &dst) != 0 || !S_ISDIR(dst.st_mode)) return NO;
    return dst.st_uid == 0 && !(dst.st_mode & (S_IWGRP | S_IWOTH));
}

static BOOL try_init_xeenc(void) {
    Dl_info di;
    if (!dladdr((const void *)try_init_xeenc, &di) || !di.dli_fname) return NO;
    char dirbuf[1024], dylibPath[1200];
    strlcpy(dirbuf, di.dli_fname, sizeof(dirbuf));
    snprintf(dylibPath, sizeof(dylibPath), "%s/libxeencvt.dylib", dirname(dirbuf));

    if (!is_root_owned_safe(dylibPath)) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: libxeencvt.dylib not found/root-owned at %{public}s", dylibPath);
        return NO;
    }

    void *h = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: dlopen(%{public}s) failed: %{public}s", dylibPath, dlerror());
        return NO;
    }
    int32_t (*reg)(int) = dlsym(h, "XeEncVT_Register");
    if (!reg) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: missing XeEncVT_Register in %{public}s", dylibPath);
        return NO;
    }
    int32_t r = reg(1200);
    if (r != 0) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: XeEncVT_Register(1200) failed -> %d", (int)r);
        return NO;
    }
    os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: Intel Xe VDEnc registered cleanly (%{public}s)", dylibPath);
    return YES;
}

static BOOL try_init_x264(void) {
    Dl_info di;
    if (!dladdr((const void *)try_init_x264, &di) || !di.dli_fname) return NO;
    char dirbuf[1024], dylibPath[1200];
    strlcpy(dirbuf, di.dli_fname, sizeof(dirbuf));
    snprintf(dylibPath, sizeof(dylibPath), "%s/libx264_sidecar.dylib", dirname(dirbuf));

    if (!is_root_owned_safe(dylibPath)) {
        return NO;
    }

    void *h = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: dlopen(%{public}s) failed: %{public}s; falling back", dylibPath, dlerror());
        return NO;
    }

    fn_x264_param_default_preset = dlsym(h, "x264_param_default_preset");
    fn_x264_param_parse          = dlsym(h, "x264_param_parse");
    fn_x264_param_apply_profile  = dlsym(h, "x264_param_apply_profile");
    fn_x264_param_cleanup        = dlsym(h, "x264_param_cleanup");
    fn_x264_picture_init         = dlsym(h, "x264_picture_init");
    fn_x264_encoder_encode       = dlsym(h, "x264_encoder_encode");
    fn_x264_encoder_close        = dlsym(h, "x264_encoder_close");

    for (int b = 150; b <= 190; b++) {
        char sym[64];
        snprintf(sym, sizeof(sym), "x264_encoder_open_%d", b);
        void *p = dlsym(h, sym);
        if (p) {
            fn_x264_encoder_open = p;
            g_x264_build = b;
            break;
        }
    }

    if (fn_x264_param_default_preset && fn_x264_param_parse && fn_x264_param_apply_profile &&
        fn_x264_picture_init && fn_x264_encoder_open && fn_x264_encoder_encode && fn_x264_encoder_close) {
        g_x264_handle = h;
        g_x264_ready = YES;
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: optional x264 acceleration active (build %d, %{public}s)", g_x264_build, dylibPath);
        return YES;
    } else {
        dlclose(h);
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: incomplete x264 symbols in %{public}s; falling back", dylibPath);
        return NO;
    }
}

static void select_encoder_tier(void) {
    const char *encEnv = getenv("SIDECARFIX_ENCODER");
    if (encEnv && strcasecmp(encEnv, "vt") == 0) {
        g_tier = XE_TIER_APPLE_VT;
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: SIDECARFIX_ENCODER=vt -> Apple VideoToolbox H.264");
        return;
    }
    if (encEnv && strcasecmp(encEnv, "x264") == 0) {
        if (try_init_x264()) {
            g_tier = XE_TIER_X264;
        } else {
            g_tier = XE_TIER_APPLE_VT;
            os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: x264 requested but unavailable -> Apple VideoToolbox H.264");
        }
        return;
    }
    if (try_init_xeenc()) {
        if (encEnv && (strcasecmp(encEnv, "xe-hevc") == 0 || strcasecmp(encEnv, "hevc") == 0)) {
            g_tier = XE_TIER_XE_HEVC;
        } else {
            g_tier = XE_TIER_XE_H264;
        }
        return;
    }
    if (try_init_x264()) {
        g_tier = XE_TIER_X264;
    } else {
        g_tier = XE_TIER_APPLE_VT;
    }
}

typedef struct {
    VTCompressionSessionRef vtSess;
    x264_t *enc;
    int width;
    int height;
    VTCompressionOutputCallback cb;
    void *refCon;
    CMVideoFormatDescriptionRef fmtDesc;
    uint8_t spsBuf[128];
    uint8_t ppsBuf[64];
    size_t spsLen;
    size_t ppsLen;
    dispatch_queue_t queue;
    int64_t frameIdx;
    uint64_t seq;
} X264SessionCtx;

#define MAX_X264_SESSIONS 4
static pthread_mutex_t g_x264_lock = PTHREAD_MUTEX_INITIALIZER;
static X264SessionCtx *g_x264_slots[MAX_X264_SESSIONS];
static uint64_t g_x264_seq = 0;

static void x264_ctx_destroy(X264SessionCtx *ctx) {
    if (!ctx) return;
    if (ctx->queue) {
        dispatch_sync(ctx->queue, ^{
            if (ctx->enc && fn_x264_encoder_close) {
                fn_x264_encoder_close(ctx->enc);
                ctx->enc = NULL;
            }
            if (ctx->fmtDesc) {
                CFRelease(ctx->fmtDesc);
                ctx->fmtDesc = NULL;
            }
        });
    }
    free(ctx);
}

static X264SessionCtx *x264_ctx_lookup(VTCompressionSessionRef sess) {
    if (!sess || !g_x264_ready) return NULL;
    X264SessionCtx *hit = NULL;
    pthread_mutex_lock(&g_x264_lock);
    for (int i = 0; i < MAX_X264_SESSIONS; i++) {
        if (g_x264_slots[i] && g_x264_slots[i]->vtSess == sess) {
            hit = g_x264_slots[i];
            break;
        }
    }
    pthread_mutex_unlock(&g_x264_lock);
    return hit;
}

static BOOL x264_ctx_attach(VTCompressionSessionRef sess, int w, int h,
                            VTCompressionOutputCallback cb, void *refCon) {
    if (!g_x264_ready || !sess || !cb || w <= 0 || h <= 0) return NO;

    x264_param_stub_t param;
    memset(&param, 0, sizeof(param));
    if (fn_x264_param_default_preset(&param, "ultrafast", "zerolatency") < 0) return NO;

    param.i_width = w;
    param.i_height = h;
    param.i_csp = X264_CSP_NV12;
    param.i_bitdepth = 8;

    fn_x264_param_parse(&param, "log-level", "error");
    fn_x264_param_parse(&param, "threads", "4");
    fn_x264_param_parse(&param, "sliced-threads", "1");
    fn_x264_param_parse(&param, "slices", "4");
    fn_x264_param_parse(&param, "annexb", "0");
    fn_x264_param_parse(&param, "repeat-headers", "1");
    fn_x264_param_parse(&param, "cabac", "1");
    fn_x264_param_parse(&param, "8x8dct", "1");
    fn_x264_param_parse(&param, "fps", "60/1");
    fn_x264_param_parse(&param, "keyint", "infinite");
    fn_x264_param_parse(&param, "keyint-min", "1");
    fn_x264_param_parse(&param, "scenecut", "0");
    fn_x264_param_parse(&param, "bframes", "0");
    fn_x264_param_parse(&param, "ref", "1");
    fn_x264_param_parse(&param, "rc-lookahead", "0");
    fn_x264_param_parse(&param, "sync-lookahead", "0");
    fn_x264_param_parse(&param, "crf", "23");
    fn_x264_param_parse(&param, "vbv-maxrate", "28000");
    fn_x264_param_parse(&param, "vbv-bufsize", "1400");
    fn_x264_param_parse(&param, "colorprim", "bt709");
    fn_x264_param_parse(&param, "transfer", "bt709");
    fn_x264_param_parse(&param, "colormatrix", "bt709");
    fn_x264_param_apply_profile(&param, "high");

    x264_t *enc = fn_x264_encoder_open(&param);
    if (fn_x264_param_cleanup) fn_x264_param_cleanup(&param);
    if (!enc) return NO;

    X264SessionCtx *ctx = (X264SessionCtx *)calloc(1, sizeof(X264SessionCtx));
    if (!ctx) {
        fn_x264_encoder_close(enc);
        return NO;
    }
    ctx->vtSess = sess;
    ctx->enc = enc;
    ctx->width = w;
    ctx->height = h;
    ctx->cb = cb;
    ctx->refCon = refCon;
    dispatch_queue_attr_t qa = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    ctx->queue = dispatch_queue_create("com.sidecarfix-xe.x264", qa);

    X264SessionCtx *evicted = NULL;
    pthread_mutex_lock(&g_x264_lock);
    ctx->seq = ++g_x264_seq;
    int slot = -1;
    for (int i = 0; i < MAX_X264_SESSIONS; i++) {
        if (!g_x264_slots[i] || g_x264_slots[i]->vtSess == sess) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        slot = 0;
        for (int i = 1; i < MAX_X264_SESSIONS; i++) {
            if (g_x264_slots[i]->seq < g_x264_slots[slot]->seq) slot = i;
        }
    }
    evicted = g_x264_slots[slot];
    g_x264_slots[slot] = ctx;
    pthread_mutex_unlock(&g_x264_lock);

    if (evicted) x264_ctx_destroy(evicted);
    os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: x264 session ready %dx%d (4-slice zerolatency)", w, h);
    return YES;
}

/* ---------------- Inline hooking utilities ---------------- */

static BOOL patch_mem(void *addr, const void *bytes, size_t len) {
    mach_port_t task = mach_task_self();
    uintptr_t page = (uintptr_t)addr & ~(uintptr_t)0xFFF;
    size_t span = ((uintptr_t)addr + len) - page;
    kern_return_t kr = vm_protect(task, (vm_address_t)page, span, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        kr = vm_protect(task, (vm_address_t)page, span, FALSE,
                        VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
    }
    if (kr != KERN_SUCCESS) return NO;
    memcpy(addr, bytes, len);
    vm_protect(task, (vm_address_t)page, span, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    return YES;
}

static void *make_inline_hook(const char *name, void *target, const uint8_t *expected,
                              size_t plen, void *hookfn, int nop_off, int nop_len) {
    if (!target) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: missing symbol %{public}s", name);
        return NULL;
    }
    if (memcmp(target, expected, plen) != 0) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: %{public}s prologue mismatch", name);
        return NULL;
    }
    uint8_t *tramp = (uint8_t *)mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC,
                                     MAP_ANON | MAP_PRIVATE, -1, 0);
    if (tramp == MAP_FAILED) return NULL;
    memcpy(tramp, target, plen);
    if (nop_off >= 0 && nop_len > 0) {
        memset(tramp + nop_off, 0x90, (size_t)nop_len);
    }
    tramp[plen] = 0xFF;
    tramp[plen + 1] = 0x25;
    memset(tramp + plen + 2, 0, 4);
    uint64_t ret_addr = (uint64_t)target + plen;
    memcpy(tramp + plen + 6, &ret_addr, 8);

    uint8_t jmp[32];
    jmp[0] = 0x48;
    jmp[1] = 0xB8;
    uint64_t dst = (uint64_t)hookfn;
    memcpy(jmp + 2, &dst, 8);
    jmp[10] = 0xFF;
    jmp[11] = 0xE0;
    for (size_t i = 12; i < plen; i++) jmp[i] = 0x90;

    if (!patch_mem(target, jmp, plen)) {
        munmap(tramp, 4096);
        return NULL;
    }
    os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: hooked %{public}s", name);
    return tramp;
}

static const uint8_t *find_pattern_unique(const uint8_t *start, size_t len,
                                          const uint8_t *pat, const uint8_t *mask,
                                          size_t plen, int *out_hits) {
    if (!start || !pat || !mask || plen == 0 || len < plen) {
        if (out_hits) *out_hits = 0;
        return NULL;
    }
    const uint8_t *hit = NULL;
    int hits = 0;
    size_t limit = len - plen;
    for (size_t i = 0; i <= limit; i++) {
        BOOL ok = YES;
        for (size_t j = 0; j < plen; j++) {
            if (mask[j] && start[i + j] != pat[j]) {
                ok = NO;
                break;
            }
        }
        if (ok) {
            hit = start + i;
            hits++;
            if (hits > 1) break;
        }
    }
    if (out_hits) *out_hits = hits;
    return (hits == 1) ? hit : NULL;
}

static void patch_videoprocessing(BOOL allow_hevc) {
    if (allow_hevc) {
        uint8_t *vcp = (uint8_t *)dlsym(RTLD_DEFAULT, "VCPCompressionSessionCreate");
        if (vcp) {
            const uint8_t p1[] = {0x3d,0x31,0x63,0x76,0x68, 0x74,0x00, 0x3d,0x63,0x76,0x68,0x6f};
            const uint8_t m1[] = {1,1,1,1,1, 1,0, 1,1,1,1,1};
            int h1 = 0;
            const uint8_t *hit1 = find_pattern_unique(vcp, 0x2000, p1, m1, sizeof(p1), &h1);
            if (hit1) {
                const uint8_t n2[2] = {0x90, 0x90};
                BOOL ok = patch_mem((void *)(hit1 + 5), n2, 2);
                os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VCP gate patch +%td ok=%d", hit1 + 5 - vcp, (int)ok);
            } else {
                os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VCP gate pattern not unique (hits=%d)", h1);
            }

            const uint8_t p2[] = {0xb9,0x70,0x76,0x74,0x66, 0x0f,0x44,0xc8, 0x89,0x8d,0x00,0x00,0xff,0xff};
            const uint8_t m2[] = {1,1,1,1,1, 1,1,1, 1,1,0,0,1,1};
            int h2 = 0;
            const uint8_t *hit2 = find_pattern_unique(vcp, 0x2000, p2, m2, sizeof(p2), &h2);
            if (hit2) {
                const uint8_t n6[6] = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
                BOOL ok = patch_mem((void *)(hit2 + 8), n6, 6);
                os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VCP ftvp patch +%td ok=%d", hit2 + 8 - vcp, (int)ok);
            } else {
                os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VCP ftvp pattern not unique (hits=%d)", h2);
            }
        }
    }

    const void *vp_base = NULL;
    uint32_t vcnt = _dyld_image_count();
    for (uint32_t i = 0; i < vcnt; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (nm && strlen(nm) >= 16 && strcmp(nm + strlen(nm) - 16, "/VideoProcessing") == 0) {
            vp_base = _dyld_get_image_header(i);
            break;
        }
    }
    if (!vp_base) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VideoProcessing image not loaded");
        return;
    }
    unsigned long text_sz = 0;
    const uint8_t *text_ptr = getsectiondata((const struct mach_header_64 *)vp_base,
                                             "__TEXT", "__text", &text_sz);
    const uint8_t p3[] = {0x84,0xc0, 0x74,0x00, 0x49,0x8b,0xb4,0x24,0x00,0x00,0x00,0x00,
                          0x41,0x8b,0x44,0x24,0x00, 0x31,0xd2, 0x3d,0x30,0x63,0x76,0x68};
    const uint8_t m3[] = {1,1, 1,0, 1,1,1,1,0,0,1,1, 1,1,1,1,0, 1,1, 1,1,1,1,1};
    int h3 = 0;
    const uint8_t *hit3 = find_pattern_unique(text_ptr, (size_t)text_sz, p3, m3, sizeof(p3), &h3);
    if (hit3) {
        const uint8_t jmpb = 0xeb;
        BOOL ok = patch_mem((void *)(hit3 + 2), &jmpb, 1);
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VCP EOD patch +%td ok=%d",
               hit3 + 2 - (const uint8_t *)vp_base, (int)ok);
    } else {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VCP EOD pattern not unique (hits=%d)", h3);
    }
}

/* ---------------- VideoToolbox hooks (Tier 1 Apple VT + Tier 2 x264) ---------------- */

static OSStatus (*g_orig_vtcscwo)(CFAllocatorRef, int32_t, int32_t, CMVideoCodecType,
                                  CFDictionaryRef, CFDictionaryRef, CFAllocatorRef,
                                  VTCompressionOutputCallback, void *, CFDictionaryRef,
                                  VTCompressionSessionRef *) = NULL;
static OSStatus (*g_orig_vtset)(VTSessionRef, CFStringRef, CFTypeRef) = NULL;
static OSStatus (*g_orig_vtsetprops)(VTSessionRef, CFDictionaryRef) = NULL;
static OSStatus (*g_orig_vtenc)(VTCompressionSessionRef, CVImageBufferRef, CMTime, CMTime,
                                CFDictionaryRef, void *, VTEncodeInfoFlags *) = NULL;
static OSStatus (*g_orig_vtcomp)(VTCompressionSessionRef, CMTime) = NULL;
static CGDisplayStreamRef (*g_orig_cgds)(CGDirectDisplayID, size_t, size_t, int32_t,
                                         CFDictionaryRef, dispatch_queue_t,
                                         CGDisplayStreamFrameAvailableHandler) = NULL;

/* AVConference's H.264 RTP packetizer (ReadFirstMBAndSliceType) rejects any NAL unit < 12 bytes
 * and expects only VCL slice NALs (types 1..5). ITU-T H.264 Sec. 7.4.1 allows arbitrary trailing
 * 0x00 bytes (trailing_zero_8bits) after rbsp_stop_one_bit. Pad every VCL slice NAL < 16 bytes
 * to 16 bytes and strip non-VCL SEI/AUD NALs for both Tier 1 (Apple VT) and Tier 2 (x264). */
#define MIN_AVCC_SLICE_NAL_LEN 16u

typedef struct {
    VTCompressionOutputCallback origCB;
    void *origRef;
} VTCBWrap;

static CMSampleBufferRef sanitize_vt_h264_sbuf(CMSampleBufferRef sbuf) {
    if (!sbuf) return NULL;
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
    if (!bb) return NULL;
    size_t dl = 0;
    char *dp = NULL;
    if (CMBlockBufferGetDataPointer(bb, 0, NULL, &dl, &dp) != noErr || !dp || dl < 5) return NULL;

    BOOL needsRewrite = NO;
    size_t outCap = 0;
    size_t off = 0;
    while (off + 4 <= dl) {
        uint32_t nl = ((uint8_t)dp[off] << 24) | ((uint8_t)dp[off + 1] << 16) |
                      ((uint8_t)dp[off + 2] << 8) | (uint8_t)dp[off + 3];
        if (nl == 0 || off + 4 + nl > dl) break;
        uint8_t t = (uint8_t)dp[off + 4] & 0x1fu;
        if (t < 1 || t > 5) {
            needsRewrite = YES;
        } else {
            uint32_t outLen = nl < MIN_AVCC_SLICE_NAL_LEN ? MIN_AVCC_SLICE_NAL_LEN : nl;
            if (outLen != nl) needsRewrite = YES;
            outCap += 4u + (size_t)outLen;
        }
        off += 4u + (size_t)nl;
    }
    if (!needsRewrite || outCap == 0) return NULL;

    uint8_t *mem = (uint8_t *)calloc(1, outCap);
    if (!mem) return NULL;
    size_t woff = 0;
    off = 0;
    BOOL isIDR = NO;
    while (off + 4 <= dl) {
        uint32_t nl = ((uint8_t)dp[off] << 24) | ((uint8_t)dp[off + 1] << 16) |
                      ((uint8_t)dp[off + 2] << 8) | (uint8_t)dp[off + 3];
        if (nl == 0 || off + 4 + nl > dl) break;
        uint8_t t = (uint8_t)dp[off + 4] & 0x1fu;
        if (t >= 1 && t <= 5) {
            if (t == 5) isIDR = YES;
            uint32_t outLen = nl < MIN_AVCC_SLICE_NAL_LEN ? MIN_AVCC_SLICE_NAL_LEN : nl;
            mem[woff + 0] = (uint8_t)((outLen >> 24) & 0xffu);
            mem[woff + 1] = (uint8_t)((outLen >> 16) & 0xffu);
            mem[woff + 2] = (uint8_t)((outLen >> 8) & 0xffu);
            mem[woff + 3] = (uint8_t)(outLen & 0xffu);
            memcpy(mem + woff + 4, dp + off + 4, nl);
            woff += 4u + (size_t)outLen;
        }
        off += 4u + (size_t)nl;
    }

    CMBlockBufferRef newBB = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, mem, woff, kCFAllocatorDefault,
                                           NULL, 0, woff, 0, &newBB) != noErr || !newBB) {
        free(mem);
        return NULL;
    }
    CMSampleTimingInfo timing;
    if (CMSampleBufferGetSampleTimingInfo(sbuf, 0, &timing) != noErr) {
        timing.duration = CMSampleBufferGetDuration(sbuf);
        timing.presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(sbuf);
        timing.decodeTimeStamp = CMSampleBufferGetDecodeTimeStamp(sbuf);
    }
    CMSampleBufferRef newSB = NULL;
    if (CMSampleBufferCreateReady(kCFAllocatorDefault, newBB,
                                  CMSampleBufferGetFormatDescription(sbuf),
                                  1, 1, &timing, 1, &woff, &newSB) != noErr || !newSB) {
        CFRelease(newBB);
        return NULL;
    }
    CFRelease(newBB);

    CFArrayRef newArr = CMSampleBufferGetSampleAttachmentsArray(newSB, true);
    if (newArr && CFArrayGetCount(newArr) > 0) {
        CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(newArr, 0);
        if (isIDR) {
            CFDictionaryRemoveValue(d, kCMSampleAttachmentKey_NotSync);
            CFDictionarySetValue(d, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanFalse);
        } else {
            CFDictionarySetValue(d, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
            CFDictionarySetValue(d, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanTrue);
        }
    }
    return newSB;
}

static void shim_vt_hevc_cb(void *ref, void *srcRef, OSStatus st,
                            VTEncodeInfoFlags flags, CMSampleBufferRef sbuf) {
    VTCBWrap *w = (VTCBWrap *)ref;
    static int hevc_log_cnt = 0;
    int idx = __sync_fetch_and_add(&hevc_log_cnt, 1);
    if (st == noErr && sbuf) {
        CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
        size_t dl = 0;
        char *dp = NULL;
        if (bb && CMBlockBufferGetDataPointer(bb, 0, NULL, &dl, &dp) == noErr && dp) {
            size_t off = 0;
            int changed = 0, nnals = 0;
            uint8_t first_t = 0;
            while (off + 5 <= dl) {
                uint32_t nl = ((uint8_t)dp[off] << 24) |
                              ((uint8_t)dp[off + 1] << 16) |
                              ((uint8_t)dp[off + 2] << 8) |
                              (uint8_t)dp[off + 3];
                if (nl == 0 || off + 4 + nl > dl) break;
                uint8_t t = ((uint8_t)dp[off + 4] >> 1) & 0x3f;
                if (nnals == 0) first_t = t;
                nnals++;
                if (t == 19) {
                    dp[off + 4] = (char)(((uint8_t)dp[off + 4] & 0x81) | (20 << 1));
                    changed++;
                    if (nnals == 1) first_t = 20;
                }
                off += 4 + nl;
            }
            if (changed) {
                CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sbuf, true);
                if (arr && CFArrayGetCount(arr) > 0) {
                    CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
                    CFDictionaryRemoveValue(d, kCMSampleAttachmentKey_NotSync);
                    CFDictionarySetValue(d, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanFalse);
                    CFDictionarySetValue(d, CFSTR("HEVCSyncSampleNALUnitType"),
                                         (__bridge CFNumberRef)@(20));
                }
            }
            if (g_debug && idx < 10) {
                os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: hevc_cb#%d len=%zu nnals=%d first_t=%u idr19->20=%d",
                       idx, dl, nnals, (unsigned)first_t, changed);
            }
        }
    } else if (g_debug && idx < 10) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: hevc_cb#%d ERR st=%d sbuf=%p", idx, (int)st, sbuf);
    }
    w->origCB(w->origRef, srcRef, st, flags, sbuf);
}

static void shim_vt_h264_cb(void *ref, void *srcRef, OSStatus st,
                            VTEncodeInfoFlags flags, CMSampleBufferRef sbuf) {
    VTCBWrap *w = (VTCBWrap *)ref;
    static int h264_log_cnt = 0;
    int idx = __sync_fetch_and_add(&h264_log_cnt, 1);
    if (st == noErr && sbuf) {
        if (g_debug && idx < 10) {
            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
            size_t dl = bb ? CMBlockBufferGetDataLength(bb) : 0;
            os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: h264_cb#%d len=%zu", idx, dl);
        }
        CMSampleBufferRef fixed = sanitize_vt_h264_sbuf(sbuf);
        if (fixed) {
            w->origCB(w->origRef, srcRef, st, flags, fixed);
            CFRelease(fixed);
            return;
        }
    } else if (g_debug && idx < 10) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: h264_cb#%d ERR st=%d sbuf=%p", idx, (int)st, sbuf);
    }
    w->origCB(w->origRef, srcRef, st, flags, sbuf);
}

static OSStatus hook_VTCSCWO(CFAllocatorRef alloc, int32_t w, int32_t h,
                             CMVideoCodecType codec, CFDictionaryRef encSpec,
                             CFDictionaryRef srcAttr, CFAllocatorRef compAlloc,
                             VTCompressionOutputCallback cb, void *refCon,
                             CFDictionaryRef opts, VTCompressionSessionRef *sessOut) {
    if (g_tier == XE_TIER_XE_HEVC && codec == kCMVideoCodecType_HEVC) {
        CFMutableDictionaryRef mspec = encSpec
            ? CFDictionaryCreateMutableCopy(NULL, 0, encSpec)
            : CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                        &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(mspec, CFSTR("EncoderID"), CFSTR("com.wtl.videoencoder.xe.hevc"));
        VTCompressionOutputCallback passCB = cb;
        void *passRef = refCon;
        if (cb) {
            VTCBWrap *wrap = (VTCBWrap *)calloc(1, sizeof(VTCBWrap));
            if (wrap) {
                wrap->origCB = cb;
                wrap->origRef = refCon;
                passCB = shim_vt_hevc_cb;
                passRef = wrap;
            }
        }
        OSStatus st = g_orig_vtcscwo(alloc, w, h, kCMVideoCodecType_HEVC, mspec,
                                     srcAttr, compAlloc, passCB, passRef, opts, sessOut);
        CFRelease(mspec);
        if (st == 0 && sessOut && *sessOut) {
            OSStatus (*setp)(VTSessionRef, CFStringRef, CFTypeRef) =
                g_orig_vtset ? g_orig_vtset : VTSessionSetProperty;
            OSStatus s0 = setp(*sessOut, kVTVideoEncoderSpecification_EnableLowLatencyRateControl, kCFBooleanTrue);
            OSStatus s1 = setp(*sessOut, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
            OSStatus s2 = setp(*sessOut, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
            OSStatus s3 = setp(*sessOut, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
            OSStatus s4 = setp(*sessOut, kVTCompressionPropertyKey_ReferenceBufferCount, (__bridge CFNumberRef)@(1));
            (void)setp(*sessOut, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)@(60));
            OSStatus s5 = 0;
            if (g_maxKeyInt > 0) {
                s5 = setp(*sessOut, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(g_maxKeyInt));
            }
            os_log(OS_LOG_DEFAULT,
                   "SidecarFix-Xe: XeEncVT HEVC session %dx%d LL=%d RT=%d AFR=%d Speed=%d refs1=%d keyint=%d(%d)",
                   w, h, (int)s0, (int)s1, (int)s2, (int)s3, (int)s4, g_maxKeyInt, (int)s5);
        }
        return st;
    }

    /* VideoProcessing rewrites H.264 ('avc1') to legacy single-core FaceTime 'ftvc' (0x66747663).
     * Redirect both 'ftvc' and 'avc1' to standard H.264 ('avc1') for XeEncVT, x264, or Apple VT. */
    if (codec == (CMVideoCodecType)0x66747663u || codec == kCMVideoCodecType_H264) {
        NSString *encId = (g_tier == XE_TIER_XE_H264 || g_tier == XE_TIER_XE_HEVC)
            ? @"com.wtl.videoencoder.xe.avc"
            : @"com.apple.videotoolbox.videoencoder.h264";
        NSDictionary *vtSpec = @{ @"EncoderID": encId };
        VTCompressionOutputCallback passCB = cb;
        void *passRef = refCon;
        if (g_tier != XE_TIER_X264 && cb) {
            VTCBWrap *wrap = (VTCBWrap *)calloc(1, sizeof(VTCBWrap));
            if (wrap) {
                wrap->origCB = cb;
                wrap->origRef = refCon;
                passCB = shim_vt_h264_cb;
                passRef = wrap;
            }
        }
        OSStatus st = g_orig_vtcscwo(alloc, w, h, kCMVideoCodecType_H264,
                                     (__bridge CFDictionaryRef)vtSpec,
                                     srcAttr, compAlloc, passCB, passRef, opts, sessOut);
        if (st == 0 && sessOut && *sessOut) {
            BOOL usedX264 = NO;
            if (g_tier == XE_TIER_X264 && g_x264_ready && cb) {
                usedX264 = x264_ctx_attach(*sessOut, w, h, cb, refCon);
            }
            if (!usedX264) {
                OSStatus (*setp)(VTSessionRef, CFStringRef, CFTypeRef) =
                    g_orig_vtset ? g_orig_vtset : VTSessionSetProperty;
                if (is_xe_tier()) {
                    OSStatus s0 = setp(*sessOut, kVTVideoEncoderSpecification_EnableLowLatencyRateControl, kCFBooleanTrue);
                    OSStatus s1 = setp(*sessOut, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
                    OSStatus s2 = setp(*sessOut, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
                    OSStatus s3 = setp(*sessOut, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
                    OSStatus s4 = setp(*sessOut, kVTCompressionPropertyKey_ReferenceBufferCount, (__bridge CFNumberRef)@(1));
                    (void)setp(*sessOut, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef)@(60));
                    OSStatus s5 = 0;
                    if (g_maxKeyInt > 0) {
                        s5 = setp(*sessOut, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFNumberRef)@(g_maxKeyInt));
                    }
                    os_log(OS_LOG_DEFAULT,
                           "SidecarFix-Xe: XeEncVT H.264 session %dx%d LL=%d RT=%d AFR=%d Speed=%d refs1=%d keyint=%d(%d)",
                           w, h, (int)s0, (int)s1, (int)s2, (int)s3, (int)s4, g_maxKeyInt, (int)s5);
                } else {
                    int ncpu = (int)sysconf(_SC_NPROCESSORS_ONLN);
                    if (ncpu < 4) ncpu = 4;
                    if (ncpu > 16) ncpu = 16;
                    OSStatus s1 = setp(*sessOut, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
                    OSStatus s2 = setp(*sessOut, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
                    OSStatus s3 = setp(*sessOut, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
                    OSStatus s4 = setp(*sessOut, CFSTR("NumberOfParallelCores"), (__bridge CFNumberRef)@(ncpu));
                    OSStatus s5 = setp(*sessOut, CFSTR("NumberOfSlices"), (__bridge CFNumberRef)@(4));
                    OSStatus s6 = setp(*sessOut, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CAVLC);
                    OSStatus s7 = setp(*sessOut, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_AutoLevel);
                    OSStatus s8 = setp(*sessOut, kVTCompressionPropertyKey_Quality, (__bridge CFNumberRef)@(0.42));
                    OSStatus s9 = setp(*sessOut, kVTCompressionPropertyKey_MaxFrameDelayCount, (__bridge CFNumberRef)@(0));
                    os_log(OS_LOG_DEFAULT,
                           "SidecarFix-Xe: Apple VT H.264 baseline %dx%d cores=%d RT=%d AFR=%d Speed=%d C=%d S4=%d CAVLC=%d Base=%d Q=%d D0=%d",
                           w, h, ncpu, (int)s1, (int)s2, (int)s3, (int)s4, (int)s5, (int)s6, (int)s7, (int)s8, (int)s9);
                }
            }
        }
        return st;
    }
    return g_orig_vtcscwo(alloc, w, h, codec, encSpec, srcAttr, compAlloc, cb, refCon, opts, sessOut);
}

static int cap_xe_bitrate_bps(int br) {
    if (br <= 0) return br;
    if (g_maxBitrateBps > 0 && br > g_maxBitrateBps) return g_maxBitrateBps;
    return br;
}

static CFTypeRef normalize_vt_prop(CFStringRef key, CFTypeRef val, BOOL *outSkip, BOOL *outRetain) {
    *outSkip = NO;
    *outRetain = NO;
    if (!key) return val;
    if (CFEqual(key, kVTCompressionPropertyKey_AllowFrameReordering)) {
        return kCFBooleanFalse;
    } else if (CFEqual(key, kVTCompressionPropertyKey_RealTime)) {
        return kCFBooleanTrue;
    } else if (CFEqual(key, kVTCompressionPropertyKey_ReferenceBufferCount)) {
        return (__bridge CFNumberRef)@(1);
    } else if (is_xe_tier() && (CFEqual(key, kVTCompressionPropertyKey_MaxKeyFrameInterval) ||
                                CFEqual(key, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration))) {
        if (g_maxKeyInt == 0) {
            *outSkip = YES;
            return val;
        }
        if (CFEqual(key, kVTCompressionPropertyKey_MaxKeyFrameInterval)) {
            int req = [(__bridge NSNumber *)val isKindOfClass:[NSNumber class]] ? [(__bridge NSNumber *)val intValue] : 0;
            if (req <= 0 || req > g_maxKeyInt) {
                return (__bridge CFNumberRef)@(g_maxKeyInt);
            }
        }
    } else if (g_tier == XE_TIER_APPLE_VT && CFEqual(key, kVTCompressionPropertyKey_H264EntropyMode)) {
        return kVTH264EntropyMode_CAVLC;
    } else if (g_tier == XE_TIER_APPLE_VT && CFEqual(key, kVTCompressionPropertyKey_AverageBitRate)) {
        *outSkip = YES;
        return val;
    } else if (is_xe_tier() && g_maxBitrateBps > 0 && CFEqual(key, kVTCompressionPropertyKey_AverageBitRate)) {
        int br = [(__bridge NSNumber *)val isKindOfClass:[NSNumber class]] ? [(__bridge NSNumber *)val intValue] : 0;
        if (br > g_maxBitrateBps) {
            int eff = cap_xe_bitrate_bps(br);
            *outRetain = YES;
            return CFNumberCreate(NULL, kCFNumberIntType, &eff);
        }
    } else if (is_xe_tier() && g_maxBitrateBps > 0 && CFEqual(key, kVTCompressionPropertyKey_DataRateLimits)) {
        NSArray *arr = (__bridge NSArray *)val;
        if ([arr isKindOfClass:[NSArray class]] && arr.count >= 2) {
            NSMutableArray *scaled = [NSMutableArray arrayWithCapacity:arr.count];
            for (NSUInteger i = 0; i + 1 < arr.count; i += 2) {
                double bytes = [arr[i] isKindOfClass:[NSNumber class]] ? [arr[i] doubleValue] : 0.0;
                double sec = [arr[i + 1] isKindOfClass:[NSNumber class]] ? [arr[i + 1] doubleValue] : 1.0;
                if (bytes > 0.0 && sec > 0.0) {
                    int bps = (int)(bytes * 8.0 / sec);
                    int eff = cap_xe_bitrate_bps(bps);
                    double eff_bytes = (double)eff * sec / 8.0;
                    [scaled addObject:@((long long)llround(eff_bytes))];
                    [scaled addObject:@(sec)];
                } else {
                    [scaled addObject:arr[i]];
                    [scaled addObject:arr[i + 1]];
                }
            }
            if (scaled.count > 0) {
                *outRetain = YES;
                return CFBridgingRetain(scaled);
            }
        }
    }
    return val;
}

static OSStatus hook_VTSetProp(VTSessionRef sess, CFStringRef key, CFTypeRef val) {
    if (!sess) return -12902;
    BOOL skip = NO, owned = NO;
    CFTypeRef nval = normalize_vt_prop(key, val, &skip, &owned);
    if (skip) return 0;
    OSStatus st = g_orig_vtset(sess, key, nval);
    static int setp_log_cnt = 0;
    if (g_debug && setp_log_cnt < 40 && key) {
        setp_log_cnt++;
        NSString *vdesc = nval ? [[(__bridge id)nval description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] : @"nil";
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: SetProp(%{public}s = %{public}s) -> %d",
               [[(__bridge NSString *)key description] UTF8String], [vdesc UTF8String], (int)st);
    }
    if (owned && nval) CFRelease(nval);
    /* Mask ftvc-private properties (such as CallerID) that standard VT/XeEncVT does not implement */
    if (st == -12900 || (st != 0 && key && CFEqual(key, kVTCompressionPropertyKey_ProfileLevel))) {
        return 0;
    }
    return st;
}

static OSStatus hook_VTSetProps(VTSessionRef sess, CFDictionaryRef propDict) {
    if (!sess || !propDict) return -12902;
    CFMutableDictionaryRef mod = CFDictionaryCreateMutable(NULL, CFDictionaryGetCount(propDict),
                                                         &kCFTypeDictionaryKeyCallBacks,
                                                         &kCFTypeDictionaryValueCallBacks);
    if (!mod) return g_orig_vtsetprops(sess, propDict);
    NSDictionary *src = (__bridge NSDictionary *)propDict;
    for (id rawKey in src) {
        if (![rawKey isKindOfClass:[NSString class]]) {
            CFDictionarySetValue(mod, (__bridge CFTypeRef)rawKey, (__bridge CFTypeRef)src[rawKey]);
            continue;
        }
        CFStringRef k = (__bridge CFStringRef)rawKey;
        CFTypeRef v = (__bridge CFTypeRef)src[rawKey];
        BOOL skip = NO, owned = NO;
        CFTypeRef nv = normalize_vt_prop(k, v, &skip, &owned);
        if (!skip && nv) {
            CFDictionarySetValue(mod, k, nv);
        }
        if (owned && nv) CFRelease(nv);
    }
    OSStatus st = g_orig_vtsetprops(sess, mod);
    CFRelease(mod);
    return st;
}

static OSStatus hook_VTEncodeFrame(VTCompressionSessionRef sess, CVImageBufferRef img,
                                   CMTime pts, CMTime dur, CFDictionaryRef frameProps,
                                   void *srcFrameRef, VTEncodeInfoFlags *infoOut) {
    X264SessionCtx *ctx = x264_ctx_lookup(sess);
    if (!ctx || !img) {
        CFMutableDictionaryRef modProps = NULL;
        CFDictionaryRef passProps = frameProps;
        if (frameProps && is_xe_tier()) {
            CFTypeRef fk = CFDictionaryGetValue(frameProps, kVTEncodeFrameOptionKey_ForceKeyFrame);
            if (fk && CFGetTypeID(fk) == CFNumberGetTypeID()) {
                int v = 0;
                CFNumberGetValue((CFNumberRef)fk, kCFNumberIntType, &v);
                if (v != 0) {
                    modProps = CFDictionaryCreateMutableCopy(NULL, 0, frameProps);
                    if (modProps) {
                        CFDictionarySetValue(modProps, kVTEncodeFrameOptionKey_ForceKeyFrame, kCFBooleanTrue);
                        passProps = modProps;
                    }
                }
            }
        }
        OSStatus st = g_orig_vtenc(sess, img, pts, dur, passProps, srcFrameRef, infoOut);
        if (modProps) CFRelease(modProps);
        return st;
    }
    OSType pf = CVPixelBufferGetPixelFormatType(img);
    if (pf != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
        pf != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
        return g_orig_vtenc(sess, img, pts, dur, frameProps, srcFrameRef, infoOut);
    }

    BOOL forceIDR = NO;
    if (frameProps) {
        CFTypeRef fk = CFDictionaryGetValue(frameProps, kVTEncodeFrameOptionKey_ForceKeyFrame);
        if (fk == kCFBooleanTrue) forceIDR = YES;
    }

    if (infoOut) *infoOut = kVTEncodeInfo_Asynchronous;
    CVPixelBufferRetain(img);
    IOSurfaceRef surf = CVPixelBufferGetIOSurface(img);
    if (surf) IOSurfaceIncrementUseCount(surf);

    dispatch_async(ctx->queue, ^{
        if (!ctx->enc) {
            if (surf) IOSurfaceDecrementUseCount(surf);
            CVPixelBufferRelease(img);
            return;
        }
        CVPixelBufferLockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
        x264_picture_stub_t pic_in, pic_out;
        memset(&pic_in, 0, sizeof(pic_in));
        memset(&pic_out, 0, sizeof(pic_out));
        fn_x264_picture_init(&pic_in);

        int64_t fidx = ctx->frameIdx++;
        pic_in.i_type = (forceIDR || fidx == 0) ? X264_TYPE_IDR : X264_TYPE_AUTO;
        pic_in.i_pts = fidx;
        pic_in.img.i_csp = X264_CSP_NV12;
        pic_in.img.i_plane = 2;
        pic_in.img.i_stride[0] = (int)CVPixelBufferGetBytesPerRowOfPlane(img, 0);
        pic_in.img.i_stride[1] = (int)CVPixelBufferGetBytesPerRowOfPlane(img, 1);
        pic_in.img.plane[0] = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(img, 0);
        pic_in.img.plane[1] = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(img, 1);

        x264_nal_stub_t *nals = NULL;
        int nnal = 0;
        int encBytes = fn_x264_encoder_encode(ctx->enc, &nals, &nnal, &pic_in, &pic_out);
        CVPixelBufferUnlockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
        if (surf) IOSurfaceDecrementUseCount(surf);
        CVPixelBufferRelease(img);

        if (encBytes <= 0 || !nals || nnal <= 0) {
            ctx->cb(ctx->refCon, srcFrameRef, -12902, 0, NULL);
            return;
        }

        const uint8_t *sps = NULL, *pps = NULL;
        size_t spsLen = 0, ppsLen = 0;
        size_t vclBytes = 0;
        BOOL isIDR = (pic_out.b_keyframe != 0);

        for (int i = 0; i < nnal; i++) {
            if (!nals[i].p_payload || nals[i].i_payload <= 4) continue;
            int t = nals[i].i_type;
            if (t == 7) {
                sps = nals[i].p_payload + 4;
                spsLen = (size_t)(nals[i].i_payload - 4);
            } else if (t == 8) {
                pps = nals[i].p_payload + 4;
                ppsLen = (size_t)(nals[i].i_payload - 4);
            } else if (t >= 1 && t <= 5) {
                if (t == 5) isIDR = YES;
                uint32_t rawLen = (uint32_t)(nals[i].i_payload - 4);
                uint32_t outLen = rawLen < MIN_AVCC_SLICE_NAL_LEN ? MIN_AVCC_SLICE_NAL_LEN : rawLen;
                vclBytes += 4u + (size_t)outLen;
            }
        }

        if (sps && pps && spsLen > 0 && ppsLen > 0) {
            BOOL changed = !ctx->fmtDesc ||
                           spsLen != ctx->spsLen || ppsLen != ctx->ppsLen ||
                           spsLen > sizeof(ctx->spsBuf) || ppsLen > sizeof(ctx->ppsBuf) ||
                           memcmp(ctx->spsBuf, sps, spsLen) != 0 ||
                           memcmp(ctx->ppsBuf, pps, ppsLen) != 0;
            if (changed) {
                const uint8_t *psPtrs[2] = { sps, pps };
                const size_t psSizes[2] = { spsLen, ppsLen };
                CMVideoFormatDescriptionRef newFmt = NULL;
                if (CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, 2,
                                                                        psPtrs, psSizes, 4, &newFmt) == noErr && newFmt) {
                    if (ctx->fmtDesc) CFRelease(ctx->fmtDesc);
                    ctx->fmtDesc = newFmt;
                    if (spsLen <= sizeof(ctx->spsBuf) && ppsLen <= sizeof(ctx->ppsBuf)) {
                        memcpy(ctx->spsBuf, sps, spsLen);
                        memcpy(ctx->ppsBuf, pps, ppsLen);
                        ctx->spsLen = spsLen;
                        ctx->ppsLen = ppsLen;
                    } else {
                        ctx->spsLen = 0;
                        ctx->ppsLen = 0;
                    }
                }
            }
        }

        if (!ctx->fmtDesc || vclBytes == 0) {
            ctx->cb(ctx->refCon, srcFrameRef, -12902, 0, NULL);
            return;
        }

        uint8_t *mem = (uint8_t *)calloc(1, vclBytes);
        if (!mem) {
            ctx->cb(ctx->refCon, srcFrameRef, -12902, 0, NULL);
            return;
        }
        size_t off = 0;
        for (int i = 0; i < nnal; i++) {
            if (!nals[i].p_payload || nals[i].i_payload <= 4) continue;
            int t = nals[i].i_type;
            if (t >= 1 && t <= 5) {
                uint32_t rawLen = (uint32_t)(nals[i].i_payload - 4);
                uint32_t outLen = rawLen < MIN_AVCC_SLICE_NAL_LEN ? MIN_AVCC_SLICE_NAL_LEN : rawLen;
                mem[off + 0] = (uint8_t)((outLen >> 24) & 0xffu);
                mem[off + 1] = (uint8_t)((outLen >> 16) & 0xffu);
                mem[off + 2] = (uint8_t)((outLen >> 8) & 0xffu);
                mem[off + 3] = (uint8_t)(outLen & 0xffu);
                memcpy(mem + off + 4, nals[i].p_payload + 4, rawLen);
                off += 4u + (size_t)outLen;
            }
        }

        CMBlockBufferRef bb = NULL;
        OSStatus bst = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, mem, off,
                                                          kCFAllocatorDefault, NULL, 0, off, 0, &bb);
        if (bst != noErr || !bb) {
            free(mem);
            ctx->cb(ctx->refCon, srcFrameRef, bst ? bst : -12902, 0, NULL);
            return;
        }

        CMSampleTimingInfo timing;
        timing.duration = dur;
        timing.presentationTimeStamp = pts;
        timing.decodeTimeStamp = kCMTimeInvalid;

        CMSampleBufferRef sbuf = NULL;
        OSStatus sst = CMSampleBufferCreateReady(kCFAllocatorDefault, bb, ctx->fmtDesc,
                                                 1, 1, &timing, 1, &off, &sbuf);
        CFRelease(bb);
        if (sst != noErr || !sbuf) {
            ctx->cb(ctx->refCon, srcFrameRef, sst ? sst : -12902, 0, NULL);
            return;
        }

        CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sbuf, true);
        if (arr && CFArrayGetCount(arr) > 0) {
            CFMutableDictionaryRef att = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
            /* CoreMedia convention: omit NotSync entirely on sync (IDR) samples */
            if (isIDR) {
                CFDictionaryRemoveValue(att, kCMSampleAttachmentKey_NotSync);
                CFDictionarySetValue(att, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanFalse);
            } else {
                CFDictionarySetValue(att, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
                CFDictionarySetValue(att, kCMSampleAttachmentKey_DependsOnOthers, kCFBooleanTrue);
            }
        }

        ctx->cb(ctx->refCon, srcFrameRef, noErr, 0, sbuf);
        CFRelease(sbuf);
    });
    return noErr;
}

static OSStatus hook_VTCompleteFrames(VTCompressionSessionRef sess, CMTime completeUntil) {
    X264SessionCtx *ctx = x264_ctx_lookup(sess);
    if (ctx && ctx->queue) {
        dispatch_sync(ctx->queue, ^{});
        return noErr;
    }
    return g_orig_vtcomp(sess, completeUntil);
}

/* ---------------- 16-Band AVX2 BT.709 BGRA -> 420v (NV12) Ring Pool ---------------- */

static void bgra_2rows_to_420v_avx2(const uint8_t * restrict src0,
                                    const uint8_t * restrict src1,
                                    uint8_t * restrict dstY0,
                                    uint8_t * restrict dstY1,
                                    uint8_t * restrict dstUV,
                                    size_t w) {
    size_t x = 0;
    const __m256i mff  = _mm256_set1_epi32(0xFF);
    const __m256i zero = _mm256_setzero_si256();
    const __m256i c16  = _mm256_set1_epi32(16);
    const __m256i c235 = _mm256_set1_epi32(235);
    const __m256i c128 = _mm256_set1_epi32(128);
    const __m256i yr   = _mm256_set1_epi32(47);
    const __m256i yg   = _mm256_set1_epi32(157);
    const __m256i yb   = _mm256_set1_epi32(16);

    const __m128i c2_128   = _mm_set1_epi32(2);
    const __m128i c16_128  = _mm_set1_epi32(16);
    const __m128i c240_128 = _mm_set1_epi32(240);
    const __m128i c128_128 = _mm_set1_epi32(128);
    const __m128i ur128    = _mm_set1_epi32(-26);
    const __m128i ug128    = _mm_set1_epi32(-86);
    const __m128i ub128    = _mm_set1_epi32(112);
    const __m128i vr128    = _mm_set1_epi32(112);
    const __m128i vg128    = _mm_set1_epi32(-102);
    const __m128i vb128    = _mm_set1_epi32(-10);

    const BOOL aligned32 = ((((uintptr_t)src0 | (uintptr_t)src1) & 31u) == 0);

    for (; x + 8 <= w; x += 8) {
        __m256i px0 = aligned32
            ? _mm256_stream_load_si256((const __m256i *)(src0 + x * 4))
            : _mm256_loadu_si256((const __m256i *)(src0 + x * 4));
        __m256i b0 = _mm256_and_si256(px0, mff);
        __m256i g0 = _mm256_and_si256(_mm256_srli_epi32(px0, 8), mff);
        __m256i r0 = _mm256_and_si256(_mm256_srli_epi32(px0, 16), mff);

        __m256i y0_32 = _mm256_add_epi32(
            _mm256_add_epi32(_mm256_mullo_epi32(r0, yr), _mm256_mullo_epi32(g0, yg)),
            _mm256_add_epi32(_mm256_mullo_epi32(b0, yb), c128));
        y0_32 = _mm256_add_epi32(_mm256_srai_epi32(y0_32, 8), c16);
        y0_32 = _mm256_max_epi32(c16, _mm256_min_epi32(c235, y0_32));

        __m256i y0_16 = _mm256_permute4x64_epi64(_mm256_packus_epi32(y0_32, zero), 0xD8);
        __m128i y0_8  = _mm_packus_epi16(_mm256_castsi256_si128(y0_16), _mm_setzero_si128());
        _mm_storel_epi64((__m128i *)(dstY0 + x), y0_8);

        __m256i px1 = aligned32
            ? _mm256_stream_load_si256((const __m256i *)(src1 + x * 4))
            : _mm256_loadu_si256((const __m256i *)(src1 + x * 4));
        __m256i b1 = _mm256_and_si256(px1, mff);
        __m256i g1 = _mm256_and_si256(_mm256_srli_epi32(px1, 8), mff);
        __m256i r1 = _mm256_and_si256(_mm256_srli_epi32(px1, 16), mff);

        if (dstY1) {
            __m256i y1_32 = _mm256_add_epi32(
                _mm256_add_epi32(_mm256_mullo_epi32(r1, yr), _mm256_mullo_epi32(g1, yg)),
                _mm256_add_epi32(_mm256_mullo_epi32(b1, yb), c128));
            y1_32 = _mm256_add_epi32(_mm256_srai_epi32(y1_32, 8), c16);
            y1_32 = _mm256_max_epi32(c16, _mm256_min_epi32(c235, y1_32));

            __m256i y1_16 = _mm256_permute4x64_epi64(_mm256_packus_epi32(y1_32, zero), 0xD8);
            __m128i y1_8  = _mm_packus_epi16(_mm256_castsi256_si128(y1_16), _mm_setzero_si128());
            _mm_storel_epi64((__m128i *)(dstY1 + x), y1_8);
        }

        __m256i rsum = _mm256_add_epi32(r0, r1);
        __m256i gsum = _mm256_add_epi32(g0, g1);
        __m256i bsum = _mm256_add_epi32(b0, b1);

        __m128i r4 = _mm256_castsi256_si128(_mm256_permute4x64_epi64(_mm256_hadd_epi32(rsum, zero), 0xD8));
        __m128i g4 = _mm256_castsi256_si128(_mm256_permute4x64_epi64(_mm256_hadd_epi32(gsum, zero), 0xD8));
        __m128i b4 = _mm256_castsi256_si128(_mm256_permute4x64_epi64(_mm256_hadd_epi32(bsum, zero), 0xD8));

        r4 = _mm_srli_epi32(_mm_add_epi32(r4, c2_128), 2);
        g4 = _mm_srli_epi32(_mm_add_epi32(g4, c2_128), 2);
        b4 = _mm_srli_epi32(_mm_add_epi32(b4, c2_128), 2);

        __m128i cb = _mm_add_epi32(
            _mm_add_epi32(_mm_mullo_epi32(r4, ur128), _mm_mullo_epi32(g4, ug128)),
            _mm_add_epi32(_mm_mullo_epi32(b4, ub128), c128_128));
        cb = _mm_add_epi32(_mm_srai_epi32(cb, 8), c128_128);
        cb = _mm_max_epi32(c16_128, _mm_min_epi32(c240_128, cb));

        __m128i cr = _mm_add_epi32(
            _mm_add_epi32(_mm_mullo_epi32(r4, vr128), _mm_mullo_epi32(g4, vg128)),
            _mm_add_epi32(_mm_mullo_epi32(b4, vb128), c128_128));
        cr = _mm_add_epi32(_mm_srai_epi32(cr, 8), c128_128);
        cr = _mm_max_epi32(c16_128, _mm_min_epi32(c240_128, cr));

        __m128i uv32 = _mm_or_si128(cb, _mm_slli_epi32(cr, 8));
        __m128i uv16 = _mm_packus_epi32(uv32, _mm_setzero_si128());
        _mm_storel_epi64((__m128i *)(dstUV + x), uv16);
    }

    for (; x < w; x += 2) {
        size_t x1 = (x + 1 < w) ? (x + 1) : x;
        int b00 = src0[x * 4 + 0],  g00 = src0[x * 4 + 1],  r00 = src0[x * 4 + 2];
        int b01 = src0[x1 * 4 + 0], g01 = src0[x1 * 4 + 1], r01 = src0[x1 * 4 + 2];
        int b10 = src1[x * 4 + 0],  g10 = src1[x * 4 + 1],  r10 = src1[x * 4 + 2];
        int b11 = src1[x1 * 4 + 0], g11 = src1[x1 * 4 + 1], r11 = src1[x1 * 4 + 2];

        int y00 = ((47 * r00 + 157 * g00 + 16 * b00 + 128) >> 8) + 16;
        int y01 = ((47 * r01 + 157 * g01 + 16 * b01 + 128) >> 8) + 16;
        dstY0[x] = (uint8_t)(y00 < 16 ? 16 : (y00 > 235 ? 235 : y00));
        if (x + 1 < w) dstY0[x + 1] = (uint8_t)(y01 < 16 ? 16 : (y01 > 235 ? 235 : y01));

        if (dstY1) {
            int y10 = ((47 * r10 + 157 * g10 + 16 * b10 + 128) >> 8) + 16;
            int y11 = ((47 * r11 + 157 * g11 + 16 * b11 + 128) >> 8) + 16;
            dstY1[x] = (uint8_t)(y10 < 16 ? 16 : (y10 > 235 ? 235 : y10));
            if (x + 1 < w) dstY1[x + 1] = (uint8_t)(y11 < 16 ? 16 : (y11 > 235 ? 235 : y11));
        }

        int ra = (r00 + r01 + r10 + r11 + 2) >> 2;
        int ga = (g00 + g01 + g10 + g11 + 2) >> 2;
        int ba = (b00 + b01 + b10 + b11 + 2) >> 2;
        int cb = ((-26 * ra - 86 * ga + 112 * ba + 128) >> 8) + 128;
        int cr = ((112 * ra - 102 * ga - 10 * ba + 128) >> 8) + 128;
        dstUV[x]     = (uint8_t)(cb < 16 ? 16 : (cb > 240 ? 240 : cb));
        dstUV[x + 1] = (uint8_t)(cr < 16 ? 16 : (cr > 240 ? 240 : cr));
    }
}

#define CPU420_SLOTS 12
typedef struct {
    CVPixelBufferRef pbs[CPU420_SLOTS];
    IOSurfaceRef surfs[CPU420_SLOTS];
    size_t w;
    size_t h;
    uint32_t idx;
} Cpu420Pool;

static Cpu420Pool *create_cpu420_pool(size_t w, size_t h) {
    Cpu420Pool *pool = (Cpu420Pool *)calloc(1, sizeof(Cpu420Pool));
    if (!pool) return NULL;
    pool->w = w;
    pool->h = h;
    NSDictionary *pbOpts = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferExtendedPixelsRightKey: @(12),
        (id)kCVPixelBufferExtendedPixelsBottomKey: @(12),
    };
    for (int i = 0; i < CPU420_SLOTS; i++) {
        CVPixelBufferRef pb = NULL;
        CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                          kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                          (__bridge CFDictionaryRef)pbOpts, &pb);
        if (cr != kCVReturnSuccess || !pb) {
            for (int j = 0; j < i; j++) CFRelease(pool->pbs[j]);
            free(pool);
            return NULL;
        }
        IOSurfaceRef s = CVPixelBufferGetIOSurface(pb);
        if (!s) {
            CFRelease(pb);
            for (int j = 0; j < i; j++) CFRelease(pool->pbs[j]);
            free(pool);
            return NULL;
        }
        IOSurfaceSetValue(s, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        IOSurfaceSetValue(s, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2);
        IOSurfaceSetValue(s, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2);
        IOSurfaceLock(s, 0, NULL);
        void *p0 = IOSurfaceGetBaseAddressOfPlane(s, 0);
        void *p1 = IOSurfaceGetBaseAddressOfPlane(s, 1);
        size_t bpr0 = IOSurfaceGetBytesPerRowOfPlane(s, 0);
        size_t bpr1 = IOSurfaceGetBytesPerRowOfPlane(s, 1);
        size_t h0 = IOSurfaceGetHeightOfPlane(s, 0);
        size_t h1 = IOSurfaceGetHeightOfPlane(s, 1);
        if (p0) memset(p0, 16, bpr0 * h0);
        if (p1) memset(p1, 0x80, bpr1 * h1);
        IOSurfaceUnlock(s, 0, NULL);
        pool->pbs[i] = pb;
        pool->surfs[i] = s;
    }
    return pool;
}

static void xe_wait_surface_ready(IOSurfaceRef surf) {
    if (!surf) return;
    static io_connect_t g_xe_conn = IO_OBJECT_NULL;
    static int g_xe_wait_unsupported = 0;
    static uint32_t g_xe_wait_sel = 5;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
        if (svc) {
            io_connect_t conn = IO_OBJECT_NULL;
            if (IOServiceOpen(svc, mach_task_self(), 0x58474452u /* 'XGDR' */, &conn) == KERN_SUCCESS) {
                g_xe_conn = conn;
            }
            IOObjectRelease(svc);
        }
    });
    if (g_xe_conn != IO_OBJECT_NULL && !g_xe_wait_unsupported) {
        uint64_t sid = (uint64_t)IOSurfaceGetID(surf);
        kern_return_t kr = IOConnectCallScalarMethod(g_xe_conn, g_xe_wait_sel, &sid, 1, NULL, NULL);
        if (kr == kIOReturnUnsupported && g_xe_wait_sel == 5) {
            g_xe_wait_sel = 2;
            kr = IOConnectCallScalarMethod(g_xe_conn, g_xe_wait_sel, &sid, 1, NULL, NULL);
        }
        if (kr == kIOReturnUnsupported) g_xe_wait_unsupported = 1;
    }
}

static void convert_bgra_to_420v(IOSurfaceRef src, IOSurfaceRef dst,
                                 double *outLockMs, double *outCscMs) {
    double tl0 = CFAbsoluteTimeGetCurrent();
    xe_wait_surface_ready(src);
    IOSurfaceLock(src, kIOSurfaceLockReadOnly, NULL);
    double lockMs = (CFAbsoluteTimeGetCurrent() - tl0) * 1000.0;
    IOSurfaceLock(dst, 0, NULL);
    const uint8_t *srcBase = (const uint8_t *)IOSurfaceGetBaseAddress(src);
    size_t srcBPR = IOSurfaceGetBytesPerRow(src);
    size_t sw = IOSurfaceGetWidth(src);
    size_t sh = IOSurfaceGetHeight(src);
    uint8_t *dstYBase = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(dst, 0);
    uint8_t *dstUVBase = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(dst, 1);
    size_t dstYBPR = IOSurfaceGetBytesPerRowOfPlane(dst, 0);
    size_t dstUVBPR = IOSurfaceGetBytesPerRowOfPlane(dst, 1);
    size_t dw = IOSurfaceGetWidthOfPlane(dst, 0);
    size_t dh = IOSurfaceGetHeightOfPlane(dst, 0);
    size_t copyW = sw < dw ? sw : dw;
    size_t copyH = sh < dh ? sh : dh;
    size_t pairs = (copyH + 1) / 2;
    double tc0 = CFAbsoluteTimeGetCurrent();
    if (srcBase && dstYBase && dstUVBase && copyW > 0 && pairs > 0) {
        const size_t bands = 16;
        dispatch_queue_t dq = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
        dispatch_apply(bands, dq, ^(size_t band) {
            size_t p0 = (pairs * band) / bands;
            size_t p1 = (pairs * (band + 1)) / bands;
            for (size_t p = p0; p < p1; p++) {
                size_t y0 = p * 2;
                size_t y1 = (y0 + 1 < copyH) ? (y0 + 1) : y0;
                bgra_2rows_to_420v_avx2(srcBase + y0 * srcBPR,
                                        srcBase + y1 * srcBPR,
                                        dstYBase + y0 * dstYBPR,
                                        (y0 + 1 < copyH) ? (dstYBase + (y0 + 1) * dstYBPR) : NULL,
                                        dstUVBase + p * dstUVBPR,
                                        copyW);
            }
        });
    }
    double cscMs = (CFAbsoluteTimeGetCurrent() - tc0) * 1000.0;
    IOSurfaceUnlock(dst, 0, NULL);
    IOSurfaceUnlock(src, kIOSurfaceLockReadOnly, NULL);
    if (outLockMs) *outLockMs = lockMs;
    if (outCscMs) *outCscMs = cscMs;
}

static CGDisplayStreamRef hook_CGDS_DQ(CGDirectDisplayID disp, size_t w, size_t h,
                                       int32_t fmt, CFDictionaryRef props,
                                       dispatch_queue_t q,
                                       CGDisplayStreamFrameAvailableHandler handler) {
    NSMutableDictionary *mp = props
        ? [(__bridge NSDictionary *)props mutableCopy]
        : [NSMutableDictionary dictionary];
    [mp removeObjectForKey:@"kCGDisplayStreamUseVideoToolbox"];
    [mp removeObjectForKey:@"CGDisplayStreamBackgroundColor"];

    CFStringRef *qdSym = (CFStringRef *)dlsym(RTLD_DEFAULT, "kCGDisplayStreamQueueDepth");
    CFStringRef *mftSym = (CFStringRef *)dlsym(RTLD_DEFAULT, "kCGDisplayStreamMinimumFrameTime");
    NSString *qdKey = (qdSym && *qdSym) ? (__bridge NSString *)(*qdSym) : @"kCGDisplayStreamQueueDepth";
    NSString *mftKey = (mftSym && *mftSym) ? (__bridge NSString *)(*mftSym) : @"kCGDisplayStreamMinimumFrameTime";

    int inQD = [mp[qdKey] isKindOfClass:[NSNumber class]] ? [mp[qdKey] intValue] : -1;
    if (inQD < 0 && [mp[@"kCGDisplayStreamQueueDepth"] isKindOfClass:[NSNumber class]]) {
        inQD = [mp[@"kCGDisplayStreamQueueDepth"] intValue];
    }
    double inMFT = [mp[mftKey] isKindOfClass:[NSNumber class]] ? [mp[mftKey] doubleValue] : -1.0;

    BOOL use_cpu420 = g_use_avx2_csc && (w >= 800 && h >= 600);
    if (use_cpu420) {
        fmt = 0x42475241; /* BGRA: bypass WindowServer Metal YUV CSC stall */
        [mp removeObjectForKey:@"kCGDisplayStreamIOSurfaceProperties"];
        [mp removeObjectForKey:@"kCGDisplayStreamColorSpace"];
        if (inQD < 6) {
            mp[qdKey] = @(6);
        }
    }

    Cpu420Pool *cpuPool = use_cpu420 ? create_cpu420_pool(w, h) : NULL;
    __block double rate_t0 = CFAbsoluteTimeGetCurrent();
    __block double last_st0_t = 0.0, gap_sum = 0.0, gap_max = 0.0;
    __block int rate_st0 = 0, rate_st1 = 0, gap_cnt = 0;
    __block double lock_sum = 0.0, csc_sum = 0.0, csc_max = 0.0, h_sum = 0.0;

    CGDisplayStreamFrameAvailableHandler wh = handler ? ^(CGDisplayStreamFrameStatus status,
                                                         uint64_t t,
                                                         IOSurfaceRef surf,
                                                         CGDisplayStreamUpdateRef upd) {
        double cb_enter = CFAbsoluteTimeGetCurrent();
        IOSurfaceRef passSurf = surf;
        double lock_ms = 0.0, csc_ms = 0.0;
        if (cpuPool && status == 0 && surf != NULL) {
            IOSurfaceRef chosen = NULL;
            for (int k = 0; k < CPU420_SLOTS; k++) {
                uint32_t sidx = (cpuPool->idx + (uint32_t)k) % CPU420_SLOTS;
                if (!IOSurfaceIsInUse(cpuPool->surfs[sidx])) {
                    chosen = cpuPool->surfs[sidx];
                    cpuPool->idx = (sidx + 1) % CPU420_SLOTS;
                    break;
                }
            }
            if (!chosen) {
                chosen = cpuPool->surfs[cpuPool->idx];
                cpuPool->idx = (cpuPool->idx + 1) % CPU420_SLOTS;
            }
            convert_bgra_to_420v(surf, chosen, &lock_ms, &csc_ms);
            passSurf = chosen;
        }
        double h0 = CFAbsoluteTimeGetCurrent();
        handler(status, t, passSurf, upd);
        double now = CFAbsoluteTimeGetCurrent();
        double h_ms = (now - h0) * 1000.0;
        if (status == 0) {
            rate_st0++;
            lock_sum += lock_ms;
            csc_sum += csc_ms;
            if (csc_ms > csc_max) csc_max = csc_ms;
            h_sum += h_ms;
            if (last_st0_t > 0.0) {
                double gms = (cb_enter - last_st0_t) * 1000.0;
                gap_sum += gms;
                gap_cnt++;
                if (gms > gap_max) gap_max = gms;
            }
            last_st0_t = cb_enter;
        } else {
            rate_st1++;
        }
        double dt = now - rate_t0;
        double period = g_debug ? 1.0 : 5.0;
        if (dt >= period) {
            if (rate_st0 > 0 || (g_debug && rate_st1 > 0)) {
                os_log(OS_LOG_DEFAULT,
                       "SidecarFix-Xe: CGDS_RATE st0=%d st1=%d dt=%.2f lock_avg=%.2fms csc_avg=%.2fms csc_max=%.2fms h_avg=%.2fms gap_avg=%.1fms gap_max=%.1fms tier=%{public}s",
                       rate_st0, rate_st1, dt,
                       rate_st0 > 0 ? (lock_sum / rate_st0) : 0.0,
                       rate_st0 > 0 ? (csc_sum / rate_st0) : 0.0,
                       csc_max,
                       rate_st0 > 0 ? (h_sum / rate_st0) : 0.0,
                       gap_cnt > 0 ? (gap_sum / gap_cnt) : 0.0,
                       gap_max, tier_name(g_tier));
            }
            rate_t0 = now;
            rate_st0 = 0; rate_st1 = 0; gap_cnt = 0;
            lock_sum = 0.0; csc_sum = 0.0; csc_max = 0.0; h_sum = 0.0;
            gap_sum = 0.0; gap_max = 0.0;
        }
    } : nil;

    CGDisplayStreamRef ds = g_orig_cgds(disp, w, h, fmt, (__bridge CFDictionaryRef)mp, q, wh);
    os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: CGDisplayStream disp=%u %zux%zu fmt=0x%x cpu420=%d qd=%d->%d mft=%.4f tier=%{public}s -> %p",
           disp, w, h, (unsigned)fmt, (int)(cpuPool != NULL), inQD,
           [mp[qdKey] isKindOfClass:[NSNumber class]] ? [mp[qdKey] intValue] : -1,
           inMFT, tier_name(g_tier), ds);
    return ds;
}

/* ---------------- AVConference negotiation (1-tile, 60 fps, H.264 / HEVC) ---------------- */

static BOOL yes_imp(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}
static BOOL yes_mode_imp(id self, SEL _cmd, NSInteger mode) {
    (void)self; (void)_cmd; (void)mode;
    return YES;
}

static BOOL no_imp(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}
static BOOL no_mode_imp(id self, SEL _cmd, NSInteger mode) {
    (void)self; (void)_cmd; (void)mode;
    return NO;
}
static uint32_t one_u32(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 1;
}
static uint32_t one_u32_1(id self, SEL _cmd, NSInteger a1) {
    (void)self; (void)_cmd; (void)a1;
    return 1;
}
static uint32_t one_u32_2(id self, SEL _cmd, NSInteger a1, NSInteger a2) {
    (void)self; (void)_cmd; (void)a1; (void)a2;
    return 1;
}

static IMP g_orig_fls_base = NULL;
static IMP g_orig_isp_mac  = NULL;
static IMP g_orig_sr_mac   = NULL;

static NSString *sanitize_h264_fls(NSString *fls) {
    if (![fls isKindOfClass:[NSString class]]) return fls;
    /* Strip LTR; so AVConference does not expect ftvc-private RequireAcknowledgementToken LTR acks */
    NSString *s = [fls stringByReplacingOccurrencesOfString:@"LTR;" withString:@""];
    if (g_tier == XE_TIER_APPLE_VT) {
        s = [s stringByReplacingOccurrencesOfString:@"CABAC;" withString:@""];
    }
    return s;
}

static NSDictionary *hook_fls_base(id self, SEL _cmd) {
    NSDictionary *d = ((NSDictionary *(*)(id, SEL))g_orig_fls_base)(self, _cmd);
    if (!d) return d;
    NSMutableDictionary *m = [d mutableCopy];
    [m removeObjectForKey:@100];
    [m removeObjectForKey:@"100"];
    for (id k in [m allKeys]) {
        id v = m[k];
        if ([v isKindOfClass:[NSString class]]) {
            m[k] = sanitize_h264_fls((NSString *)v);
        }
    }
    return m;
}

static void strip_hevc_payload_rules(id obj) {
    if (!obj) return;
    @try {
        NSMutableArray *arr = [obj valueForKey:@"_supportedPayloads"];
        if ([arr isKindOfClass:[NSMutableArray class]]) {
            [arr removeObject:@100];
        }
        NSMutableDictionary *rules = [obj valueForKey:@"_rules"];
        if ([rules isKindOfClass:[NSMutableDictionary class]]) {
            for (NSString *k in [rules allKeys]) {
                if ([k isKindOfClass:[NSString class]] && [k containsString:@"100"]) {
                    [rules removeObjectForKey:k];
                }
            }
        }
    } @catch (__unused NSException *ex) {}
}

static void hook_isp_mac(id self, SEL _cmd) {
    ((void (*)(id, SEL))g_orig_isp_mac)(self, _cmd);
    strip_hevc_payload_rules(self);
}

static BOOL hook_sr_mac(id self, SEL _cmd) {
    BOOL ok = ((BOOL (*)(id, SEL))g_orig_sr_mac)(self, _cmd);
    strip_hevc_payload_rules(self);
    return ok;
}

static BOOL nvmtl_dgpu_wants(const char *procName) {
    const char *forceXe = getenv("SIDECARFIX_FORCE_XE");
    if (forceXe && strcmp(forceXe, "1") == 0) return NO;
    const char *gpu = getenv("NVMTL_GPU");
    if (gpu && *gpu) {
        if (!strcasecmp(gpu, "intel") || !strcasecmp(gpu, "xe") ||
            !strcasecmp(gpu, "8086") || !strcasecmp(gpu, "igpu")) {
            return NO;
        }
        if (!strcasecmp(gpu, "nvidia") || !strcasecmp(gpu, "nv") ||
            !strcasecmp(gpu, "10de") || !strcasecmp(gpu, "dgpu")) {
            return YES;
        }
    }
    FILE *f = fopen("/Library/GPUBundles/nvmtl-dgpu.txt", "r");
    if (!f) return NO;
    char line[256];
    BOOL match = NO;
    while (fgets(line, sizeof line, f)) {
        char *nl = strpbrk(line, "\r\n");
        if (nl) *nl = 0;
        char *s = line;
        while (*s == ' ' || *s == '\t') s++;
        if (!*s || *s == '#') continue;
        size_t len = strlen(s);
        while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t')) s[--len] = 0;
        if (!strcmp(s, "*") || (procName && !strcmp(s, procName))) {
            match = YES;
            break;
        }
    }
    fclose(f);
    return match;
}

__attribute__((constructor))
static void xe_shim_init(void) {
    const char *dis = getenv("SIDECARFIX_DISABLE");
    if (dis && strcmp(dis, "1") == 0) return;

    const char *pn = getprogname();
    if (!pn) return;
    if (strcmp(pn, "avconferenced") != 0 &&
        strcmp(pn, "SidecarDisplayAgent") != 0 &&
        strncmp(pn, "vcp", 3) != 0) {
        return;
    }

    if (nvmtl_dgpu_wants(pn)) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: yielding to NVMTL/SidecarFix-NV for %{public}s", pn);
        return;
    }

    /* Prevent SidecarFix-NV from double-hooking if NVMTLDriver also initializes in this process */
    setenv("SIDECARFIX_DISABLE", "1", 1);

    const char *mode = getenv("SIDECARFIX_MODE");
    g_use_avx2_csc = !(mode && strcmp(mode, "native420") == 0);
    const char *dbg = getenv("SIDECARFIX_DEBUG");
    g_debug = (dbg && strcmp(dbg, "1") == 0);
    const char *ki = getenv("SIDECARFIX_MAX_KEYINT");
    if (ki && ki[0]) {
        int v = atoi(ki);
        g_maxKeyInt = (v >= 0) ? v : 0;
    }
    const char *mb = getenv("SIDECARFIX_MAX_BITRATE");
    if (mb && mb[0]) {
        int v = atoi(mb);
        g_maxBitrateBps = (v >= 0) ? v : 22000000;
    }

    select_encoder_tier();

    void *p1 = dlsym(RTLD_DEFAULT, "VTCompressionSessionCreateWithOptions");
    const uint8_t exp1[20] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x41,0x55,0x41,0x54,0x53,0x48,0x81,0xec,0x78,0x01,0x00,0x00};
    g_orig_vtcscwo = make_inline_hook("VTCompressionSessionCreateWithOptions", p1, exp1, 20, hook_VTCSCWO, -1, 0);

    void *p2 = dlsym(RTLD_DEFAULT, "VTSessionSetProperty");
    const uint8_t exp2[15] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x53,0x50,0x48,0x85,0xff,0x74,0x39};
    g_orig_vtset = make_inline_hook("VTSessionSetProperty", p2, exp2, 15, hook_VTSetProp, 13, 2);

    void *p2b = dlsym(RTLD_DEFAULT, "VTSessionSetProperties");
    const uint8_t exp2b[14] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x41,0x54,0x53,0x48,0x85,0xff};
    g_orig_vtsetprops = make_inline_hook("VTSessionSetProperties", p2b, exp2b, 14, hook_VTSetProps, -1, 0);

    if ((g_tier == XE_TIER_X264 && g_x264_ready) || is_xe_tier()) {
        void *pEnc = dlsym(RTLD_DEFAULT, "VTCompressionSessionEncodeFrame");
        const uint8_t expEnc[17] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x41,0x55,0x41,0x54,0x53,0x48,0x83,0xec,0x48};
        g_orig_vtenc = make_inline_hook("VTCompressionSessionEncodeFrame", pEnc, expEnc, 17, hook_VTEncodeFrame, -1, 0);
    }

    if (g_tier == XE_TIER_X264 && g_x264_ready) {
        void *pComp = dlsym(RTLD_DEFAULT, "VTCompressionSessionCompleteFrames");
        const uint8_t expComp[17] = {0x55,0x48,0x89,0xe5,0x53,0x48,0x83,0xec,0x78,0x48,0xc7,0x45,0xf0,0x00,0x00,0x00,0x00};
        g_orig_vtcomp = make_inline_hook("VTCompressionSessionCompleteFrames", pComp, expComp, 17, hook_VTCompleteFrames, -1, 0);

        if (!g_orig_vtenc) {
            g_x264_ready = NO;
            g_tier = XE_TIER_APPLE_VT;
            os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: VTCompressionSessionEncodeFrame hook unavailable; falling back to Apple VT H.264");
        }
    }

    void *p3 = dlsym(RTLD_DEFAULT, "CGDisplayStreamCreateWithDispatchQueue");
    const uint8_t exp3[13] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x53,0x48,0x83,0xec,0x38};
    g_orig_cgds = make_inline_hook("CGDisplayStreamCreateWithDispatchQueue", p3, exp3, 13, hook_CGDS_DQ, -1, 0);

    dlopen("/System/Library/PrivateFrameworks/AVConference.framework/AVConference", RTLD_LAZY | RTLD_GLOBAL);
    dlopen("/System/Library/PrivateFrameworks/VideoProcessing.framework/VideoProcessing", RTLD_LAZY | RTLD_GLOBAL);

    BOOL hevcEnabled = (g_tier == XE_TIER_XE_HEVC);
    patch_videoprocessing(hevcEnabled);

    /* Ensure SidecarDisplayAgent and avconferenced negotiate 1-tile 60fps (HEVC if Xe HEVC active, else H.264) */
    const char *clsNames[] = {"VCHardwareSettings", "VCHardwareSettingsMac", "VCModeSpecificHardwareSettings"};
    const char *boolSels[] = {
        "vcpSupportsHEVCEncoder", "supportVCPEncoderHEVC", "isHEVCEncodeSupported",
        "canDoHEVC", "supportHEVC", "supportsHEVCEncoding"
    };
    IMP hevcImp = (IMP)(hevcEnabled ? yes_imp : no_imp);
    IMP hevcModeImp = (IMP)(hevcEnabled ? yes_mode_imp : no_mode_imp);
    for (int ci = 0; ci < 3; ci++) {
        Class C = NSClassFromString(@(clsNames[ci]));
        if (!C) continue;
        for (int si = 0; si < 6; si++) {
            SEL s = sel_registerName(boolSels[si]);
            Method m = class_getInstanceMethod(C, s);
            if (m) method_setImplementation(m, hevcImp);
            Method cm = class_getClassMethod(C, s);
            if (cm) method_setImplementation(cm, hevcImp);
        }
        Method mm = class_getInstanceMethod(C, sel_registerName("isHEVCEncodeSupportedForHardwareSettingsMode:"));
        if (mm) method_setImplementation(mm, hevcModeImp);
    }

    Class cBase = NSClassFromString(@"VCHardwareSettings");
    if (cBase) {
        Method m1 = class_getClassMethod(cBase, @selector(tilesPerVideoFrameForHardwareSettingsMode:));
        if (m1) method_setImplementation(m1, (IMP)one_u32_1);
        Method m2 = class_getClassMethod(cBase, @selector(tilesPerVideoFrameForHardwareSettingsMode:hdrMode:));
        if (m2) method_setImplementation(m2, (IMP)one_u32_2);
    }
    Class cMode = NSClassFromString(@"VCModeSpecificHardwareSettings");
    if (cMode) {
        Method m3 = class_getInstanceMethod(cMode, @selector(tilesPerVideoFrame));
        if (m3) method_setImplementation(m3, (IMP)one_u32);
        Method m4 = class_getInstanceMethod(cMode, @selector(numTilesPerVideoFrameForHDRMode:));
        if (m4) method_setImplementation(m4, (IMP)one_u32_1);
    }
    Class cRule = NSClassFromString(@"VCVideoRuleCollectionsScreenSecondary");
    if (cRule) {
        Method m5 = class_getClassMethod(cRule, @selector(tilesPerFrame));
        if (m5) method_setImplementation(m5, (IMP)one_u32);
    }
    if (!hevcEnabled) {
        Class cRuleMac = NSClassFromString(@"VCVideoRuleCollectionsScreenSecondaryMac");
        if (cRuleMac) {
            Method mi = class_getInstanceMethod(cRuleMac, sel_registerName("initSupportedPayloads"));
            if (mi) g_orig_isp_mac = method_setImplementation(mi, (IMP)hook_isp_mac);
            Method ms = class_getInstanceMethod(cRuleMac, sel_registerName("setupRules"));
            if (ms) g_orig_sr_mac = method_setImplementation(ms, (IMP)hook_sr_mac);
        }
    }
    Class cNeg = NSClassFromString(@"AVCMediaStreamNegotiatorSettings");
    if (cNeg) {
        Method m6 = class_getInstanceMethod(cNeg, @selector(tilesPerFrame));
        if (m6) method_setImplementation(m6, (IMP)one_u32);
        Method ml = class_getInstanceMethod(cNeg, sel_registerName("ltrpEnabled"));
        if (ml) method_setImplementation(ml, (IMP)no_imp);
        if (!hevcEnabled) {
            Method mf = class_getInstanceMethod(cNeg, sel_registerName("featureListString"));
            if (mf) g_orig_fls_base = method_setImplementation(mf, (IMP)hook_fls_base);
        }
    }
    Class cVcfg = NSClassFromString(@"AVCVideoStreamConfig");
    if (cVcfg) {
        Method ml2 = class_getInstanceMethod(cVcfg, sel_registerName("isLTRPEnabled"));
        if (ml2) method_setImplementation(ml2, (IMP)no_imp);
    }

    os_log(OS_LOG_DEFAULT, "SidecarFix-Xe: ready in %{public}s (tier=%{public}s avx2_420v=%d 1-tile debug=%d)",
           pn, tier_name(g_tier), (int)g_use_avx2_csc, (int)g_debug);
}
