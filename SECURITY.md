# Security Policy

## Responsible disclosure

This repository drives **real hardware in a live installation**. Please report
security-relevant findings (firmware weaknesses, unsafe build paths,
inconsistent security boundaries documented in `AGENTS.md`) **privately** — do
not publish details in public issues while the affected part has not been
updated.

Contact path: private GitHub upload to the owner (Repository settings →
Security Advisories) or a direct message to the operator.

## What applies here

- **Never commit secrets.** No WiFi keys, MQTT credentials, API keys, private
  IP addresses, private hostnames, NVS dumps, chat transcripts or production
  logs.
- The OTA path is protected by a limited secret (`X-OTA-Key`): treat the
  firmware-near keys in the configuration as deployment secrets, not
  documentation.
- Keep the safety boundaries documented under "Firmware-Sicherheit" and in
  `AGENTS.md` unchanged without explicit review: partitions (two OTA slots,
  fixed `storage`), bootloader, OTA/rollback and the flash budget.

## Bug bounty

No bug bounty program is offered.