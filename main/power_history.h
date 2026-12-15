#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "esp_err.h"

/* How many minute records the ring buffer holds. This is bounded by what
 * actually fits in the SPIFFS "storage" partition, not by a round number: the
 * on-disk file is 2 headers + CAPACITY * sizeof(record) bytes, and SPIFFS must
 * still keep free blocks for wear-levelling garbage collection. 30000 records
 * (840 kB) did not fit, so once the log filled up every write failed with
 * SPIFFS_ERR_FULL and the dashboard showed recurring write errors. 29000
 * (~20 days) leaves comfortable headroom. If this grows, re-check it against
 * the partition size with components/spiffs/spiffsgen.py. */
#define POWER_HISTORY_CAPACITY 29000u

/* Largest store the startup repair sorts in one RAM buffer (count * 28 B). The
 * buffer is additionally clamped to the free heap at run time (see
 * repair_keep_limit()); this value is only the upper bound. Kept low enough
 * that the buffer can fit next to the Wi-Fi stack on a no-PSRAM ESP32: a fixed
 * 4096-record buffer is 114 KiB, which no longer fits the ~89 KiB free heap and
 * made the repair give up (leaving a damaged ring that rejected every new
 * minute). */
#define POWER_HISTORY_REPAIR_RAM_LIMIT 2048u

#define POWER_HISTORY_PAGE_SIZE 128u

/* Largest in-ring splice a merge/restore may perform. Inserting a minute below
 * the local tail rewrites every newer record (shift_up_renumber) while holding
 * the history mutex, so an unbounded splice is O(ring): a backfill that keeps
 * merging minutes deep below the tail held the mutex for seconds per session on
 * a ~12k-record store, starved the writer queue and aborted mid-shift with EIO.
 * A minute whose insert position is further than this below the tail is dropped
 * instead (the gap stays, the ring stays sorted and the device stays live).
 * 512 records is ~1000 SPIFFS reads+writes, well under the reader timeout. */
#define POWER_HISTORY_MAX_SPLICE_RECORDS 512u

/* How long the live history writer may wait for the store lock before it has to
 * prove it is still alive (TWDT). The CSV import holds the mutex for an entire
 * batch while it splices minutes into the sorted ring; without this bound the
 * writer would block in xSemaphoreTake(portMAX_DELAY) for the whole import and
 * stop feeding the task watchdog -> a healthy restore looked like a stall and
 * rebooted the device. The bound is far under the TWDT timeout (120 s), so a
 * truly wedged writer is still caught, but a long import only delays, never
 * kills, the live writer. Records already taken from the queue are put back so
 * no live minute is lost. */
#define POWER_HISTORY_WRITE_LOCK_TIMEOUT_MS 30000u

/* While the CSV import holds the store lock it feeds the task watchdog every
 * POWER_HISTORY_IMPORT_FEED_EVERY imported records, so a long splice-heavy
 * restore proves liveness to the (now subscribed) import worker instead of
 * letting the live writer's watchdog trip. */
#define POWER_HISTORY_IMPORT_FEED_EVERY 8u

/* SPIFFS mount point and history file. Overridable so the reboot-persistence
 * host test can point the store at a scratch directory instead of the
 * device-only /powerlog mount. */
#ifndef POWER_HISTORY_MOUNT_PATH
#define POWER_HISTORY_MOUNT_PATH "/powerlog"
#endif
#ifndef POWER_HISTORY_FILE
#define POWER_HISTORY_FILE POWER_HISTORY_MOUNT_PATH "/quarters.bin"
#endif

/* The SPIFFS partition label holding the measurement store (partitions.csv).
 * Public so the OTA path in main.c can assert an update image never overlaps
 * it; that guard is what keeps an OTA from ever erasing the history. */
#ifndef POWER_HISTORY_PARTITION
#define POWER_HISTORY_PARTITION "storage"
#endif

/* On-disk record/header format version. v1 stored the slot generation in
 * `reserved`; v2 left `reserved` at 0; v3 uses `reason` to mark a minute the
 * sender could not measure (it was offline: restart/OTA/battery). Bumping the
 * version must not drop the stored history: power_history_migrate_record()
 * upgrades older records in place, and only versions outside [OLDEST, VERSION]
 * are rejected. */
#define POWER_HISTORY_VERSION 3u
#define POWER_HISTORY_OLDEST_SUPPORTED_VERSION 1u

/* A minute whose interval_start_utc is below this is not a real measurement:
 * 1704067200 == 2024-01-01T00:00:00Z, the same "is the clock valid" bound the
 * recorder uses. Without a wall clock the sender's bucket_start stays 0 (or the
 * 1970 epoch), and a record stamped 0 would sort before every real minute and
 * poison the time-ordered ring (dedupe, CSV paging, the backfill window). Such
 * records are rejected at ingestion instead. */
#define POWER_HISTORY_MIN_VALID_UTC 1704067200LL

/* Why a minute carries no live measurement. 0 is a normal measured minute (or
 * one merged live from the sender); anything else is a "boot marker": the
 * sender filled an offline window with a marker record instead of a value, so
 * the receiver can tell an expected outage apart from a real data loss. */
enum {
    POWER_HISTORY_REASON_NONE = 0,    /* measured (live) */
    POWER_HISTORY_REASON_UNKNOWN = 1, /* offline, cause not determinable */
    POWER_HISTORY_REASON_OTA = 2,     /* planned OTA reboot */
    POWER_HISTORY_REASON_CRASH = 3,   /* panic / watchdog reset */
    POWER_HISTORY_REASON_BROWNOUT = 4,/* battery / power loss */
    POWER_HISTORY_REASON_POWERON = 5, /* cold power-on */
    POWER_HISTORY_REASON_RESTART = 6, /* other deliberate restart */
};
#define POWER_HISTORY_REASON_COUNT 7u

typedef struct __attribute__((packed)) {
    uint32_t sequence;
    int64_t interval_start_utc;
    int32_t average_milliwatts;
    uint32_t sample_count;
    uint16_t format_version;
    uint8_t reason;   /* POWER_HISTORY_REASON_*; 0 = measured */
    uint8_t reserved;
    uint32_t checksum;
} power_history_record_t;

typedef struct {
    bool ready;       /* the store object is usable (queue/worker running) */
    bool persistent;  /* the SPIFFS file is open: data survives a reboot.
                       * `ready` alone is also true in the RAM-only fallback, so
                       * a caller that must not be misled (dashboard/diag) checks
                       * this instead. */
    uint32_t oldest_sequence;
    uint32_t latest_sequence;
    uint32_t record_count;
    uint32_t queue_drops;
    uint32_t write_errors;
    /* The stage ("shift", "splice-write", "append-write", "flush", "header")
     * and errno of the most recent persist failure; empty stage = write_errors
     * is only from the boot reset counter, not a live failure. */
    char last_persist_stage[24];
    int last_persist_errno;
    /* Write-amplification diagnostic: how many records the ring had to shift
     * (shift_up_renumber) because a merged minute fell before the local tail,
     * and how many persist attempts performed such a splice. A backfill that
     * pulls minutes older than the newest stored one rewrites every newer
     * record on SPIFFS, so a large splice_records/splice_batches ratio next to
     * a full partition is the signature of a GC-starved, thrashing store. */
    uint32_t splice_batches;
    uint32_t splice_records;
    /* Minutes a merge/restore refused to insert because the splice would have
     * exceeded POWER_HISTORY_MAX_SPLICE_RECORDS (too far below the tail). A
     * non-zero value next to a stalled cursor names a backfill that is asking
     * for minutes the ring can no longer take in order. */
    uint32_t splice_skipped;
    /* SPIFFS fill, so "is the partition nearly full" is visible in the
     * status/diag without a separate query. Updated live. */
    uint32_t storage_used_bytes;
    uint32_t storage_total_bytes;
    /* Physical length of quarters.bin (ftell on the open handle), so a
     * compaction that ftruncates a bloated ring is verifiable on-device. */
    int64_t storage_file_bytes;
} power_history_status_t;

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint16_t version;
    uint16_t reserved;
    uint32_t generation;
    uint32_t next_sequence;
    uint32_t record_count;
    uint32_t next_slot;
    uint32_t checksum;
} power_history_header_t;

/* Fill a header with the values a freshly created history file must carry.
 * Exposed (with the validator) so the boot-time header invariants can be
 * covered by host tests without touching SPIFFS. */
void power_history_make_fresh_header(power_history_header_t *header);
bool power_history_header_is_valid(const power_history_header_t *header);

esp_err_t power_history_init(void);

/* Reformat the persistent storage partition and recreate the history file with
 * fresh (empty) headers. Used to repair a ring whose file is physically
 * damaged (unreadable slots); the sender backfill re-imports the minute
 * history afterwards. The running writer and the queue are left intact, so
 * fresh measurements keep being recorded during and after the format.
 * Returns ESP_OK once the fresh headers are on disk. */
esp_err_t power_history_format(void);
/* Data-preserving file rebuild: drop quarters.bin (releasing SPIFFS pages)
 * and rewrite it compactly from an in-RAM copy of the live records. Unlike
 * format() it never touches the partition table or erases the filesystem and
 * keeps every stored minute; it exists because SPIFFS_ftruncate on esp-idf
 * v6.1 only shortens the logical file length without marking the cropped
 * object-index/data pages as deleted, so 'used' stays at the old full size and
 * the GC (which only reaps deleted pages) reclaims nothing. Executing this
 * once re-persists the ring at its true compact size and makes the freed
 * blocks allocatable again. */
esp_err_t power_history_rebuild_file(void);
const char *power_history_rebuild_error_detail(void);
const char *power_history_rebuild_pre_gc_detail(void);

bool power_history_enqueue(const power_history_record_t *record);

/* Quiesce the live/backfill producers while a CSV restore is streaming. With
 * the flag set, power_history_enqueue() (the live minute path and the
 * sender-backfill merge) refuses new records until the restore finishes, so the
 * ring is written exclusively by power_history_import_sorted() during the
 * build-back. Minutes refused here are not lost: the sender still holds them
 * and the backfill pulls them after the restore, once the flag is cleared. */
void power_history_set_restore_active(bool active);
bool power_history_restore_active(void);

/* Observer for records that were just persisted (newly placed, not a duplicate).
 * Called from the history writer while it holds the store lock, once per record
 * a committed batch actually stored. The running energy totals use it to fold
 * each stored minute exactly once, including backfilled (older) minutes, without
 * re-reading the ring. Kept out of power_history.c's own logic: NULL is a no-op.
 * The callback must not block (it runs inside the writer). */
typedef void (*power_history_store_observer_t)(void *ctx,
                                               const power_history_record_t *record);
void power_history_set_store_observer(power_history_store_observer_t observer,
                                      void *ctx);

/* Merge minute records pulled from the sender (backfill). Each record is
 * validated/migrated first; corrupt or unsupported entries are skipped. A valid
 * record is enqueued only when it is new for the receiver: either its sequence
 * is ahead of the local tail, or (when the sender's sequence counter is ahead
 * because the receiver restarted) its minute is later than the newest local
 * minute. That second rule prevents duplicating already-recorded minutes after
 * a receiver reboot. Sets *merged_out to the number of records taken. */
esp_err_t power_history_merge(const power_history_record_t *records, size_t count,
                              size_t *merged_out);

/* Bulk import for the CSV restore ("lost data back from a backup"). Unlike
 * power_history_merge(), which enqueues for the worker, this writes in one pass
 * under the store mutex and inserts every record at its time-ordered position,
 * so the ring stays sorted by minute (and by sequence) no matter where the
 * uploaded minutes fall relative to the local tail. That keeps the
 * binary-search dedupe and the CSV export correct even when the local ring was
 * left out of order by an older firmware (see repair_ring_if_needed, which runs
 * once at init).
 *
 * `records` need not be sorted and carry no sequence (0); the store assigns
 * sequence/format/checksum. A record whose minute is already stored is skipped
 * as a duplicate, and a record that would evict a newer minute from a full ring
 * is skipped so live data is never overwritten. *imported_out / *skipped_out
 * report the counts. */
esp_err_t power_history_import_sorted(const power_history_record_t *records,
                                      size_t count, size_t *imported_out,
                                      size_t *skipped_out);

/* Repair the ring once (sort by minute, drop duplicate minutes, renumber
 * sequences). Runs in its own low-priority background task shortly after
 * boot; callers that want a synchronous pass (tests, the console) may call it
 * directly. It never blocks the boot: a damaged/full SPIFFS store can make a
 * single lseek hang for minutes, so this runs only when HTTP/OTA/telemetry
 * are already up, yields to the scheduler regularly, and the too-large-store
 * case keeps only the most recent records instead of sorting in place on
 * disk. Returns ESP_OK when the ring is left sorted and duplicate-free, or
 * when there was nothing to repair. */
esp_err_t power_history_repair_ring(void);

/* Auto-reclaim decision for the boot maintenance: true when the ring file is
 * bloated (ghost pages) AND the partition fill is high or the last persist
 * failed with ENOSPC -- the early signs of the ENOSPC ring stall. Pure and
 * host-testable. */
bool power_history_rebuild_needed(bool file_bloated, uint32_t used, uint32_t total,
                                  int last_persist_errno);

/* Boot maintenance: data-preserving rebuild of a bloated/degraded store. Never
 * formats and never drops stored minutes. Called by the background repair task. */
void power_history_auto_reclaim_if_degraded(void);

/* Records the startup repair may hold in one RAM buffer for a given largest
 * free heap block: the compile-time upper bound (POWER_HISTORY_REPAIR_RAM_LIMIT)
 * clamped to (block - POWER_HISTORY_REPAIR_HEAP_HEADROOM). Pure, so the host
 * test can drive the shrink path with any heap size. */
uint32_t power_history_repair_keep_limit_for(size_t largest_free_block,
                                             uint32_t upper);

#ifdef POWER_HISTORY_TEST_HOOKS
/* Test-only: set the store metadata without SPIFFS so the merge decision can be
 * exercised on the host (the firmware never calls this). */
void power_history_test_set_status(uint32_t oldest_sequence, uint32_t latest_sequence,
                                   uint32_t record_count);

/* Test-only: inject/read the last persist-failure errno so the host test can
 * drive the auto-reclaim decision without a real ENOSPC. */
void power_history_test_set_last_persist_failure(int errnum);
int power_history_test_last_persist_errno(void);

/* Test-only: inject the SPIFFS fill counters read by the auto-reclaim. */
void power_history_test_set_spiffs_fill(uint32_t used, uint32_t total);
#endif

/* Upgrade an on-disk record to the current format in place, so a format-version
 * bump does not drop the stored history. Returns true for records that are
 * usable afterwards (native OR migrated), false for unsupported versions and
 * for records whose CRC does not match (kept strict across versions — only the
 * storage format changed, the checksum algorithm did not). Recomputes the
 * checksum after a migration because a migration changes the fields the CRC
 * covers. Idempotent for the current version. Exposed for host tests. */
bool power_history_migrate_record(power_history_record_t *record);

/* Machine token for a record reason ("none", "unknown", "ota", "crash",
 * "brownout", "poweron", "restart"). Used by the CSV export and the JSON. */
const char *power_history_reason_token(uint8_t reason);

/* Map an esp_reset_reason_t value (ESP-IDF numbering) plus the "planned OTA
 * reboot" flag to a POWER_HISTORY_REASON_*. Pure, so the boot-marker decision is
 * host-testable without ESP-IDF. */
uint8_t power_history_reason_from_reset(int reset_reason, bool deliberate_ota);

/* Summary of a minute window for the "is anything really lost?" answer. */
typedef struct {
    uint32_t total;      /* minutes in [from_utc, to_utc) */
    uint32_t present;    /* a record exists (measured or boot marker) */
    uint32_t missing;    /* no record at all -> real loss */
    uint32_t expected;   /* present AND reason != 0 (offline/OTA/crash/battery) */
    uint32_t measured;   /* present AND reason == 0 */
    uint32_t reasons[POWER_HISTORY_REASON_COUNT];
} power_history_gap_summary_t;

/* Fill *summary for the minutes in [from_utc, to_utc) (both rounded down to a
 * whole minute). Missing minutes are the only real loss; "expected" minutes are
 * boot markers the sender wrote for an offline window. */
esp_err_t power_history_summarize_window(int64_t from_utc, int64_t to_utc,
                                         power_history_gap_summary_t *summary);
esp_err_t power_history_read(uint32_t after_sequence, uint32_t recent_count,
                             power_history_record_t *records, size_t capacity,
                             size_t *record_count, power_history_status_t *status,
                             bool *overflow);
/* Page read for the ESP-NOW history backfill: return up to max_records records
 * with `sequence > after_sequence` whose `interval_start_utc` lies in
 * [from_utc, to_utc). Records are ordered by time, so the caller pages forward
 * by passing the last returned sequence. `*more` is set while further matching
 * records remain. Unlike power_history_read() it applies no recent_count/oldest
 * clamp, so an explicit server-side window is honoured exactly. */
esp_err_t power_history_read_window(int64_t from_utc, int64_t to_utc,
                                    uint32_t after_sequence, uint32_t max_records,
                                    power_history_record_t *records, size_t capacity,
                                    size_t *record_count, power_history_status_t *status,
                                    bool *more);
/* Time-ordered page read for a full-store sync: up to max_records records with
 * interval_start_utc > after_utc (oldest first). Paging forward by the last
 * returned minute walks the whole ring, including the oldest record that
 * power_history_read_window() cannot reach with a zero time cursor. `*more` is
 * set while further records follow. Records are validated/migrated on the way
 * out; corrupt entries are skipped. */
esp_err_t power_history_read_after(int64_t after_utc, uint32_t max_records,
                                   power_history_record_t *records, size_t capacity,
                                   size_t *record_count, power_history_status_t *status,
                                   bool *more);
/* True when a valid minute with that interval_start_utc is already stored.
 * Backs the full-store sync's per-minute dedupe so the receiver never merges a
 * minute it already holds. Binary search, so it stays cheap on a full store. */
bool power_history_has_minute(int64_t interval_start_utc);

/* Real stored time range (oldest/latest record minute). Used to report the
 * sender's true data horizon over ESP-NOW, so the receiver can tell whether it
 * has caught up instead of comparing against a synthetic "now" bound. Returns
 * false (and leaves both at 0) while the store is not ready or empty. */
bool power_history_time_range(int64_t *oldest_utc, int64_t *latest_utc);
/* True when the record's minute interval falls inside [from_utc, to_utc). The
 * record is validated (and migrated in a local copy) first, so corrupt or
 * unsupported entries are rejected. Exposed so the backfill window filter is
 * host-testable without SPIFFS. */
bool power_history_record_in_window(const power_history_record_t *record,
                                    int64_t from_utc, int64_t to_utc);
/* Single-Pass-Aggregation: iteriert alle gespeicherten Saetze genau einmal und
 * mittelt sie in feste Zeit-Buckets. Vermeidet O(n^2)-Paging bei vollem
 * Speicher (29000 Saetze). count != 0 markiert belegte Buckets. */
esp_err_t power_history_aggregate(int64_t window_start_utc, int64_t bucket_seconds,
                                  double *sum_w, uint32_t *count, int64_t *bucket_start_ms,
                                  size_t bucket_count, power_history_status_t *status);

/* Reine, hardwareunabhaengige Aggregations-Helfer (ohne NVS/SPIFFS/FreeRTOS),
 * damit dieselbe Logik auf dem Host getestet werden kann. */
void power_history_aggregate_init(int64_t window_start_utc, int64_t bucket_seconds,
                                  double *sum_w, uint32_t *count,
                                  int64_t *bucket_start_ms, size_t bucket_count);
esp_err_t power_history_aggregate_core(int64_t window_start_utc,
                                       int64_t bucket_seconds,
                                       const power_history_record_t *records,
                                       size_t record_count, double *sum_w,
                                       uint32_t *count, size_t bucket_count);
void power_history_get_status(power_history_status_t *status);
