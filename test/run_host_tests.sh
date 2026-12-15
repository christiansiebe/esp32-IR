#!/usr/bin/env bash
# Build and run the host tests for the power-history aggregation helpers.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"

cc="${CC:-gcc}"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

"$cc" -std=c11 -Wall -Wextra -O2 \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_power_history.c" \
    -lm -o "$out/test_power_history"

"$out/test_power_history"

"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/web_console.c" \
    "$here/test_web_console.c" \
    -o "$out/test_web_console"

"$out/test_web_console"

"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/crash_journal.c" \
    "$here/test_crash_journal.c" \
    -o "$out/test_crash_journal"

"$out/test_crash_journal"

# Reboot-persistence: drives the real init/write/status cycle against a scratch
# file and simulates a reboot with a fresh process. The mount point and history
# file are redirected into the temp build dir (no /powerlog on the host).
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_reboot_persistence.c" \
    -lm -o "$out/test_reboot_persistence"

"$out/test_reboot_persistence"

# History compaction: proves power_history_repair_ring() shrinks an
# over-large history file back to the minimum the live records need (a file that
# was written up to the physical ring capacity but holds only a few thousand
# minutes makes SPIFFS run out of GC room -> ENOSPC on every shift). Same scratch
# mount as the reboot-persistence test.
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_history_compaction.c" \
    -lm -o "$out/test_history_compaction"

"$out/test_history_compaction"

# History file rebuild: proves power_history_rebuild_file() drops quarters.bin
# and rewrites it compactly from the live records, keeping every minute. This
# is the data-preserving fix for SPIFFS_ftruncate-only-shortens-the-length
# (esp-idf v6.1), i.e. "file shrinks but SPIFFS used stays flat". Same scratch
# mount as the compaction test.
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_history_rebuild.c" \
    -lm -o "$out/test_history_rebuild"

"$out/test_history_rebuild"

# History auto-reclaim: proves the boot maintenance rebuilds a bloated/degraded
# store (ghost-page bloat -> ENOSPC ring stall) only when it should, keeps every
# stored minute and resets the ENOSPC telemetry on success. POWER_HISTORY_TEST_HOOKS
# compiles the test-only errno/fill injectors into power_history.c.
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_TEST_HOOKS \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_history_auto_reclaim.c" \
    -lm -o "$out/test_history_auto_reclaim"

"$out/test_history_auto_reclaim"

# Storage recovery: proves the background repair brings a RAM-only store back to
# a persistent one (formatting as the last resort) when the history file cannot
# be opened. The obstacle is a directory at the file path (fopen fails on it),
# removed before the repair retry. Scratch mount point under the build tmp dir.
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog-recovery\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_storage_recovery.c" \
    -lm -o "$out/test_storage_recovery"

"$out/test_storage_recovery"

# Post-OTA rollback decision (receiver). Pure, host-testable logic: replays boot
# scenarios tick by tick and asserts confirm / rollback / nothing. No ESP-IDF;
# the production glue (boot_confirm.c) that calls the OTA API is not part of the
# host build (hardware verification still open).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/boot_policy.c" \
    "$here/test_boot_policy.c" \
    -o "$out/test_boot_policy"

"$out/test_boot_policy"

# Recovery-button gesture (receiver): the pure timing logic that turns a held
# BOOT button into a forced rollback. Replays press patterns tick by tick; the
# GPIO read and the OTA call live in recovery_start.c, which is not host-built.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/recovery_button.c" \
    "$here/test_recovery_button.c" \
    -o "$out/test_recovery_button"

"$out/test_recovery_button"

# The trigger half: the real boot_confirm.c glue (with test hooks) must actually
# perform the rollback for every failure scenario — the link that was missing.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -DBOOT_CONFIRM_TEST_HOOKS \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/boot_policy.c" \
    "$repo/main/boot_confirm.c" \
    "$here/test_boot_confirm_trigger.c" \
    -o "$out/test_boot_confirm_trigger"

"$out/test_boot_confirm_trigger"

# Sender half: the same boot_confirm.c glue, but compiled with the sender role
# so the sender path (ready_ok instead of dashboard_ok) is exercised and the
# side effects (confirm / rollback) are asserted on the host.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -DBOOT_CONFIRM_TEST_HOOKS \
    -DCONFIG_ESPNOW_ROLE_SENDER \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/boot_policy.c" \
    "$repo/main/boot_confirm.c" \
    "$here/test_boot_confirm_sender.c" \
    -o "$out/test_boot_confirm_sender"

"$out/test_boot_confirm_sender"

# JSON string escaper: the sender-diagnostics JSON interpolates free-form event
# texts, so a stray control character must not break the payload the browser
# parses ("bad control character in string literal").
"$cc" -std=c11 -Wall -Wextra -O2 \
    -I"$repo/main" \
    "$repo/main/json_escape.c" \
    "$here/test_json_escape.c" \
    -o "$out/test_json_escape"

"$out/test_json_escape"

# Pure MQTT topic / Home Assistant discovery builders (no esp-mqtt): the string
# layout is what breaks silently, so it is host-tested like boot_policy.c.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/mqtt_topics.c" \
    "$here/test_mqtt_topics.c" \
    -o "$out/test_mqtt_topics"

"$out/test_mqtt_topics"

# MQTT bridge payload builders + the Home Assistant discovery entities (live
# power and the two cumulative energy counters). Pure C: the state strings and
# the discovery JSON are what silently break HA (a JSON state without a
# value_template reads as "unknown"; a wrong unit breaks statistics).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/mqtt_topics.c" \
    "$repo/main/mqtt_publish.c" \
    "$here/test_mqtt_bridge.c" \
    -lm -o "$out/test_mqtt_bridge"

"$out/test_mqtt_bridge"

# MQTT reboot/service event payload (no esp-mqtt): the retained reset-reason
# message Home Assistant parses. Reuses the crash-journal reason mapping and the
# JSON escaper, so it is host-tested together with them.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/mqtt_events.c" \
    "$repo/main/crash_journal.c" \
    "$repo/main/json_escape.c" \
    "$here/test_mqtt_events.c" \
    -o "$out/test_mqtt_events"

"$out/test_mqtt_events"

# MQTT remote command channel: chunk reassembly (esp-mqtt can split a payload
# across MQTT_EVENT_DATA events) and the JSON result payload.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/mqtt_cmd.c" \
    "$repo/main/json_escape.c" \
    "$here/test_mqtt_cmd.c" \
    -o "$out/test_mqtt_cmd"

"$out/test_mqtt_cmd"

# Sender-side batching ring + backfill arithmetic (no radio): batching,
# oldest-eviction and the gap count the receiver reconciles against.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" -I"$repo/components/sml_transport/include" \
    "$repo/main/tx_batch.c" \
    "$here/test_tx_batch.c" \
    -o "$out/test_tx_batch"

"$out/test_tx_batch"

# Receiver burst-locked wake window (main/burst_lock.c). Pure C: burst
# detection, period learning, the wake prediction and the re-learn fallback.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/burst_lock.c" \
    "$here/test_burst_lock.c" \
    -o "$out/test_burst_lock"

"$out/test_burst_lock"

# Receiver application-level ACK (sml_transport_ack_t): the header-only
# build/parse pair the sender waits on and the receiver sends. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/components/sml_transport/include" \
    "$here/test_sml_transport_ack.c" \
    -o "$out/test_sml_transport_ack"

"$out/test_sml_transport_ack"

# Adaptive sender light-sleep window (main/uart_sleep_window.h). Pure C: the
# min-gap cap and the back-off must never let the window clip a telegram.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$here/test_uart_sleep_window.c" \
    -o "$out/test_uart_sleep_window"

"$out/test_uart_sleep_window"

# Timing simulation: the adaptive controller driven against a synthetic SML
# read head, modelling the APB-clock stop on light sleep (a telegram that
# arrives mid-sleep loses its leading bytes). Proves settling, the longer-sleep
# optimum, and that a sudden speed-up costs only a bounded number of telegrams.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$here/test_uart_sleep_sim.c" \
    -o "$out/test_uart_sleep_sim"

"$out/test_uart_sleep_sim"

# Failure question for the sleep controller: when the window is wrong, where
# does the loss end up? Drives the controller against a synthetic read head and
# shows that transient clipping never empties a minute (recoverable) while a
# persistently jammed head does (real loss, not repairable by backfill).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$here/test_sleep_misbehavior.c" \
    -o "$out/test_sleep_misbehavior"

"$out/test_sleep_misbehavior"

# Sender sleep-state announcement: drives the real uart_sleep_maybe_sleep_idf()
# glue against stubbed IDF calls. Pins the fix that the awake announcement
# (state=0) must follow every announced sleep, even when the CPU never actually
# parked (slept_ms == 0) - otherwise the receiver stays on "sleeping" forever.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DCONFIG_ESPNOW_SENDER_LIGHT_SLEEP=1 \
    -DCONFIG_ESPNOW_CPU_MAX_MHZ=240 \
    -DCONFIG_ESPNOW_SENDER_ESPNOW_POWER_SAVE=1 \
    -DCONFIG_ESPNOW_SENDER_ESPNOW_WAKE_INTERVAL_MS=100 \
    -DCONFIG_ESPNOW_SENDER_ESPNOW_WAKE_WINDOW_MS=70 \
    -DSOC_LIGHT_SLEEP_SUPPORTED=1 \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/uart_sleep_window.c" \
    "$here/test_sleep_announce.c" \
    -o "$out/test_sleep_announce"

"$out/test_sleep_announce"

# Link fallback: the peer-silence decision that returns a device to its proven
# mode. Pure C; the transition must be grace-bounded (no flapping across the
# recovery window), re-arm after the peer answers (repeatable self-heal) and
# rate-limit the sender reboot backstop.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/link_fallback.c" \
    "$here/test_link_fallback.c" \
    -o "$out/test_link_fallback"

"$out/test_link_fallback"

# Modem-sleep fault watchdog: a storm of STA disconnects while a PS mode is in
# force must drop to the proven mode (sticky), an intentional reconnect must not
# count, and a stable association must clear the count. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/ps_fallback.c" \
    "$here/test_ps_fallback.c" \
    -o "$out/test_ps_fallback"

"$out/test_ps_fallback"

# Adaptive modem-sleep ladder: start frugal (ps max), step a rung down when a
# window loses too many ESP-NOW frames, climb back after a run of clean windows,
# never below the floor or above the start. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/ps_ladder.c" \
    "$here/test_ps_ladder.c" \
    -o "$out/test_ps_ladder"

"$out/test_ps_ladder"

# Sticky BSSID pin with fail-open: take a pin on the first association, hold it
# across reconnects (so the mesh cannot drag the channel-bound ESP-NOW peers to
# another channel), and release it once the pinned BSSID has been gone for the
# fail-open window so the receiver can never wedge itself offline. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/bssid_pin.c" \
    "$here/test_bssid_pin.c" \
    -o "$out/test_bssid_pin"

"$out/test_bssid_pin"

# Sender parser stall recovery: a wedged SML parser (bytes arriving, no telegram
# finalised) must be reset by a timer armed by the first byte of the capture, not
# by a telegram - the old rule left a wedge on the first telegram of a boot
# permanent, which is the live "sender delivers no values" bug. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/uart_recovery.c" \
    "$here/test_uart_recovery.c" \
    -o "$out/test_uart_recovery"

"$out/test_uart_recovery"

# Receiver-side backfill merge bookkeeping (window/presence/dedupe). Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/history_backfill.c" \
    "$here/test_history_backfill.c" \
    -o "$out/test_history_backfill"

"$out/test_history_backfill"

# End-to-end sync session with a mock sender: full mirror, resume after a
# simulated link drop, and dedupe against the receiver's own data.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/history_sync.c" \
    "$repo/main/history_backfill.c" \
    "$here/test_history_sync.c" \
    -o "$out/test_history_sync"

"$out/test_history_sync"

# Stress simulation: a large sender ring pulled over many adverse sessions
# (random link drops + store pressure). Must converge to an exact mirror with no
# lost minute, no duplicate, and a cursor that never skips data.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/history_sync.c" \
    "$repo/main/history_backfill.c" \
    "$here/test_stress_history_sync.c" \
    -o "$out/test_stress_history_sync"

"$out/test_stress_history_sync"

# The store-side half of the backfill: power_history_merge() must validate and
# persist pulled records and reject corrupt ones. Same plain-file fallback as
# the reboot-persistence test (scratch mount under the temp build dir).
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog-merge\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_history_backfill_merge.c" \
    -lm -o "$out/test_history_backfill_merge"

"$out/test_history_backfill_merge"

# Boot-marker exchange: proves a marker minute persists with its reason, crosses
# the backfill merge intact and idempotently, and that the window summary counts
# only minutes with no record at all as real loss.
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog-marker\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_boot_marker_exchange.c" \
    -lm -o "$out/test_boot_marker_exchange"

"$out/test_boot_marker_exchange"

# CSV restore parser (receiver "restore from backup" upload): must accept exactly
# what /api/power-history.csv exports and reject what it cannot trust. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$repo/main/history_csv_import.c" \
    "$here/test_history_csv_import.c" \
    -lm -o "$out/test_history_csv_import"

"$out/test_history_csv_import"

# Streaming accumulator for the CSV restore upload: partial lines across reads,
# the optional header, sorted 64-row batches, the unsorted hint and the abort on
# a rejected batch. Pure C (no store), so the offload path's core is host-tested.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$repo/main/history_csv_import.c" \
    "$repo/main/history_upload.c" \
    "$here/test_history_upload.c" \
    -lm -o "$out/test_history_upload"

"$out/test_history_upload"

# The store-side half of the CSV restore: power_history_import_sorted() appends
# a backup, dedupes existing minutes (keeping live values) and stays readable.
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog-csv\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_history_csv_import_store.c" \
    -lm -o "$out/test_history_csv_import_store"

"$out/test_history_csv_import_store"

# Ring repair + backup upload: an already-scrambled store (older firmware left
# the ring out of order) is repaired at init, and a CSV-restore upload inserts
# the missing minutes in time order without duplicating live ones.
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog-repair\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_history_ring_repair.c" \
    -lm -o "$out/test_history_ring_repair"

"$out/test_history_ring_repair"
# Full ring (29000) unsorted + duplicates -> forces the in-place disk sort.
"$out/test_history_ring_repair" full
# Readable-but-unsorted is not required: one corrupt slot must still repair.
"$out/test_history_ring_repair" corrupt

# Full ring (29000) + an OLDER backfill merge: the older minute must not evict
# the newest one and must not unsort the ring. Own binary (init runs once).
"$cc" -std=c11 -Wall -Wextra -O2 -pthread \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DPOWER_HISTORY_MOUNT_PATH="\"$out/powerlog-fullbackfill\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/power_history.c" \
    "$here/test_history_full_ring_backfill.c" \
    -lm -o "$out/test_history_full_ring_backfill"

"$out/test_history_full_ring_backfill"

# Last known wall clock: the record/clock math plus the real NVS store driven
# through a file-backed NVS shim. A forked "reboot" proves the clock is seeded
# from the store and keeps advancing, so bucket_start is never 0 after a boot
# without a fresh SNTP/ESP-NOW sync.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DWALL_CLOCK_TEST_DIR="\"$out/wallclock\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/wall_clock.c" \
    "$repo/main/wall_clock_store.c" \
    "$here/test_wall_clock.c" \
    -o "$out/test_wall_clock"

"$out/test_wall_clock"

# Day/month running energy totals: the pure accumulator (day/month split,
# rollover, boot-marker exclusion, ring eviction, calendar math) plus the real
# NVS store driven through a file-backed NVS shim. A forked "reboot" proves the
# totals survive a reset.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -D_GNU_SOURCE -D_DEFAULT_SOURCE \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DENERGY_TOTALS_TEST_DIR="\"$out/energy\"" \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/energy_totals.c" \
    "$repo/main/energy_totals_store.c" \
    "$here/test_energy_totals.c" \
    -lm -o "$out/test_energy_totals"

"$out/test_energy_totals"

python3 "$here/test_ha_stats.py"
python3 "$here/test_ws_min.py"
python3 "$here/test_ws_client.py"
python3 "$here/check_dashboard_js.py"

# Brother HL-3040CN print-server health: the pure mapping from probe signals to
# the blank-page cause (used by remote-shell/ha/brother-hl3040cn/diagnose_print.sh).
python3 "$repo/remote-shell/ha/test_print_health.py"

# Firmware version: must always resolve to a non-empty string, so the dashboard
# and the diagnostics can identify the running build (CMake writes
# main/build_version.h; host builds fall back to PROJECT_VER / "unknown").
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/version.c" \
    "$here/test_version.c" \
    -o "$out/test_version"

"$out/test_version"

# Web-health guard policy: restart-on-silence escalation and, crucially, that
# the guard stays passive until the self-probe has proven itself once (a build
# without the loopback path must not reboot a healthy device).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/web_guard.c" \
    "$here/test_web_guard.c" \
    -o "$out/test_web_guard"

"$out/test_web_guard"

# Global liveness watchdog: the staged escalation that reboots a device whose
# workers have all stalled (the "refuses service" backstop).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/liveness_guard.c" \
    "$here/test_liveness_guard.c" \
    -o "$out/test_liveness_guard"

"$out/test_liveness_guard"

# Task-watchdog policy: which workers subscribe in which role, and that the
# configured timeout covers the longest legitimate blocking interval of every
# subscribed worker (a healthy idle worker must not trip; a stalled one must).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/task_wdt_policy.c" \
    "$here/test_task_wdt_policy.c" \
    -o "$out/test_task_wdt_policy"

"$out/test_task_wdt_policy"

# Receiver health/watchdog policy: the self-heal reboot decision (stale meter
# data / low heap) must be exact - grace window, staleness limit, heap floor and
# the latch. Pure C; the IDF glue (health_task.c) only performs the reboot.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/health_policy.c" \
    "$here/test_health_policy.c" \
    -o "$out/test_health_policy"

"$out/test_health_policy"

# OTA safety policy: the update slot must never overlap the storage partition,
# and a pull-OTA URL must be https. Pure, driven with the real partitions.csv
# addresses so the guard that protects the measurement history is covered.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/ota_policy.c" \
    "$here/test_ota_policy.c" \
    -o "$out/test_ota_policy"

"$out/test_ota_policy"

# Runtime test knobs behind the console's `set` / `reset-config`: clamping and
# rejection must be exact so a bench run never silently changes the CPU ceiling
# or the light-sleep flag. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/runtime_config.c" \
    "$here/test_runtime_config.c" \
    -o "$out/test_runtime_config"

"$out/test_runtime_config"

# Same knobs, but built as the USB Serial/JTAG-console target (ESP32-C6):
# light sleep must be refused so the /dev/ttyACM* console can never be lost.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DCONFIG_ESP_CONSOLE_USB_SERIAL_JTAG=1 \
    -I"$repo/main" \
    "$repo/main/runtime_config.c" \
    "$here/test_runtime_config_usb_console.c" \
    -o "$out/test_runtime_config_usb_console"

"$out/test_runtime_config_usb_console"

# Same USB Serial/JTAG-console target, but with the IDF connection monitor
# (CONFIG_USJ_NO_AUTO_LS_ON_CONNECTION) that the C6 receiver runs: the port is
# protected, so light sleep becomes allowed and `set sleep on` works again.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DCONFIG_ESP_CONSOLE_USB_SERIAL_JTAG=1 \
    -DCONFIG_USJ_NO_AUTO_LS_ON_CONNECTION=1 \
    -I"$repo/main" \
    "$repo/main/runtime_config.c" \
    "$here/test_runtime_config_usb_connected.c" \
    -o "$out/test_runtime_config_usb_connected"

"$out/test_runtime_config_usb_connected"

# WLAN/MQTT configuration validators behind `set wifi-*` / `set mqtt-*`: a bad
# SSID/URI/prefix must be rejected before it reaches NVS or the driver. Pure C.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/net_config.c" \
    "$here/test_net_config.c" \
    -o "$out/test_net_config"

"$out/test_net_config"
# Same knobs, but built as the ESP32-C6 *receiver*: the default must be the
# measured loss-free power-saving combo (station PS off + ESP-NOW wake window
# 20/15), not WIFI_PS_MIN_MODEM which loses ~90% of the telegrams.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DCONFIG_IDF_TARGET_ESP32C6=1 \
    -I"$repo/main" \
    "$repo/main/runtime_config.c" \
    "$here/test_runtime_config_c6_defaults.c" \
    -o "$out/test_runtime_config_c6_defaults"

"$out/test_runtime_config_c6_defaults"

# Same C6 receiver defaults, but built as the apoff variant (station-only): the
# SoftAP must default off. Same source, CONFIG_ESPNOW_RECEIVER_DISABLE_AP=1.
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -DCONFIG_IDF_TARGET_ESP32C6=1 \
    -DCONFIG_ESPNOW_RECEIVER_DISABLE_AP=1 \
    -I"$repo/main" \
    "$repo/main/runtime_config.c" \
    "$here/test_runtime_config_c6_defaults.c" \
    -o "$out/test_runtime_config_c6_defaults_apoff"

"$out/test_runtime_config_c6_defaults_apoff"

# Parser robustness runs under AddressSanitizer so buffer overruns in the
# vendored SML parser fail the build instead of corrupting the sender at runtime.
cxx="${CXX:-g++}"
"$cxx" -std=c++17 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
    -I"$repo/components/sml_parser/src" \
    -I"$repo/components/sml_parser/include" \
    -I"$repo/components/sml_transport/include" \
    "$repo/components/sml_parser/src/sml.cpp" \
    "$repo/components/sml_parser/src/sml_adapter.cpp" \
    "$here/test_sml_parser.cpp" \
    -o "$out/test_sml_parser"

ASAN_OPTIONS=detect_leaks=1 "$out/test_sml_parser"

# Golden decode: a real eHZ telegram must be decoded to its exact OBIS values,
# and a flipped byte must be rejected as a checksum error. Locks the parser's
# byte-level output against silent regressions.
"$cxx" -std=c++17 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
    -I"$repo/components/sml_parser/src" \
    -I"$repo/test" \
    "$repo/components/sml_parser/src/sml.cpp" \
    "$here/test_sml_parser_golden.cpp" \
    -o "$out/test_sml_parser_golden"

ASAN_OPTIONS=detect_leaks=0 "$out/test_sml_parser_golden"

# The console's `test sml` self-test must reach PASS on a healthy parser; this
# locks the device-facing verdict (same fixture and values) as well.
"$cxx" -std=c++17 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
    -I"$repo/components/sml_parser/src" \
    -I"$repo/components/sml_parser/include" \
    -I"$repo/components/sml_transport/include" \
    "$repo/components/sml_parser/src/sml.cpp" \
    "$repo/components/sml_parser/src/sml_selftest.cpp" \
    "$here/test_sml_selftest.cpp" \
    -o "$out/test_sml_selftest"

ASAN_OPTIONS=detect_leaks=0 "$out/test_sml_selftest"

# Stability / fault-injection harness for the power-history logic (ASan+UBSan):
# corrupted, truncated, adversarial and boundary inputs must never crash or be
# accepted as consistent records.
"$here/stability/run_stability.sh"

# Virtual link simulator: drives the real history_sync_run() against a scripted
# sender and a lossy ESP-NOW link, so backfill changes can be validated on the
# host before flashing. Asserts a clean mirror, a resume after a link drop with
# no lost/duplicated minute, and caught_up against the sender's real horizon
# (the regression where a synthetic latest_utc pinned the receiver to a 10 s
# poll).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$here/host/include" \
    -I"$repo/main" \
    "$repo/main/history_sync.c" \
    "$repo/main/history_backfill.c" \
    "$here/test_virtual_day.c" \
    -o "$out/test_virtual_day"

"$out/test_virtual_day"

# RWDT backstop tick arithmetic (pure): the hardware reset cannot be driven on
# the host, but the millisecond -> stage-0 tick conversion must never shorten
# the requested timeout (the implicit multiplier would otherwise fire early).
"$cc" -std=c11 -Wall -Wextra -O2 \
    -Wno-unused-variable -Wno-unused-const-variable \
    -I"$repo/main" \
    "$repo/main/rwdt_policy.c" \
    "$here/test_rwdt_policy.c" \
    -o "$out/test_rwdt_policy"

"$out/test_rwdt_policy"

