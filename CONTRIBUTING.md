# Contributing

Thanks for your interest. This repository contains **embedded firmware** that
runs on real hardware in a live installation. Please follow the rules below.

## Principles

1. **Never break a device.** A firmware change must never leave a device
   unreachable or unbootable. Flashing an image is a safety-relevant operation:
   see the OTA / rollback rules in `AGENTS.md` and the firmware-safety notes.
2. **Build in CI, not locally.** The Firmware build uses the official ESP-IDF
   container (`espressif/idf:v6.1`) and runs in GitHub Actions
   (`.github/workflows/esp-idf-build.yml`). Use `tools/build.sh` only on a host
   with Docker; do not introduce host-specific build hacks.
3. **Host tests are mandatory** for pure logic: `./test/run_host_tests.sh`
   covers the SML parser, power history, backfill/dedupe, adaptive sleep
   controller, link fallback, boot/rollback policy and web guard.
4. **No secrets.** No WiFi keys, MQTT credentials, private IPs, chat
   transcripts, NVS dumps or production logs — even in comments or examples.
5. **Respect the flash budget and partitions.** `partitions.csv` (two OTA
   slots, fixed `storage` at `0x320000`, 4 MB flash) is a safety boundary;
   changing it requires explicit review. Never erase the `storage` partition.
6. **Honest documentation.** Keep `AGENTS.md`, `README.md` and `docs/` in sync
   with what the code actually does.

## Workflow

1. Describe the intent in an issue before larger changes.
2. Create a branch, commit in small logical steps.
3. Run the host tests and the CI checks before pushing.
4. Open a pull request; reference the evidence (test output, build run).

## Definition of Done

- [ ] Host tests pass (`./test/run_host_tests.sh`).
- [ ] CI build is green for every affected role (`sender`, `receiver`,
      `receiver-apoff`, `receiver-c6`, `receiver-c6-apoff`).
- [ ] No secrets or private data introduced.
- [ ] Documentation (`README.md` / `AGENTS.md`) updated if behaviour changed.