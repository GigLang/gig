/*
 * Self-contained ISO C99 gzip (RFC 1952) + DEFLATE (RFC 1951) decompressor
 * with CRC-32 and ISIZE verification for C-only Stage-0 bootstrapping.
 *
 * Requires only standard C99 headers (zero external libraries).
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void die(const char *msg) {
    fprintf(stderr, "gig-gunzip error: %s\n", msg);
    exit(1);
}

/* --- CRC-32 (IEEE 802.3) --- */

static uint32_t crc32_table[256];

static void crc32_init(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) {
            c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        }
        crc32_table[i] = c;
    }
}

static uint32_t crc32_update(uint32_t crc, const uint8_t *buf, size_t len) {
    uint32_t c = ~crc;
    for (size_t i = 0; i < len; i++) {
        c = crc32_table[(c ^ buf[i]) & 0xFFu] ^ (c >> 8);
    }
    return ~c;
}

/* --- Buffered bit reader & sliding window output --- */

#define INBUF_SIZE  65536u
#define WIN_SIZE    32768u
#define WIN_MASK    (WIN_SIZE - 1u)

typedef struct {
    FILE *in;
    FILE *out;
    uint8_t inbuf[INBUF_SIZE];
    size_t in_pos;
    size_t in_end;
    uint64_t bitbuf;
    unsigned bitcnt;

    uint8_t win[WIN_SIZE];
    size_t win_pos;
    uint32_t crc;
    uint32_t total_out;
} State;

static int next_byte(State *s) {
    if (s->in_pos >= s->in_end) {
        s->in_end = fread(s->inbuf, 1, INBUF_SIZE, s->in);
        s->in_pos = 0;
        if (s->in_end == 0) {
            if (ferror(s->in)) die("read failure");
            return -1;
        }
    }
    return (int)s->inbuf[s->in_pos++];
}

static uint8_t req_byte(State *s) {
    int b = next_byte(s);
    if (b < 0) die("unexpected end of gzip stream");
    return (uint8_t)b;
}

static void fill_bits(State *s, unsigned need) {
    while (s->bitcnt < need) {
        int b = next_byte(s);
        if (b < 0) die("unexpected end of compressed bitstream");
        s->bitbuf |= ((uint64_t)(uint8_t)b) << s->bitcnt;
        s->bitcnt += 8;
    }
}

static uint32_t read_bits(State *s, unsigned n) {
    if (n == 0) return 0;
    fill_bits(s, n);
    uint32_t val = (uint32_t)(s->bitbuf & ((1ULL << n) - 1ULL));
    s->bitbuf >>= n;
    s->bitcnt -= n;
    return val;
}

static void align_byte(State *s) {
    unsigned drop = s->bitcnt & 7u;
    s->bitbuf >>= drop;
    s->bitcnt -= drop;
}

static uint8_t read_aligned_byte(State *s) {
    if (s->bitcnt >= 8) {
        uint8_t b = (uint8_t)(s->bitbuf & 0xFFu);
        s->bitbuf >>= 8;
        s->bitcnt -= 8;
        return b;
    }
    return req_byte(s);
}

static uint16_t read_le16(State *s) {
    uint16_t b0 = read_aligned_byte(s);
    uint16_t b1 = read_aligned_byte(s);
    return (uint16_t)(b0 | (b1 << 8));
}

static uint32_t read_le32(State *s) {
    uint32_t lo = read_le16(s);
    uint32_t hi = read_le16(s);
    return lo | (hi << 16);
}

static void flush_win(State *s) {
    if (s->win_pos > 0) {
        if (fwrite(s->win, 1, s->win_pos, s->out) != s->win_pos) {
            die("write failure");
        }
        s->crc = crc32_update(s->crc, s->win, s->win_pos);
        s->total_out += (uint32_t)s->win_pos;
    }
}

static void emit_byte(State *s, uint8_t b) {
    s->win[s->win_pos++] = b;
    if (s->win_pos == WIN_SIZE) {
        if (fwrite(s->win, 1, WIN_SIZE, s->out) != WIN_SIZE) {
            die("write failure");
        }
        s->crc = crc32_update(s->crc, s->win, WIN_SIZE);
        s->total_out += WIN_SIZE;
        s->win_pos = 0;
    }
}

/* --- Canonical Huffman decoder --- */

#define MAX_BITS 15
#define MAX_SYMS 320

typedef struct {
    uint16_t counts[MAX_BITS + 1];
    uint16_t symbols[MAX_SYMS];
} HuffTable;

static void build_huff(HuffTable *h, const uint8_t *lengths, unsigned num_syms) {
    unsigned offs[MAX_BITS + 1];
    for (unsigned i = 0; i <= MAX_BITS; i++) h->counts[i] = 0;
    for (unsigned i = 0; i < num_syms; i++) {
        if (lengths[i] > MAX_BITS) die("invalid Huffman code length");
        h->counts[lengths[i]]++;
    }
    if (h->counts[0] == num_syms) {
        return;
    }

    int left = 1;
    for (unsigned len = 1; len <= MAX_BITS; len++) {
        left <<= 1;
        left -= (int)h->counts[len];
        if (left < 0) die("oversubscribed Huffman tree");
    }

    offs[1] = 0;
    for (unsigned len = 1; len < MAX_BITS; len++) {
        offs[len + 1] = offs[len] + h->counts[len];
    }
    for (unsigned sym = 0; sym < num_syms; sym++) {
        unsigned len = lengths[sym];
        if (len != 0) {
            h->symbols[offs[len]++] = (uint16_t)sym;
        }
    }
}

static unsigned decode_sym(State *s, const HuffTable *h) {
    int code = 0;
    int first = 0;
    int index = 0;
    for (unsigned len = 1; len <= MAX_BITS; len++) {
        code |= (int)read_bits(s, 1);
        int count = (int)h->counts[len];
        if (code - count < first) {
            return h->symbols[index + (code - first)];
        }
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    die("invalid Huffman code in stream");
    return 0;
}

/* --- DEFLATE block decoder (RFC 1951) --- */

static const uint16_t len_base[29] = {
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
};
static const uint8_t len_extra[29] = {
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
};
static const uint16_t dist_base[30] = {
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
    257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
    8193, 12289, 16385, 24577
};
static const uint8_t dist_extra[30] = {
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
};
static const uint8_t cl_order[19] = {
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
};

static void decode_codes(State *s, const HuffTable *litlen, const HuffTable *dist) {
    for (;;) {
        unsigned sym = decode_sym(s, litlen);
        if (sym < 256) {
            emit_byte(s, (uint8_t)sym);
        } else if (sym == 256) {
            return;
        } else {
            sym -= 257;
            if (sym >= 29) die("invalid length symbol");
            unsigned length = len_base[sym] + read_bits(s, len_extra[sym]);
            unsigned dsym = decode_sym(s, dist);
            if (dsym >= 30) die("invalid distance symbol");
            unsigned distance = dist_base[dsym] + read_bits(s, dist_extra[dsym]);
            if (distance == 0 || distance > WIN_SIZE) die("invalid match distance");
            for (unsigned i = 0; i < length; i++) {
                uint8_t b = s->win[(s->win_pos - distance) & WIN_MASK];
                emit_byte(s, b);
            }
        }
    }
}

static void inflate_stream(State *s) {
    uint32_t bfinal = 0;
    while (!bfinal) {
        bfinal = read_bits(s, 1);
        uint32_t btype = read_bits(s, 2);
        if (btype == 0) {
            align_byte(s);
            uint16_t len = read_le16(s);
            uint16_t nlen = read_le16(s);
            if ((uint16_t)~nlen != len) die("corrupt stored block length");
            for (uint16_t i = 0; i < len; i++) {
                emit_byte(s, read_aligned_byte(s));
            }
        } else if (btype == 1) {
            uint8_t lengths[320];
            HuffTable litlen, dist;
            unsigned i = 0;
            for (; i <= 143; i++) lengths[i] = 8;
            for (; i <= 255; i++) lengths[i] = 9;
            for (; i <= 279; i++) lengths[i] = 7;
            for (; i <= 287; i++) lengths[i] = 8;
            build_huff(&litlen, lengths, 288);
            for (i = 0; i < 30; i++) lengths[i] = 5;
            build_huff(&dist, lengths, 30);
            decode_codes(s, &litlen, &dist);
        } else if (btype == 2) {
            unsigned hlit = read_bits(s, 5) + 257;
            unsigned hdist = read_bits(s, 5) + 1;
            unsigned hclen = read_bits(s, 4) + 4;
            if (hlit > 286 || hdist > 30) die("invalid dynamic Huffman header");

            uint8_t cl_lens[19];
            memset(cl_lens, 0, sizeof(cl_lens));
            for (unsigned i = 0; i < hclen; i++) {
                cl_lens[cl_order[i]] = (uint8_t)read_bits(s, 3);
            }
            HuffTable cl_huff;
            build_huff(&cl_huff, cl_lens, 19);

            uint8_t lengths[MAX_SYMS];
            unsigned total = hlit + hdist;
            unsigned idx = 0;
            while (idx < total) {
                unsigned sym = decode_sym(s, &cl_huff);
                if (sym < 16) {
                    lengths[idx++] = (uint8_t)sym;
                } else {
                    uint8_t rep_val = 0;
                    unsigned rep_cnt = 0;
                    if (sym == 16) {
                        if (idx == 0) die("repeat code with no previous length");
                        rep_val = lengths[idx - 1];
                        rep_cnt = 3 + read_bits(s, 2);
                    } else if (sym == 17) {
                        rep_cnt = 3 + read_bits(s, 3);
                    } else {
                        rep_cnt = 11 + read_bits(s, 7);
                    }
                    if (idx + rep_cnt > total) die("code lengths exceed table size");
                    for (unsigned r = 0; r < rep_cnt; r++) {
                        lengths[idx++] = rep_val;
                    }
                }
            }

            HuffTable litlen, dist;
            build_huff(&litlen, lengths, hlit);
            build_huff(&dist, lengths + hlit, hdist);
            decode_codes(s, &litlen, &dist);
        } else {
            die("reserved DEFLATE block type 3");
        }
    }
}

static void decompress_gzip(FILE *in, FILE *out) {
    State *s = (State *)calloc(1, sizeof(State));
    if (!s) die("out of memory");
    s->in = in;
    s->out = out;

    int saw_member = 0;
    for (;;) {
        align_byte(s);
        int id1;
        if (s->bitcnt >= 8) {
            id1 = (int)read_aligned_byte(s);
        } else {
            id1 = next_byte(s);
            if (id1 < 0) {
                if (!saw_member) die("empty gzip input");
                break;
            }
        }
        uint8_t id2 = read_aligned_byte(s);
        if (id1 != 0x1F || id2 != 0x8B) die("not in gzip format");
        saw_member = 1;

        uint8_t cm = read_aligned_byte(s);
        if (cm != 8) die("unsupported compression method");
        uint8_t flg = read_aligned_byte(s);
        if (flg & 0xE0u) die("reserved gzip header flags set");
        for (int i = 0; i < 6; i++) (void)read_aligned_byte(s); /* mtime, xfl, os */

        if (flg & 0x04u) { /* FEXTRA */
            uint16_t xlen = read_le16(s);
            for (uint16_t i = 0; i < xlen; i++) (void)read_aligned_byte(s);
        }
        if (flg & 0x08u) { /* FNAME */
            while (read_aligned_byte(s) != 0) {}
        }
        if (flg & 0x10u) { /* FCOMMENT */
            while (read_aligned_byte(s) != 0) {}
        }
        if (flg & 0x02u) { /* FHCRC */
            (void)read_le16(s);
        }

        s->crc = 0;
        s->total_out = 0;
        s->win_pos = 0;
        memset(s->win, 0, sizeof(s->win));

        inflate_stream(s);
        flush_win(s);
        s->win_pos = 0;

        align_byte(s);
        uint32_t expected_crc = read_le32(s);
        uint32_t expected_len = read_le32(s);
        if (s->crc != expected_crc) die("CRC-32 mismatch in gzip stream");
        if (s->total_out != expected_len) die("uncompressed length mismatch in gzip stream");
    }

    free(s);
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: %s <input.gz> <output>\n", argv[0]);
        return 1;
    }

    crc32_init();

    FILE *in = fopen(argv[1], "rb");
    if (!in) {
        fprintf(stderr, "gig-gunzip error: unable to open '%s' for reading\n", argv[1]);
        return 1;
    }
    FILE *out = fopen(argv[2], "wb");
    if (!out) {
        fclose(in);
        fprintf(stderr, "gig-gunzip error: unable to open '%s' for writing\n", argv[2]);
        return 1;
    }

    decompress_gzip(in, out);

    if (fclose(out) != 0) die("failed to flush output file");
    fclose(in);
    return 0;
}
