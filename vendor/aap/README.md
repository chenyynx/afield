# vendor/aap

`@afield/aap`, `@afield/aap-adapter-acp`, `@afield/aap-adapter-agy`,
`@afield/aap-adapter-claude` and `@afield/aap-adapter-codex`, packed as tarballs because
the packages are not published on a registry. `connector-v1`, `web-v1` and `desktop-v1` install them with
`file:../vendor/aap/…`.

**The source is not in this repository.** It is `chenyynx/afield-agent-protocol`
(the Afield Agent Protocol repository); the tarballs hold only its compiled `dist/src`. Review and
change behavior there, then re-vendor. Do not edit the tarballs by hand.

| Tarball | Built from | Source directory |
| --- | --- | --- |
| `afield-aap-0.1.0.tgz` | `00b95e3` (Afield Agent Protocol, snapshot of upstream 24d92b4 + Afield rename) | `packages/aap-ts` |
| `afield-aap-adapter-acp-0.1.0.tgz` | `00b95e3` | `adapters/acp` |
| `afield-aap-adapter-agy-0.1.0.tgz` | `00b95e3` | `adapters/agy` |
| `afield-aap-adapter-claude-0.1.0.tgz` | `00b95e3` | `adapters/claude` |
| `afield-aap-adapter-codex-0.1.0.tgz` | `00b95e3` | `adapters/codex` |

SHA-256 of the files:

```
f00faf4ddbc7a3fde743e53eadfe6f6405fdfe47b9292de0b27f2c842a074697  afield-aap-0.1.0.tgz
24f68451f1eab6a111319797093b22759701f9806a19e6f3304d2a81e259aacc  afield-aap-adapter-acp-0.1.0.tgz
a2f35a9f8afc9e0813722233af21bfc1605f6734feaca99dcebbf66f2a491dc2  afield-aap-adapter-agy-0.1.0.tgz
a9c746ab12563beb59581215fd60c0ab6bab58b10dc66da98fa973190226bf70  afield-aap-adapter-claude-0.1.0.tgz
b7337eba4684aa75ca10c59fc7600f18ea66b3e642eb11b616e72ab4c85f67b4  afield-aap-adapter-codex-0.1.0.tgz
```

## Check that the tarballs match the source

```sh
scripts/verify-vendor-aap.sh ../afield-agent-protocol
```

It builds a checkout of the source repo and compares its `dist/src` with what is inside each tarball (file by file,
source maps included). It must print `vendor/aap matches …`; any difference means the tarballs were not built from that
checkout.

## Re-vendor after a change in the source repo

1. In the source repo (`afield-agent-protocol`): change, test (`npm test`), commit and push.
2. Build and pack the changed packages (`npm run build`, then in `packages/aap-ts`, `adapters/acp`, `adapters/agy`,
   `adapters/claude` and/or `adapters/codex`: `npm pack --pack-destination <dir>`), copy the tarballs here under the
   same names.
3. Update the commit and the hashes in this file, run the check above, then reinstall in `connector-v1`, `web-v1` and
   `desktop-v1`.
4. Commit the tarballs and this file together; say in the commit message which source commit they are.
