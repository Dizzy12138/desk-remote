/*
 * C11 smoke test of desk_stream.h: compiles with -std=c11 -pedantic -Werror, links the
 * staticlib, and exercises the ABI the way a platform shell does.
 *
 *   abi_smoke                                  offline checks (no host needed)
 *   abi_smoke HOST HTTP_PORT PIN SECONDS       + pair through ds_pair_begin/ds_pair_wait (the PIN
 *                                                must be approved on the host concurrently), then
 *                                                stream SECONDS of H.264 pinned by PEM only, report
 *                                                a decode failure and expect a fresh IDR.
 *
 * Exit code 0 = pass. Run by tests/c/run.sh (CI) and tests/integration.sh.
 */
#define _POSIX_C_SOURCE 200809L

#include "desk_stream.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CHECK(cond)                                                                    \
    do {                                                                               \
        if (!(cond)) {                                                                 \
            fprintf(stderr, "FAIL %s:%d: %s (last error: %s)\n", __FILE__, __LINE__, #cond, \
                    ds_last_error_message());                                          \
            exit(1);                                                                   \
        }                                                                              \
    } while (0)

static void sleep_ms(long ms) {
    struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&ts, NULL);
}

struct counters {
    atomic_uint aus;
    atomic_uint idrs;
    atomic_uint idrs_after_report;
    atomic_uint last_frame;
    atomic_int reported; /* set once the decode failure was reported */
    atomic_int terminated;
    atomic_int term_reason;
    atomic_int stages;
    atomic_ullong first_au_latency_ns;
};

static void on_video_au(void *user, const ds_video_au *au) {
    struct counters *c = user;
    atomic_fetch_add(&c->aus, 1);
    atomic_store(&c->last_frame, au->frame_index);
    if (au->is_idr) {
        atomic_fetch_add(&c->idrs, 1);
        if (atomic_load(&c->reported)) atomic_fetch_add(&c->idrs_after_report, 1);
    }
    /* v2 field: only read when the library's struct is large enough. */
    if (au->size >= offsetof(ds_video_au, received_ns) + sizeof au->received_ns) {
        unsigned long long zero = 0;
        uint64_t now = ds_clock_now_ns();
        atomic_compare_exchange_strong(&c->first_au_latency_ns, &zero,
                                       (unsigned long long)(now - au->received_ns) + 1);
    }
}

static void on_stage(void *user, const ds_stage_event *e) {
    struct counters *c = user;
    atomic_fetch_add(&c->stages, 1);
    fprintf(stderr, "[c] stage %d at %.1f ms\n", (int)e->stage, (double)e->elapsed_us / 1000.0);
}

static void on_terminated(void *user, ds_termination reason, ds_status status, uint32_t host_reason,
                          const char *message) {
    struct counters *c = user;
    (void)host_reason;
    fprintf(stderr, "[c] terminated reason=%d status=%d: %s\n", (int)reason, (int)status, message);
    atomic_store(&c->term_reason, (int)reason);
    atomic_store(&c->terminated, 1);
}

static void offline(void) {
    CHECK(ds_abi_version() >= DS_ABI_VERSION);
    uint64_t t0 = ds_clock_now_ns();
    sleep_ms(2);
    CHECK(ds_clock_now_ns() > t0);

    ds_identity *id = NULL;
    CHECK(ds_identity_generate("c-smoke", &id) == DS_OK && id != NULL);
    ds_buffer cert = {0}, key = {0};
    CHECK(ds_identity_export_pem(id, &cert, &key) == DS_OK);
    ds_identity *again = NULL;
    CHECK(ds_identity_from_pem(cert.data, cert.len, key.data, key.len, &again) == DS_OK);
    ds_identity_free(again);

    /* Pairing: argument checks and a prompt cancel (nothing listens on port 1, or it refuses). */
    ds_pair_params p;
    memset(&p, 0, sizeof p);
    p.size = sizeof p;
    p.host = "127.0.0.1";
    p.http_port = 1;
    p.pin = "12a4";
    p.device_name = "c-smoke";
    ds_pair_op *op = NULL;
    CHECK(ds_pair_begin(id, &p, &op) == DS_ERR_INVALID_ARGUMENT);
    p.pin = "1234";
    p.size = 4;
    CHECK(ds_pair_begin(id, &p, &op) == DS_ERR_INVALID_ARGUMENT);
    p.size = sizeof p;
    CHECK(ds_pair_begin(id, &p, &op) == DS_OK);
    CHECK(ds_pair_cancel(op) == DS_OK);
    ds_pair_result r;
    memset(&r, 0, sizeof r);
    r.size = sizeof r;
    ds_status st = ds_pair_wait(op, DS_WAIT_FOREVER, &r);
    /* Cancelled, unless the refused connection finished it first. */
    CHECK(st == DS_ERR_CANCELLED || st == DS_ERR_IO);
    CHECK(r.server_cert_pem.data == NULL);
    ds_pair_free(op);

    /* Session config without any pin is rejected before I/O. */
    ds_session_config cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.size = sizeof cfg;
    cfg.host = "127.0.0.1";
    cfg.width = 1280;
    cfg.height = 720;
    cfg.fps = 60;
    cfg.bitrate_kbps = 10000;
    ds_callbacks cb;
    memset(&cb, 0, sizeof cb);
    cb.size = sizeof cb;
    ds_session *s = NULL;
    CHECK(ds_session_start(id, &cfg, &cb, &s) == DS_ERR_INVALID_ARGUMENT && s == NULL);

    ds_buffer_free(&cert);
    ds_buffer_free(&key);
    ds_identity_free(id);
    fprintf(stderr, "[c] offline checks passed (ABI %u)\n", ds_abi_version());
}

static int online(const char *host, int port, const char *pin, int seconds) {
    ds_identity *id = NULL;
    CHECK(ds_identity_generate("desk-stream-c-smoke", &id) == DS_OK);

    ds_pair_params p;
    memset(&p, 0, sizeof p);
    p.size = sizeof p;
    p.host = host;
    p.http_port = (uint16_t)port;
    p.pin = pin;
    p.device_name = "desk-stream-c-smoke";
    ds_pair_op *op = NULL;
    CHECK(ds_pair_begin(id, &p, &op) == DS_OK);
    ds_pair_result r;
    memset(&r, 0, sizeof r);
    r.size = sizeof r;
    ds_status st;
    int polls = 0;
    while ((st = ds_pair_wait(op, 200, &r)) == DS_ERR_PENDING) {
        if (++polls > 5 * 60 * 5) break;
    }
    CHECK(st == DS_OK);
    CHECK(r.size == sizeof r);
    CHECK(r.server_cert_pem.len > 0 && strstr((const char *)r.server_cert_pem.data, "BEGIN CERTIFICATE") != NULL);
    ds_pair_free(op);
    fprintf(stderr, "[c] paired; fingerprint %02X%02X%02X%02X..., https port %u\n", r.server_fingerprint[0],
            r.server_fingerprint[1], r.server_fingerprint[2], r.server_fingerprint[3], r.https_port);

    struct counters c;
    memset(&c, 0, sizeof c);
    ds_session_config cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.size = sizeof cfg;
    cfg.host = host;
    cfg.http_port = (uint16_t)port;
    cfg.server_cert_pem = r.server_cert_pem.data; /* pin by PEM only */
    cfg.server_cert_pem_len = r.server_cert_pem.len;
    cfg.width = 1280;
    cfg.height = 720;
    cfg.fps = 60;
    cfg.bitrate_kbps = 10000;
    cfg.codecs[0] = DS_CODEC_H264;
    ds_callbacks cb;
    memset(&cb, 0, sizeof cb);
    cb.size = sizeof cb;
    cb.user_data = &c;
    cb.on_video_au = on_video_au;
    cb.on_stage = on_stage;
    cb.on_terminated = on_terminated;
    ds_session *s = NULL;
    CHECK(ds_session_start(id, &cfg, &cb, &s) == DS_OK);
    ds_identity_free(id);
    ds_buffer_free(&r.server_cert_pem);

    /* Wait for video, then report a decode failure and expect a fresh IDR. */
    for (int i = 0; i < 300 && atomic_load(&c.aus) < 30 && !atomic_load(&c.terminated); i++) sleep_ms(50);
    CHECK(atomic_load(&c.aus) >= 30);
    atomic_store(&c.reported, 1);
    CHECK(ds_session_report_decode_failure(s, atomic_load(&c.last_frame)) == DS_OK);
    for (int i = 0; i < seconds * 20 && !atomic_load(&c.terminated); i++) sleep_ms(50);

    ds_stats stats;
    memset(&stats, 0, sizeof stats);
    stats.size = sizeof stats;
    CHECK(ds_session_get_stats(s, &stats) == DS_OK);
    CHECK(ds_session_stop(s, 1) == DS_OK);
    ds_session_free(s);

    fprintf(stderr,
            "[c] aus=%u idrs=%u idrs_after_report=%u frames=%llu lost=%llu idr_requests=%llu rfi=%llu "
            "decode_failures=%llu fps=%.1f first_au_cb_latency_us=%.1f\n",
            atomic_load(&c.aus), atomic_load(&c.idrs), atomic_load(&c.idrs_after_report),
            (unsigned long long)stats.frames_delivered, (unsigned long long)stats.frames_lost,
            (unsigned long long)stats.idr_requests, (unsigned long long)stats.rfi_requests,
            (unsigned long long)stats.decode_failures, stats.fps,
            (double)(atomic_load(&c.first_au_latency_ns) - 1) / 1000.0);
    CHECK(atomic_load(&c.stages) >= 6);
    CHECK(atomic_load(&c.term_reason) == DS_TERM_STOPPED);
    CHECK(stats.decode_failures == 1);
    CHECK(stats.idr_requests + stats.rfi_requests >= 1);
    CHECK(atomic_load(&c.idrs_after_report) >= 1 || stats.rfi_requests >= 1);
    CHECK(stats.frames_delivered >= (unsigned long long)(seconds * 60 / 2));
    fprintf(stderr, "[c] online checks passed\n");
    return 0;
}

int main(int argc, char **argv) {
    offline();
    if (argc == 5) return online(argv[1], atoi(argv[2]), argv[3], atoi(argv[4]));
    if (argc != 1) {
        fprintf(stderr, "usage: %s [HOST HTTP_PORT PIN SECONDS]\n", argv[0]);
        return 2;
    }
    return 0;
}
