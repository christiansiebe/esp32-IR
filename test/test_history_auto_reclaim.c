/* Host test for the boot auto-reclaim: proves power_history_rebuild_needed()
 * makes the right decision and that power_history_auto_reclaim_if_degraded()
 * (a) triggers a data-preserving rebuild only when the store is actually
 * bloated/degraded, (b) resets the ENOSPC persist-failure telemetry on success
 * and (c) leaves a healthy store alone.
 *
 * The device-side ghost-page bloat (SPIFFS_ftruncate leaves 'used' high while
 * the file is far larger than the live records need, so writes start failing
 * with ENOSPC) is simulated on the host by padding the scratch file past the
 * compact size, which the reclaim's file-length check sees in the same way.
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include "power_history.h"

static int g_checks;
static int g_failures;

#define CHECK(cond, msg)                                                \
    do {                                                                \
        ++g_checks;                                                     \
        if (!(cond)) {                                                  \
            ++g_failures;                                               \
            printf("  FAIL: %s (%s:%d)\n", msg, __FILE__, __LINE__);    \
        }                                                               \
    } while (0)

static const char *g_file_path = POWER_HISTORY_FILE;

static uint32_t crc_record(const power_history_record_t *r)
{
    const uint8_t *b = (const uint8_t *)r;
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0; i < offsetof(power_history_record_t, checksum); ++i) {
        crc ^= b[i];
        for (int k = 0; k < 8; ++k) {
            crc = (crc >> 1) ^ ((crc & 1u) ? 0xEDB88320u : 0u);
        }
    }
    return ~crc;
}

static power_history_record_t make_record(uint32_t seq, int32_t mw)
{
    power_history_record_t r;
    memset(&r, 0, sizeof(r));
    r.sequence = seq;
    r.interval_start_utc = 9000000000LL + (int64_t)seq * 60;
    r.average_milliwatts = mw;
    r.sample_count = 60;
    r.format_version = POWER_HISTORY_VERSION;
    r.checksum = crc_record(&r);
    return r;
}

static long file_size(void)
{
    struct stat st;
    if (stat(g_file_path, &st) != 0) {
        return -1;
    }
    return (long)st.st_size;
}

static int verified_records(uint32_t expected_count)
{
    power_history_status_t st;
    power_history_get_status(&st);
    if (!st.ready || st.record_count != expected_count) {
        printf("  FAIL: after reclaim record_count=%u expected=%u\n",
               (unsigned)st.record_count, (unsigned)expected_count);
        ++g_failures;
        ++g_checks;
        return 1;
    }
    return 0;
}

int main(void)
{
    if (mkdir(POWER_HISTORY_MOUNT_PATH, 0700) != 0 && errno != EEXIST) {
        fprintf(stderr, "mkdir(%s): %s\n", POWER_HISTORY_MOUNT_PATH, strerror(errno));
        return 2;
    }
    struct stat dummy;
    if (stat(g_file_path, &dummy) == 0) {
        unlink(g_file_path);
    }

    if (power_history_init() != 0) {
        fprintf(stderr, "init failed\n");
        return 3;
    }

    const uint32_t count = 5;
    for (uint32_t i = 1; i <= count; ++i) {
        power_history_record_t r = make_record(i, 2000 + (int32_t)i);
        if (!power_history_enqueue(&r)) {
            fprintf(stderr, "enqueue %u failed\n", i);
            return 4;
        }
    }
    power_history_status_t st;
    for (int i = 0; i < 300; ++i) {
        power_history_get_status(&st);
        if (st.record_count == count) {
            break;
        }
        usleep(20000);
    }
    CHECK(st.record_count == count, "writer persisted all records before reclaim");
    CHECK(st.persistent, "store is persistent before reclaim");

    long needed = (long)(2u * sizeof(power_history_header_t) +
                         count * sizeof(power_history_record_t));

    /* --- Pure decision matrix --------------------------------------------- */
    CHECK(!power_history_rebuild_needed(false, 0, 0, ENOSPC),
          "not bloated -> no reclaim even after ENOSPC");
    CHECK(!power_history_rebuild_needed(true, 0, 0, 0),
          "bloated but no fill info and no ENOSPC -> no reclaim");
    CHECK(power_history_rebuild_needed(true, 7500, 10000, 0),
          "bloated and high fill -> reclaim");
    CHECK(power_history_rebuild_needed(true, 1000, 10000, ENOSPC),
          "bloated and ENOSPC -> reclaim even at low fill");
    CHECK(!power_history_rebuild_needed(true, 1000, 10000, 0),
          "bloated with low fill and no ENOSPC -> no reclaim");

    /* --- Healthy store: no-op even with injected errno -------------------- */
    power_history_test_set_last_persist_failure(ENOSPC);
    power_history_auto_reclaim_if_degraded();
    CHECK(power_history_test_last_persist_errno() == ENOSPC,
          "healthy store: auto-reclaim is a no-op (errno kept)");
    CHECK(verified_records(count) == 0, "records intact after healthy no-op");

    /* --- Bloated + ENOSPC: reclaim runs, resets telemetry, keeps minutes --- */
    power_history_test_set_spiffs_fill(7500, 10000);
    {
        FILE *pad = fopen(g_file_path, "ab");
        if (pad == NULL) {
            fprintf(stderr, "could not open for padding\n");
            return 5;
        }
        /* Pad at least 4x the compact size so the bloat check clearly fires. */
        char block[4096] = {0};
        memset(block, 0xEE, sizeof(block));
        while (file_size() < needed * 4) {
            if (fwrite(block, 1, sizeof(block), pad) != sizeof(block)) {
                fprintf(stderr, "padding write failed\n");
                fclose(pad);
                return 6;
            }
        }
        fclose(pad);
    }
    long padded = file_size();
    CHECK(padded > needed + needed / 5, "file is bloated past the 1.2x threshold");

    power_history_test_set_last_persist_failure(ENOSPC);
    power_history_auto_reclaim_if_degraded();
    CHECK(power_history_test_last_persist_errno() == 0,
          "auto-reclaim ran and reset the ENOSPC telemetry");
    CHECK(verified_records(count) == 0, "records intact after auto-reclaim");

    /* --- Bloated but healthy (high fill, no errno): reclaim still runs ----- */
    power_history_test_set_last_persist_failure(0);
    power_history_auto_reclaim_if_degraded();
    CHECK(verified_records(count) == 0, "records intact after fill-driven reclaim");

    /* --- Ghost-overhead signal only: compact file, huge used, ENOSPC -------- */
    /* A file that already sits at its compact length can still be shadowed by
     * unreaped ghost pages; the partition then reports far more used than the
     * file accounts for. That signal alone must also trigger the reclaim. */
    if (truncate(g_file_path, (off_t)needed) != 0) {
        fprintf(stderr, "truncate for ghost-only scenario failed: %s\n",
                strerror(errno));
        return 7;
    }
    CHECK(file_size() <= needed, "file back to compact length");
    long compact_len = file_size();
    power_history_test_set_spiffs_fill((uint32_t)(compact_len * 3),
                                       (uint32_t)(compact_len * 5));
    power_history_test_set_last_persist_failure(ENOSPC);
    power_history_auto_reclaim_if_degraded();
    CHECK(power_history_test_last_persist_errno() == 0,
          "ghost-overhead-only store: reclaim ran (errno cleared)");
    CHECK(verified_records(count) == 0, "records intact after ghost-only reclaim");

    if (g_failures == 0) {
        printf("OK: auto-reclaim decision matrix + degraded-reclaim (%u checks)\n",
               g_checks);
    } else {
        printf("FAILED: %u/%u checks\n", g_failures, g_checks);
    }
    return g_failures == 0 ? 0 : 1;
}