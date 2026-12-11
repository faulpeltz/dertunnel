# Release test checklist

For testing a dertunnel release before the image push and the release commit. `run.sh` automates
every runtime check; this list is what to do around it.

## 1. Before running

- [ ] Version bumped everywhere the previous `release x.y.z` commit bumped it: `package.json`,
      `packages/dertunnel/package.json`, both root entries in `package-lock.json`, `src/version.ts`,
      and a new `CHANGELOG.md` entry
- [ ] `npm run ci` is green (compile, lint, jest, bundle, pkg). It produces the artifacts under test:
      `dist/dertunnel-client.js`, `build/dertunnel-client-linux`, `dist/faulpeltz-dertunnel-<version>.tgz`
- [ ] Image built from that bundle: `podman build --pull . -t docker.io/faulpeltz/dertunnel:latest`.
      Not `build-container.sh`: it also pushes

## 2. Run

```bash
bash smoke-test/run.sh [image]   # default docker.io/faulpeltz/dertunnel:latest, takes ~10 s
```

- Exit 0 means every check passed. Logs stay in `smoke-test/.work/` (gitignored); the container and all
  processes are removed on exit
- Needs podman, openssl, dig, curl, script, ss, node, and `*.localhost` resolving to loopback
  (nss-myhostname or systemd-resolved)
- Ports 4430/tcp, 5300/udp, 18431/tcp, 15353/udp must be free; override with `SMOKE_PORT`,
  `SMOKE_DNS_PORT`, `SMOKE_ECHO_PORT`, `SMOKE_HARNESS_DNS_PORT`

## 3. What it covers

| Area | Checks |
| --- | --- |
| Server image | env-only first run as in the README compose file, version banner, ACME cert loading |
| DNS server | A → CNAME to the target host, 0x20 casing, zone apex, TXT without a challenge |
| Admin | 401 without or with a wrong token, `/api/info` cert state, UI files, create and list users, SNI drops |
| Bundled CLI | starts only from `testdata/client-config.json`; GET, 2 MB POST and 8 MB GET by hash, 20 concurrent, reconnect after a server restart |
| SEA binary | in a pty: TUI header version, request inspector lines |
| npm package | tarball installed into an empty project: `npm-consumer.cjs` (prefix endpoint, callbacks, shutdown, exits on its own), `types-check.ts` |
| ACME DNS-01 | `acme-dns-check.ts` on the host: challenge TXT answered and removed, account key and wildcard CSR |

How DNS and ACME are handled locally: the base domain is `tun.localhost`, so every client resolves
the server without DNS mocking. A throwaway CA signs a `*.tun.localhost` cert that `run.sh` puts into
the server's ACME cert dir; a valid cert there means the server never contacts Let's Encrypt. All
clients trust the CA through `NODE_EXTRA_CA_CERTS` or `--cacert`, so TLS is validated, not skipped.

`testdata/client-config.json` is the file conf 15.1.0 writes for an existing user. It has to keep
loading after conf upgrades, or users would need to configure the client again.

## 4. Read the result

- `info` lines are known current behavior, not failures:
    - the env-only first run exits without `data/clients.json`; `run.sh` retries with an empty one. Once
      that is fixed the info line disappears, then drop the retry
    - out-of-zone DNS queries get no reply
- A FAIL names its log in `.work/`: `server.log`, `cli.log`, `tty.log`, `npm-consumer.log`,
  `acme-dns.log`, `types-check.log`
- Fix the cause and rerun. Changing an expectation to make a FAIL pass needs the user's OK
- New CLI options, API endpoints or protocol changes in the release: add a check to `run.sh`

## 5. Not covered

- Real DNS: NS delegation from the parent zone and Let's Encrypt DNS-01 issuance (the directory URL is
  hardcoded to Let's Encrypt production). Only a deployment shows these: check `certificateInfo` in the
  admin `/api/info` afterwards
- Windows binaries: built, never run
- The admin UI in a browser: only `index.html` and `bundle.js` are fetched
- After a dependency upgrade round: the per-package checks of the npm-package-upgrades skill in
  testiny14 (ESM-only packages in the CJS bundles, renderers)

## 6. After

- Report the result to the user. Push the image (`build-container.sh`) and make the release commit
  only when the user asks
