// 울림 — 큰 공간 리버브
//
// 구조:  입력 → 프리딜레이 → 로우컷 → 올패스 디퓨저 4단(채널별)
//        → 8라인 FDN(하다마드 피드백, 라인별 고음 감쇠, 느린 모듈레이션)
//        → 원음과 섞어서 리미터 → 출력
//
// 오디오 스레드에서는 메모리 할당/락/시스템 콜을 하지 않는다.

#include "reverb.h"

#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(__SSE__)
#include <xmmintrin.h>
#endif

#define NLINES 8
#define LINE_SIZE 65536
#define LINE_MASK (LINE_SIZE - 1)
#define PRE_SIZE 65536
#define PRE_MASK (PRE_SIZE - 1)
#define NAP 4
#define CHUNK 256

// size = 1.0 일 때의 FDN 딜레이 길이(ms). 서로 배수 관계가 없도록 고른 값.
static const float kLineMs[NLINES] = {31.7f, 37.1f, 41.9f, 47.3f, 53.9f, 61.3f, 71.9f, 83.3f};
// 입력 디퓨저(올패스) 길이(ms)와 계수.
static const float kApMs[2][NAP] = {{4.77f, 3.59f, 12.73f, 9.31f}, {5.03f, 3.37f, 13.11f, 9.67f}};
static const float kApGain[NAP] = {0.70f, 0.70f, 0.62f, 0.62f};
// 라인별 모듈레이션 속도(Hz). 0 이면 모듈레이션 없음.
static const float kLfoHz[NLINES] = {0.0f, 0.37f, 0.0f, 0.53f, 0.23f, 0.0f, 0.71f, 0.0f};
static const float kLfoDepthMs = 0.30f;

// 잔향 레벨 보정: 잔향 시간이 길수록 에너지가 쌓이므로 조금 눌러 준다.
static const float kWetGain = 0.45f;
static const float kWetDecayExp = -0.25f;

typedef struct {
    float *buf;
    int len;
    int pos;
} Allpass;

struct Reverb {
    double sr;

    // UI 스레드가 쓰는 목표값
    _Atomic float pMix, pDecay, pSize, pDampHz, pPredelayMs;

    // 미터
    _Atomic float inPeak, outPeak;
    _Atomic unsigned long long frames;

    // 프리딜레이
    float *pre[2];
    int prePos;
    float preLen;

    // 로우컷(잔향 입력)
    float hpState[2];
    float hpA;

    Allpass ap[2][NAP];

    // FDN
    float *line[NLINES];
    int linePos;
    float lineLen[NLINES];
    float lp[NLINES];
    float lfoX[NLINES], lfoY[NLINES], lfoEps[NLINES];
    float lfoDepth;

    // 스무딩되는 게인
    float dry, wet;
    float lenK;

    // 리미터
    float limEnv, limRel;

    float tmpL[CHUNK], tmpR[CHUNK];
};

static inline float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

Reverb *reverb_create(double sampleRate) {
    Reverb *rv = (Reverb *)calloc(1, sizeof(Reverb));
    if (!rv) return NULL;
    if (sampleRate < 8000.0) sampleRate = 48000.0;
    rv->sr = sampleRate;
    float sr = (float)sampleRate;

    for (int c = 0; c < 2; c++) {
        rv->pre[c] = (float *)calloc(PRE_SIZE, sizeof(float));
        for (int a = 0; a < NAP; a++) {
            int len = (int)lrintf(kApMs[c][a] * 0.001f * sr);
            if (len < 1) len = 1;
            rv->ap[c][a].len = len;
            rv->ap[c][a].buf = (float *)calloc((size_t)len, sizeof(float));
        }
    }
    for (int i = 0; i < NLINES; i++) {
        rv->line[i] = (float *)calloc(LINE_SIZE, sizeof(float));
        rv->lineLen[i] = kLineMs[i] * 0.001f * sr;
        rv->lfoX[i] = 1.0f;
        rv->lfoY[i] = 0.0f;
        rv->lfoEps[i] = 2.0f * (float)M_PI * kLfoHz[i] / sr;
    }
    rv->lfoDepth = kLfoDepthMs * 0.001f * sr;
    rv->hpA = 1.0f - expf(-2.0f * (float)M_PI * 90.0f / sr);
    rv->lenK = 1.0f - expf(-1.0f / (0.20f * sr));
    rv->limRel = 1.0f - expf(-1.0f / (0.12f * sr));

    atomic_store(&rv->pMix, 0.35f);
    atomic_store(&rv->pDecay, 2.5f);
    atomic_store(&rv->pSize, 1.0f);
    atomic_store(&rv->pDampHz, 7000.0f);
    atomic_store(&rv->pPredelayMs, 20.0f);
    rv->preLen = 20.0f * 0.001f * sr;
    rv->dry = 1.0f;
    rv->wet = 0.0f;
    return rv;
}

void reverb_destroy(Reverb *rv) {
    if (!rv) return;
    for (int c = 0; c < 2; c++) {
        free(rv->pre[c]);
        for (int a = 0; a < NAP; a++) free(rv->ap[c][a].buf);
    }
    for (int i = 0; i < NLINES; i++) free(rv->line[i]);
    free(rv);
}

void reverb_set_params(Reverb *rv, float mix, float decaySec, float size, float dampingHz,
                       float predelayMs) {
    if (!rv) return;
    atomic_store_explicit(&rv->pMix, clampf(mix, 0.0f, 1.0f), memory_order_relaxed);
    atomic_store_explicit(&rv->pDecay, clampf(decaySec, 0.2f, 20.0f), memory_order_relaxed);
    atomic_store_explicit(&rv->pSize, clampf(size, 0.4f, 2.0f), memory_order_relaxed);
    atomic_store_explicit(&rv->pDampHz, clampf(dampingHz, 500.0f, 20000.0f), memory_order_relaxed);
    atomic_store_explicit(&rv->pPredelayMs, clampf(predelayMs, 0.0f, 250.0f), memory_order_relaxed);
}

float reverb_take_input_peak(Reverb *rv) {
    return rv ? atomic_exchange_explicit(&rv->inPeak, 0.0f, memory_order_relaxed) : 0.0f;
}

float reverb_take_output_peak(Reverb *rv) {
    return rv ? atomic_exchange_explicit(&rv->outPeak, 0.0f, memory_order_relaxed) : 0.0f;
}

unsigned long long reverb_frames_processed(Reverb *rv) {
    return rv ? atomic_load_explicit(&rv->frames, memory_order_relaxed) : 0;
}

static inline void hadamard8(float *v) {
    // 빠른 월시-하다마드 변환 (정규화 포함)
    for (int h = 1; h < 8; h <<= 1) {
        for (int i = 0; i < 8; i += h << 1) {
            for (int j = i; j < i + h; j++) {
                float a = v[j], b = v[j + h];
                v[j] = a + b;
                v[j + h] = a - b;
            }
        }
    }
    const float s = 0.35355339059f; // 1/sqrt(8)
    for (int i = 0; i < 8; i++) v[i] *= s;
}

// n <= CHUNK 프레임을 처리해서 rv->tmpL / tmpR 에 쓴다.
static void process_chunk(Reverb *rv, const float *inL, int strideL, const float *inR, int strideR,
                          int n) {
    const float sr = (float)rv->sr;

    // --- 블록 단위 파라미터 ---
    const float mix = atomic_load_explicit(&rv->pMix, memory_order_relaxed);
    const float decay = atomic_load_explicit(&rv->pDecay, memory_order_relaxed);
    const float size = atomic_load_explicit(&rv->pSize, memory_order_relaxed);
    const float dampHz = atomic_load_explicit(&rv->pDampHz, memory_order_relaxed);
    const float preMs = atomic_load_explicit(&rv->pPredelayMs, memory_order_relaxed);

    const float dryT = cosf(mix * (float)M_PI_2);
    const float wetT = sinf(mix * (float)M_PI_2) * kWetGain * powf(decay, kWetDecayExp);
    const float dryStep = (dryT - rv->dry) / (float)n;
    const float wetStep = (wetT - rv->wet) / (float)n;

    float lenT[NLINES], g[NLINES];
    for (int i = 0; i < NLINES; i++) {
        lenT[i] = clampf(roundf(kLineMs[i] * 0.001f * sr * size), 64.0f, (float)(LINE_SIZE - 512));
        g[i] = powf(10.0f, -3.0f * rv->lineLen[i] / (decay * sr));
    }
    const float dampA = 1.0f - expf(-2.0f * (float)M_PI * fminf(dampHz, 0.45f * sr) / sr);
    const float preT = clampf(preMs * 0.001f * sr, 0.0f, (float)(PRE_SIZE - 8));
    const float lenK = rv->lenK;
    const float hpA = rv->hpA;
    const float lfoDepth = rv->lfoDepth;
    const float limThr = 0.97f;

    float dry = rv->dry, wet = rv->wet;
    float preLen = rv->preLen;
    int prePos = rv->prePos;
    int wp = rv->linePos;
    float env = rv->limEnv;
    float inPk = 0.0f, outPk = 0.0f;

    for (int k = 0; k < n; k++) {
        const float xl = inL[k * strideL];
        const float xr = inR[k * strideR];
        const float ax = fmaxf(fabsf(xl), fabsf(xr));
        if (ax > inPk) inPk = ax;

        // 프리딜레이
        rv->pre[0][prePos] = xl;
        rv->pre[1][prePos] = xr;
        preLen += lenK * (preT - preLen);
        const int pi = (int)preLen;
        const float pf = preLen - (float)pi;
        const int p0 = (prePos - pi) & PRE_MASK;
        const int p1 = (p0 - 1) & PRE_MASK;
        float d[2];
        d[0] = rv->pre[0][p0] + pf * (rv->pre[0][p1] - rv->pre[0][p0]);
        d[1] = rv->pre[1][p0] + pf * (rv->pre[1][p1] - rv->pre[1][p0]);
        prePos = (prePos + 1) & PRE_MASK;

        // 로우컷 + 디퓨저
        for (int c = 0; c < 2; c++) {
            rv->hpState[c] += hpA * (d[c] - rv->hpState[c]);
            float x = d[c] - rv->hpState[c];
            for (int a = 0; a < NAP; a++) {
                Allpass *ap = &rv->ap[c][a];
                const float z = ap->buf[ap->pos];
                const float y = z - kApGain[a] * x;
                ap->buf[ap->pos] = x + kApGain[a] * y;
                if (++ap->pos >= ap->len) ap->pos = 0;
                x = y;
            }
            d[c] = x;
        }

        // FDN 읽기
        float o[NLINES];
        for (int i = 0; i < NLINES; i++) {
            float len = rv->lineLen[i];
            len += lenK * (lenT[i] - len);
            rv->lineLen[i] = len;
            if (rv->lfoEps[i] > 0.0f) {
                rv->lfoX[i] -= rv->lfoEps[i] * rv->lfoY[i];
                rv->lfoY[i] += rv->lfoEps[i] * rv->lfoX[i];
                len += lfoDepth * (1.0f + rv->lfoY[i]);
            }
            const int li = (int)len;
            const float lf = len - (float)li;
            const int r0 = (wp - li) & LINE_MASK;
            const int r1 = (r0 - 1) & LINE_MASK;
            const float *buf = rv->line[i];
            const float s = buf[r0] + lf * (buf[r1] - buf[r0]);
            rv->lp[i] += dampA * (s - rv->lp[i]);
            o[i] = rv->lp[i] * g[i];
        }

        const float wl = o[0] - o[2] + o[4] - o[6];
        const float wr = o[1] - o[3] + o[5] - o[7];

        // 피드백
        hadamard8(o);
        for (int i = 0; i < NLINES; i++) rv->line[i][wp] = o[i] + d[i & 1];
        wp = (wp + 1) & LINE_MASK;

        // 믹스 + 리미터
        dry += dryStep;
        wet += wetStep;
        float yl = dry * xl + wet * wl;
        float yr = dry * xr + wet * wr;
        const float pk = fmaxf(fabsf(yl), fabsf(yr));
        if (pk > env) env = pk;
        else env += rv->limRel * (pk - env);
        if (env > limThr) {
            const float lg = limThr / env;
            yl *= lg;
            yr *= lg;
        }
        const float ay = fmaxf(fabsf(yl), fabsf(yr));
        if (ay > outPk) outPk = ay;
        rv->tmpL[k] = yl;
        rv->tmpR[k] = yr;
    }

    rv->dry = dryT;
    rv->wet = wetT;
    rv->preLen = preLen;
    rv->prePos = prePos;
    rv->linePos = wp;
    rv->limEnv = env;

    if (inPk > atomic_load_explicit(&rv->inPeak, memory_order_relaxed))
        atomic_store_explicit(&rv->inPeak, inPk, memory_order_relaxed);
    if (outPk > atomic_load_explicit(&rv->outPeak, memory_order_relaxed))
        atomic_store_explicit(&rv->outPeak, outPk, memory_order_relaxed);
    atomic_fetch_add_explicit(&rv->frames, (unsigned long long)n, memory_order_relaxed);
}

void reverb_render(Reverb *rv, const AudioBufferList *input, AudioBufferList *output) {
    if (!output) return;

    // 출력은 항상 무음으로 시작
    for (UInt32 b = 0; b < output->mNumberBuffers; b++) {
        AudioBuffer *ob = &output->mBuffers[b];
        if (ob->mData && ob->mDataByteSize) memset(ob->mData, 0, ob->mDataByteSize);
    }
    if (!rv || !input) return;

    // 탭 스트림은 애그리게이트 장치의 입력 스트림 중 맨 뒤에 붙는다.
    const AudioBuffer *ib = NULL;
    for (int b = (int)input->mNumberBuffers - 1; b >= 0; b--) {
        const AudioBuffer *c = &input->mBuffers[b];
        if (c->mData && c->mNumberChannels > 0 && c->mDataByteSize > 0) {
            ib = c;
            break;
        }
    }
    if (!ib) return;
    const int inCh = (int)ib->mNumberChannels;
    int frames = (int)(ib->mDataByteSize / (sizeof(float) * (size_t)inCh));
    const float *inL = (const float *)ib->mData;
    const float *inR = inCh > 1 ? inL + 1 : inL;

    // 출력 장치의 앞 두 채널을 L/R 로 쓴다.
    float *dst[2] = {NULL, NULL};
    int dstStride[2] = {1, 1};
    int nd = 0;
    for (UInt32 b = 0; b < output->mNumberBuffers && nd < 2; b++) {
        AudioBuffer *ob = &output->mBuffers[b];
        if (!ob->mData || ob->mNumberChannels == 0) continue;
        const int ch = (int)ob->mNumberChannels;
        const int of = (int)(ob->mDataByteSize / (sizeof(float) * (size_t)ch));
        for (int c = 0; c < ch && nd < 2; c++) {
            dst[nd] = (float *)ob->mData + c;
            dstStride[nd] = ch;
            if (of < frames) frames = of;
            nd++;
        }
    }
    if (nd == 0 || frames <= 0) return;

    // 디노멀 방지
#if defined(__aarch64__)
    const uint64_t fpcr = __builtin_arm_rsr64("FPCR");
    __builtin_arm_wsr64("FPCR", fpcr | (1ULL << 24));
#elif defined(__SSE__)
    const unsigned int csr = _mm_getcsr();
    _mm_setcsr(csr | 0x8040);
#endif

    for (int off = 0; off < frames; off += CHUNK) {
        const int n = frames - off < CHUNK ? frames - off : CHUNK;
        process_chunk(rv, inL + (size_t)off * (size_t)inCh, inCh, inR + (size_t)off * (size_t)inCh,
                      inCh, n);
        if (nd == 2) {
            float *l = dst[0] + (size_t)off * (size_t)dstStride[0];
            float *r = dst[1] + (size_t)off * (size_t)dstStride[1];
            for (int k = 0; k < n; k++) {
                l[k * dstStride[0]] = rv->tmpL[k];
                r[k * dstStride[1]] = rv->tmpR[k];
            }
        } else {
            float *m = dst[0] + (size_t)off * (size_t)dstStride[0];
            for (int k = 0; k < n; k++) m[k * dstStride[0]] = 0.5f * (rv->tmpL[k] + rv->tmpR[k]);
        }
    }

#if defined(__aarch64__)
    __builtin_arm_wsr64("FPCR", fpcr);
#elif defined(__SSE__)
    _mm_setcsr(csr);
#endif
}
