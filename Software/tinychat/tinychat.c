// Bare-metal TinyChat-1776K (Llama, 1.78M params) for Anvil-Core on the Cmod A7.
// Weights (4-bit, per-row scales) and vocabulary text stream from the SPI flash
// through the flash window (FLASH_WINDOW); model.h (from
// CmodLLM/convert_tinychat.py) holds dimensions, flash offsets and the small
// tables kept in RAM. All integer, same scheme as Software/llm/llm.c:
//   Activations  Q16.16 int32
//   Matmuls      4-bit weights x int8 activations, int32 accumulate
//   RMSNorm      integer sqrt; RoPE from a Q16 table; exp via a 2^x table
// Chat: each line you type becomes "<start><A> text <end>\n<B>", the model
// answers until <end>. One turn per context (MAX_POS positions).
// Build options: TEMPERATURE (x100, 0 = greedy), SEED, VIZ (0/1).
// HOST: build natively for a PC check (stdio, weights.bin from a file).
#include <stdint.h>

#include "model.h"

#ifndef TEMPERATURE
#define TEMPERATURE 80
#endif
#ifndef SEED
#define SEED 42
#endif
#ifndef VIZ
#define VIZ 1
#endif
#define STEPS MAX_POS

#ifdef HOST
#include <stdio.h>
#include <stdlib.h>
static const uint8_t *flash;
static void put(unsigned char c) { putchar(c); }
static int get_char(void) { int c = getchar(); if (c == EOF) exit(0); return c; }
static uint32_t cycles_now(void) { return 0; }
#else
#include "platform.h"
#define FLASH_WINDOW 0x81000000u
static const uint8_t *const flash = (const uint8_t *)FLASH_WINDOW;
static void put(unsigned char c)
{
    while (UART_TX_BUSY & 1u) {
    }
    UART_TX_DATA = c;
}
static int get_char(void)
{
    while (!(UART_RX_READY & 1u)) {
    }
    return (int)(UART_RX_DATA & 0xFF);
}
static uint32_t cycles_now(void) { return read_csr(mcycle); }
#endif

// Flash accessors (word loads stream sequentially in the flash controller).
static inline uint32_t flash_word(uint32_t off) { return *(volatile const uint32_t *)(flash + off); }
static inline int32_t flash_i32(uint32_t off) { return (int32_t)flash_word(off); }
static inline uint8_t flash_byte(uint32_t off) { return *(volatile const uint8_t *)(flash + off); }

static void puts_raw(const char *s)
{
    while (*s) {
        if (*s == '\n') put('\r'); // terminals need CR before LF
        put((unsigned char)*s++);
    }
}
static void put_uint(uint32_t v)
{
    char b[11];
    int n = 0;
    do { b[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) put((unsigned char)b[--n]);
}

typedef int32_t fx; // Q16.16
#define ONE (1 << 16)

static inline fx fmul(fx a, fx b) { return (fx)(((int64_t)a * b) >> 16); }

// e^x for x <= 0 (Q16), via 2^(x log2 e).
static fx fexp(fx x)
{
    uint32_t t = (uint32_t)(((int64_t)(-x) * 94548) >> 16); // -x * log2(e), Q16
    uint32_t n = t >> 16;
    if (n > 16) return 0;
    return exp2_lut[(t >> 8) & 255] >> n;
}

static uint32_t isqrt64(uint64_t v)
{
    uint64_t r = 0, bit = (uint64_t)1 << 62;
    while (bit > v) bit >>= 2;
    while (bit) {
        if (v >= r + bit) { v -= r + bit; r = (r >> 1) + bit; }
        else r >>= 1;
        bit >>= 2;
    }
    return (uint32_t)r;
}
static uint32_t isqrt32(uint32_t v)
{
    uint32_t r = 0, bit = 1u << 30;
    while (bit > v) bit >>= 2;
    while (bit) {
        if (v >= r + bit) { v -= r + bit; r = (r >> 1) + bit; }
        else r >>= 1;
        bit >>= 2;
    }
    return r;
}

static fx x[DIM], xb[DIM], xb2[DIM], q[DIM];
static fx hb[HIDDEN], hb2[HIDDEN];
static fx att[STEPS];
static fx logits[VOCAB];
static fx key_cache[LAYERS][STEPS][KV_DIM];
static fx value_cache[LAYERS][STEPS][KV_DIM];
static int8_t xq[HIDDEN > DIM ? HIDDEN : DIM];

// ---------------------------------------------------------------- visualizer
// A 20 x 60 panel at the top of the terminal (ANSI 256-color), redrawn as the
// model computes; the chat scrolls below it (scroll region from row 22).
//   rows 2-17, cols 2-33   attention: 16 heads (1 row each) x last 32 positions
//   rows 2-17, cols 36-57  residual stream after each of the 3 layers (2-col gaps)
//                          (192 dims as 16 x 6 cells, 2 dims each,
//                          blue negative / red positive)
//   row 18                 marker under the layer being computed
//   row 19                 next-token probabilities over the vocabulary
#define VIZ_WIN 32
#define TEXT_ROW 22
#define VIZ_COLS 6                    // residual cells per row per layer
#define VIZ_POOL (DIM / (16 * VIZ_COLS)) // dims per cell

static uint16_t vatt[HEADS][VIZ_WIN];
static int cur_bg = -1, cur_fg = -1;

static void esc_num(const char *pre, uint32_t v, char post)
{
    puts_raw(pre);
    put_uint(v);
    put((unsigned char)post);
}
static void at(int row, int col)
{
    put(27); put('[');
    put_uint((uint32_t)row); put(';');
    put_uint((uint32_t)col); put('H');
}
static void bg(int c)
{
    if (c != cur_bg) { esc_num("\x1b[48;5;", (uint32_t)c, 'm'); cur_bg = c; }
}
static void fg(int c)
{
    if (c != cur_fg) { esc_num("\x1b[38;5;", (uint32_t)c, 'm'); cur_fg = c; }
}
static void reset_attr(void)
{
    puts_raw("\x1b[0m");
    cur_bg = cur_fg = -1;
}
static void viz_begin(void) { put(27); put('7'); }
static void viz_end(void) { reset_attr(); put(27); put('8'); }

static const uint8_t magma[15] = {16, 17, 54, 55, 91, 127, 163, 169, 205, 209, 215, 221, 227, 229, 231};
static const uint8_t cold[8] = {17, 18, 19, 20, 21, 27, 33, 39};
static const uint8_t hot[8] = {52, 88, 124, 160, 196, 202, 208, 214};

static void viz_frame(void)
{
    puts_raw("\x1b[2J\x1b[H");
    fg(60);
    at(1, 1);
    puts_raw("\xe2\x95\xad\xe2\x94\x80 ANVIL \xc2\xb7 TinyChat-1776K "); // columns 1-26
    for (int c = 27; c < 60; c++) puts_raw("\xe2\x94\x80");             // 27-59, corner at 60
    puts_raw("\xe2\x95\xae");
    for (int r = 2; r <= 19; r++) {
        at(r, 1); puts_raw("\xe2\x94\x82");
        at(r, 60); puts_raw("\xe2\x94\x82");
    }
    at(18, 1);
    puts_raw("\xe2\x94\x9c");
    for (int c = 2; c < 60; c++) puts_raw("\xe2\x94\x80");
    puts_raw("\xe2\x94\xa4");
    at(20, 1);
    puts_raw("\xe2\x95\xb0");
    for (int c = 2; c < 60; c++) puts_raw("\xe2\x94\x80");
    puts_raw("\xe2\x95\xaf");
    reset_attr();
    esc_num("\x1b[", TEXT_ROW, 'r');
    at(TEXT_ROW, 1);
}

static void viz_layer(int layer, int pos)
{
    viz_begin();
    for (int h = 0; h < HEADS && h < 16; h++) {
        at(2 + h, 2);
        for (int c = 0; c < VIZ_WIN; c++) {
            int t = pos - (VIZ_WIN - 1) + c;
            int lvl = t < 0 ? 0 : (int)(isqrt32(vatt[h][c]) * 14 / 257);
            bg(magma[lvl]);
            put(' ');
        }
    }
    fx m = 1;
    for (int j = 0; j < DIM; j++) { fx a = x[j] < 0 ? -x[j] : x[j]; if (a > m) m = a; }
    int col = 36 + layer * (VIZ_COLS + 2); // 36-41, 44-49, 52-57
    for (int r = 0; r < 16; r++) {
        at(2 + r, col);
        for (int c = 0; c < VIZ_COLS; c++) {
            fx v = 0; // the larger-magnitude dim of the pooled pair
            for (int k = 0; k < VIZ_POOL; k++) {
                fx d = x[(r * VIZ_COLS + c) * VIZ_POOL + k];
                if ((d < 0 ? -d : d) > (v < 0 ? -v : v)) v = d;
            }
            int lvl = (int)(((int64_t)(v < 0 ? -v : v) * 8) / (m + 1));
            bg(lvl == 0 ? 234 : v < 0 ? cold[lvl - 1] : hot[lvl - 1]);
            put(' ');
        }
    }
    reset_attr();
    for (int l = 0; l < LAYERS; l++) {
        at(18, 36 + l * (VIZ_COLS + 2));
        for (int c = 0; c < VIZ_COLS; c++) {
            if (l == layer) { fg(214); puts_raw("\xe2\x96\xb2"); }
            else { fg(60); puts_raw("\xe2\x94\x80"); }
        }
    }
    fg(60);
    at(1, 50);
    puts_raw(" t");
    put_uint((uint32_t)pos);
    puts_raw(" \xe2\x94\x80\xe2\x94\x80");
    viz_end();
}

static void viz_logits(const fx *e)
{
    static const char *bars[8] = {"\xe2\x96\x81", "\xe2\x96\x82", "\xe2\x96\x83", "\xe2\x96\x84",
                                  "\xe2\x96\x85", "\xe2\x96\x86", "\xe2\x96\x87", "\xe2\x96\x88"};
    viz_begin();
    at(19, 2);
    for (int c = 0; c < 58; c++) {
        fx mx = 0;
        for (int i = c * VOCAB / 58; i < (c + 1) * VOCAB / 58; i++) if (e[i] > mx) mx = e[i];
        int lvl = (int)(isqrt32((uint32_t)mx) * 9 / 257);
        if (lvl == 0) { reset_attr(); put(' '); }
        else { fg(magma[5 + lvl]); puts_raw(bars[lvl - 1]); }
    }
    viz_end();
}

// ---------------------------------------------------------------- math
static void rmsnorm(fx *o, const fx *in, const fx *weight)
{
    int64_t ss = 0;
    for (int j = 0; j < DIM; j++) ss += (int64_t)in[j] * in[j]; // Q32
    uint32_t rms = isqrt64((uint64_t)ss / DIM + RMS_EPS_Q32);  // Q16
    fx inv = (fx)(((uint64_t)1 << 32) / (rms ? rms : 1));
    for (int j = 0; j < DIM; j++) o[j] = fmul(fmul(in[j], inv), weight[j]);
}

// Signed 4-bit nibble k (0..7) of a packed word.
static inline int32_t nib(uint32_t w, int k) { return ((int32_t)(w << (28 - 4 * k))) >> 28; }

// o[rows] = W[rows][n] * in[n], W 4-bit in flash (rows of n/2 bytes) with
// per-row Q32 scales. Real out = acc * ws * max|in| (scale includes 1/127).
static void matmul(fx *o, const fx *in, uint32_t off_q, uint32_t off_s, int rows, int n)
{
    fx m = 0;
    for (int j = 0; j < n; j++) {
        fx a = in[j] < 0 ? -in[j] : in[j];
        if (a > m) m = a;
    }
    if (m == 0) {
        for (int i = 0; i < rows; i++) o[i] = 0;
        return;
    }
    int64_t inv = ((int64_t)127 << 32) / m;
    for (int j = 0; j < n; j++) xq[j] = (int8_t)((in[j] * inv + ((int64_t)1 << 31)) >> 32);
    for (int i = 0; i < rows; i++) {
        uint32_t row = off_q + (uint32_t)i * (uint32_t)(n / 2);
        int32_t acc = 0;
        for (int j = 0; j < n; j += 8) {
            uint32_t w = flash_word(row + (uint32_t)(j / 2));
            for (int k = 0; k < 8; k++) acc += nib(w, k) * xq[j + k];
        }
        int64_t t = ((int64_t)acc * flash_i32(off_s + 4u * (uint32_t)i)) >> 16;
        o[i] = (fx)((t * m) >> 16);
    }
}

static void softmax(fx *v, int n)
{
    fx mx = v[0];
    for (int i = 1; i < n; i++) if (v[i] > mx) mx = v[i];
    uint32_t sum = 0;
    for (int i = 0; i < n; i++) { v[i] = fexp(v[i] - mx); sum += (uint32_t)v[i]; }
    uint64_t inv = ((uint64_t)1 << 32) / sum;
    for (int i = 0; i < n; i++) v[i] = (fx)(((uint64_t)v[i] * inv) >> 16);
}

static void forward(int token, int pos)
{
    // Embedding row: 4-bit, row scale (Q32, includes 1/127) * 127 = unit.
    uint32_t row = OFF_EMB_Q + (uint32_t)token * (DIM / 2);
    int64_t es = (int64_t)flash_i32(OFF_EMB_S + 4u * (uint32_t)token) * 127;
    for (int j = 0; j < DIM; j += 8) {
        uint32_t w = flash_word(row + (uint32_t)(j / 2));
        for (int k = 0; k < 8; k++) x[j + k] = (fx)((nib(w, k) * es) >> 16);
    }

    for (int l = 0; l < LAYERS; l++) {
        rmsnorm(xb, x, rms_att + l * DIM);
        fx *k = key_cache[l][pos], *v = value_cache[l][pos];
        matmul(q, xb, off_wq_q[l], off_wq_s[l], DIM, DIM);
        matmul(k, xb, off_wk_q[l], off_wk_s[l], KV_DIM, DIM);
        matmul(v, xb, off_wv_q[l], off_wv_s[l], KV_DIM, DIM);

        const fx *c = rope_cos + pos * (HEAD / 2), *sn = rope_sin + pos * (HEAD / 2);
        for (int i = 0; i < DIM; i += 2) {
            int f = (i % HEAD) / 2;
            fx q0 = q[i], q1 = q[i + 1];
            q[i] = fmul(q0, c[f]) - fmul(q1, sn[f]);
            q[i + 1] = fmul(q0, sn[f]) + fmul(q1, c[f]);
            if (i < KV_DIM) {
                fx k0 = k[i], k1 = k[i + 1];
                k[i] = fmul(k0, c[f]) - fmul(k1, sn[f]);
                k[i + 1] = fmul(k0, sn[f]) + fmul(k1, c[f]);
            }
        }

        for (int h = 0; h < HEADS; h++) {
            const fx *qh = q + h * HEAD;
            int kvo = (h / (HEADS / KV_HEADS)) * HEAD;
            for (int t = 0; t <= pos; t++) {
                const fx *kt = key_cache[l][t] + kvo;
                int64_t sc = 0;
                for (int i = 0; i < HEAD; i++) sc += (int64_t)qh[i] * kt[i];
                att[t] = fmul((fx)(sc >> 16), ATT_SCALE_Q16);
            }
            softmax(att, pos + 1);
            if (VIZ && h < 16)
                for (int cc = 0; cc < VIZ_WIN; cc++) {
                    int t = pos - (VIZ_WIN - 1) + cc;
                    vatt[h][cc] = t < 0 ? 0 : (uint16_t)(att[t] > 65535 ? 65535 : att[t]);
                }
            int64_t acc[HEAD] = {0};
            for (int t = 0; t <= pos; t++) {
                const fx *vt = value_cache[l][t] + kvo;
                fx a = att[t];
                for (int i = 0; i < HEAD; i++) acc[i] += (int64_t)a * vt[i];
            }
            for (int i = 0; i < HEAD; i++) xb[h * HEAD + i] = (fx)(acc[i] >> 16);
        }
        matmul(xb2, xb, off_wo_q[l], off_wo_s[l], DIM, DIM);
        for (int j = 0; j < DIM; j++) x[j] += xb2[j];

        rmsnorm(xb, x, rms_ffn + l * DIM);
        matmul(hb, xb, off_w1_q[l], off_w1_s[l], HIDDEN, DIM);
        matmul(hb2, xb, off_w3_q[l], off_w3_s[l], HIDDEN, DIM);
        for (int i = 0; i < HIDDEN; i++) {
            fx a = hb[i];
            uint32_t sig;
            if (a >= 0) sig = 0xFFFFFFFFu / (uint32_t)(ONE + fexp(-a));
            else { uint32_t ex = (uint32_t)fexp(a); sig = (ex << 16) / (ONE + ex); }
            hb[i] = fmul(fmul(a, (fx)sig), hb2[i]);
        }
        matmul(xb, hb, off_w2_q[l], off_w2_s[l], DIM, HIDDEN);
        for (int j = 0; j < DIM; j++) x[j] += xb[j];
        if (VIZ) viz_layer(l, pos);
    }
    rmsnorm(x, x, rms_final);
    matmul(logits, x, OFF_EMB_Q, OFF_EMB_S, VOCAB, DIM); // tied classifier
}

static uint32_t rng = SEED ? SEED : 1;
static uint32_t random_u32(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
}

static int sample(void)
{
    int best = 0;
    for (int i = 1; i < VOCAB; i++) if (logits[i] > logits[best]) best = i;
    if (TEMPERATURE == 0 && !VIZ) return best;
    fx mx = logits[best];
    uint32_t sum = 0;
    for (int i = 0; i < VOCAB; i++) {
        logits[i] = fexp((fx)(((int64_t)(logits[i] - mx) * 100) / (TEMPERATURE ? TEMPERATURE : 100)));
        sum += (uint32_t)logits[i];
    }
    if (VIZ) viz_logits(logits);
    if (TEMPERATURE == 0) return best;
    uint32_t r = (uint32_t)(((uint64_t)random_u32() * sum) >> 32), cdf = 0;
    for (int i = 0; i < VOCAB; i++) {
        cdf += (uint32_t)logits[i];
        if (r < cdf) return i;
    }
    return best;
}

// Prints a token's text (from flash). Returns 1 if it contains a turn marker
// ('<', as in "<end>"): the reply is over (text before it is printed).
static int print_token(int token, int *line_start)
{
    uint32_t o = vocab_off[token], end = vocab_off[token + 1];
    for (; o < end; o++) {
        unsigned char ch = flash_byte(OFF_VOCAB_TEXT + o);
        if (ch == '<') return 1;
        if (ch == '\n') { put('\r'); put('\n'); *line_start = 1; continue; }
        if (ch == ' ' && *line_start) continue; // no leading space
        if (ch >= 32 && ch < 127) { put(ch); *line_start = 0; }
    }
    return 0;
}

// ---------------------------------------------------------------- prompt input
#define PROMPT_MAX 120
static char line[PROMPT_MAX + 1];

static int read_line(void)
{
    int n = 0;
    for (;;) {
        int c = get_char();
        if (c == '\r' || c == '\n') {
            puts_raw("\n");
            line[n] = 0;
            return n;
        }
        if (c == 8 || c == 127) {
            if (n) { n--; puts_raw("\b \b"); }
        } else if (c >= 32 && c < 127 && n < PROMPT_MAX) {
            line[n++] = (char)c;
#ifndef HOST
            put((unsigned char)c);
#endif
        }
    }
}

// Token whose text is exactly s[0..len) (special tokens excluded), from the
// RAM offsets with the text compared in flash.
static int lookup(const char *s, int len)
{
    for (int id = 0; id < VOCAB; id++) {
        if (id <= TOK_B) continue;
        int o = vocab_off[id];
        if (vocab_off[id + 1] - o != len) continue;
        int j = 0;
        while (j < len && flash_byte(OFF_VOCAB_TEXT + (uint32_t)(o + j)) == (unsigned char)s[j]) j++;
        if (j == len) return id;
    }
    return -1;
}

// SentencePiece-style BPE (matches the HF tokenizer for plain text, checked by
// convert_tinychat.py): dummy-prefix space, one token per byte, then merge the
// adjacent pair with the best (earliest-merge) score until none is left.
static int prompt_tokens[STEPS];
static int encode_into(const char *text, int len, int *out, int max)
{
    static char buf[64];
    int n = 0;
    for (int i = -1; i < len && n < max; i++) {
        char c = i < 0 ? ' ' : text[i];
        int id = lookup(&c, 1);
        out[n++] = id >= 0 ? id : TOK_UNK;
    }
    for (;;) {
        int best = -1, best_id = -1, best_score = -100000;
        for (int i = 0; i + 1 < n; i++) {
            int a = out[i], b = out[i + 1];
            int la = vocab_off[a + 1] - vocab_off[a], lb = vocab_off[b + 1] - vocab_off[b];
            if (la + lb > (int)sizeof buf) continue;
            for (int j = 0; j < la; j++) buf[j] = (char)flash_byte(OFF_VOCAB_TEXT + vocab_off[a] + (uint32_t)j);
            for (int j = 0; j < lb; j++) buf[la + j] = (char)flash_byte(OFF_VOCAB_TEXT + vocab_off[b] + (uint32_t)j);
            int id = lookup(buf, la + lb);
            if (id >= 0 && vocab_score[id] > best_score) {
                best_score = vocab_score[id];
                best = i;
                best_id = id;
            }
        }
        if (best < 0) return n;
        out[best] = best_id;
        for (int i = best + 1; i + 1 < n; i++) out[i] = out[i + 1];
        n--;
    }
}

int main(int argc, char **argv)
{
#ifdef HOST
    {
        FILE *f = fopen(argc > 1 ? argv[1] : "weights.bin", "rb");
        if (!f) { perror("weights.bin"); return 1; }
        static uint8_t blob[FLASH_BLOB_BYTES + 16];
        if (fread(blob, 1, FLASH_BLOB_BYTES, f) != FLASH_BLOB_BYTES) { fprintf(stderr, "short weights.bin\n"); return 1; }
        fclose(f);
        flash = blob;
    }
#else
    (void)argc; (void)argv;
#ifdef BAUD_DIV
    UART_BAUD_DIV = BAUD_DIV;
#endif
#endif
    if (VIZ) viz_frame();
    puts_raw("\n[TinyChat-1776K on Anvil-Core, weights in SPI flash] Say something and press Enter.\n");
    for (;;) {
        puts_raw("\nyou> ");
        int len = read_line();
        if (!len) continue;
        // <start><A> text <end>\n<B>
        int np = 0;
        prompt_tokens[np++] = TOK_START;
        prompt_tokens[np++] = TOK_A;
        np += encode_into(line, len, prompt_tokens + np, STEPS - 8 - np);
        prompt_tokens[np++] = TOK_END;
        prompt_tokens[np++] = TOK_NEWLINE;
        prompt_tokens[np++] = TOK_B;
        puts_raw("bot> ");

        uint32_t c0 = cycles_now();
        int token = prompt_tokens[0], pos = 0, generated = 0, line_start = 1;
        for (; pos < STEPS - 1; pos++) {
            forward(token, pos);
            int next = pos + 1 < np ? prompt_tokens[pos + 1] : sample();
            if (pos + 1 >= np) {
                if (next == TOK_END || next == TOK_A || next == TOK_B || next == TOK_START) break;
                if (print_token(next, &line_start)) break;
                generated++;
            }
            token = next;
        }
        uint32_t cycles = cycles_now() - c0;
        puts_raw("\n[");
        put_uint((uint32_t)np);
        puts_raw(" prompt + ");
        put_uint((uint32_t)generated);
        puts_raw(" reply tokens, ");
        put_uint(pos ? cycles / (uint32_t)(pos + 1) : 0);
        puts_raw(" cycles/token]\n");
    }
}
