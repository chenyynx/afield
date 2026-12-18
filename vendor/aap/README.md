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
| `afield-aap-0.1.0.tgz` | `2d96578` | `packages/aap-ts` |
| `afield-aap-adapter-acp-0.1.0.tgz` | `00b95e3` | `adapters/acp` |
| `afield-aap-adapter-agy-0.1.0.tgz` | `00b95e3` | `adapters/agy` |
| `afield-aap-adapter-claude-0.1.0.tgz` | `1ba1d78` | `adapters/claude` |
| `afield-aap-adapter-codex-0.1.0.tgz` | `aa8124f` | `adapters/codex` |

SHA-256 of the files:

```
8c5c76da8acb33a463bca953ea22367182d724acb94ddec3c1904fd677dc617f  afield-aap-0.1.0.tgz
24f68451f1eab6a111319797093b22759701f9806a19e6f3304d2a81e259aacc  afield-aap-adapter-acp-0.1.0.tgz
a2f35a9f8afc9e0813722233af21bfc1605f6734feaca99dcebbf66f2a491dc2  afield-aap-adapter-agy-0.1.0.tgz
741c8a31a9407177dbc4dfbbaea331f603beed04c7b7d63d6e342570024441c9  afield-aap-adapter-claude-0.1.0.tgz
4a10ea43529908249543eca76b9faf81b334b58a97283d524ed4248b85d67aae  afield-aap-adapter-codex-0.1.0.tgz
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
