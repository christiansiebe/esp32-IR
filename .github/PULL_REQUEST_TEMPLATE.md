# Pull Request

## What changes

Short summary of the change and affected roles / files.

## Why

Rationale and the problem this solves.

## Impact on safety

- [ ] No partition/bootloader/OTA/flash-budget change
   (if changed: describe the review + rollback path)
- [ ] `storage` partition is never written or erased by this change
- [ ] No secrets introduced

## Verification

- [ ] Host tests pass (`./test/run_host_tests.sh`)
- [ ] CI build green for affected roles
- [ ] Behaviour documented (`README.md` / `AGENTS.md` / `docs/`) if changed

## Related issues

Closes #<issue-number> (if applicable)

## Notes

Anything a reviewer should know.