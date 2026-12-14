## What changed

<!-- One PR = one thing. What changed and why. -->

## Scope

- [ ] iOS (`ios-v1/Afield`, `ios-v1/Packages/AfieldClientCore`)
- [ ] Connector (`connector-v1`)
- [ ] Server (`server-v1`)
- [ ] Web (`web-v1`)
- [ ] Protocol / vendor AAP (`vendor/aap`)
- [ ] Cloud / deployment (`docker/`)
- [ ] Docs / repo

## Checklist

- [ ] Follows commit and branch conventions (`CONTRIBUTING.md`)
- [ ] No AA naming residue added (grep whitelist only `aap` / `AAP`)
- [ ] No agent-name hard-coding; capability/descriptor driven
- [ ] No upstream UI used directly; new UI uses Afield's native visual language
- [ ] Generated contracts/clients regenerated if service signatures changed
- [ ] Lockfiles updated and committed if dependencies changed
- [ ] Relevant checks run and passed (list below)
- [ ] No secrets, certificates, `.env`, or build artifacts included

## Verification

<!-- Commands run and their results; note anything not verified (device, E2E, etc.). -->

## Notes / Follow-ups

<!-- Known gaps, unverified platforms, or follow-up tasks. -->
