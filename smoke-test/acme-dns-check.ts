// Host-side check of the ACME DNS-01 pieces the container run cannot reach without Let's Encrypt:
// the DNS server answering (and dropping) the challenge TXT record, and acme-client creating the
// account key and the wildcard CSR the same way acmeCreateCertificates() does.
// Run from the repo root: node -r esbuild-register smoke-test/acme-dns-check.ts [dns-port]
import { Resolver } from "dns/promises";
import acme from "acme-client";

import { dnsTextRecords, startDnsServer } from "../src/server/dns-server";

const port = Number(process.argv[2] ?? 15353);
const baseDomain = "tun.localhost";
const challengeName = `_acme-challenge.${baseDomain}`;
let failures = 0;

(async () => {
    const server = startDnsServer(port, baseDomain, "dertunnel.localhost");
    const resolver = new Resolver({ timeout: 2000, tries: 1 });
    resolver.setServers([`127.0.0.1:${port}`]);
    await new Promise(r => setTimeout(r, 200)); // startDnsServer does not wait for the socket to bind
    try {
        // what challengeCreateFn does, then the lookup Let's Encrypt makes
        dnsTextRecords.set(challengeName, "smoke-key-authorization");
        const txt = JSON.stringify(await resolver.resolveTxt(challengeName));
        check("TXT answers the pending challenge", txt === JSON.stringify([["smoke-key-authorization"]]), txt);

        // what challengeRemoveFn does
        dnsTextRecords.delete(challengeName);
        const gone = await resolver.resolveTxt(challengeName)
            .then(r => JSON.stringify(r), (err: NodeJS.ErrnoException) => err.code ?? String(err));
        check("TXT gone after the challenge is removed", gone === "ENODATA", gone);

        const accountKey = (await acme.crypto.createPrivateKey()).toString();
        check("account key created", accountKey.startsWith("-----BEGIN"), accountKey.slice(0, 30));

        const [, csr] = await acme.crypto.createCsr({
            commonName: `*.${baseDomain}`,
            altNames: [`*.${baseDomain}`]
        });
        const domains = acme.crypto.readCsrDomains(csr);
        check("wildcard CSR names",
            domains.commonName === `*.${baseDomain}` && domains.altNames.includes(`*.${baseDomain}`),
            JSON.stringify(domains));
    } finally {
        await server.close();
    }
    process.exit(failures ? 1 : 0);
})().catch(err => {
    console.error("FAIL harness error:", err);
    process.exit(1);
});

function check(name: string, ok: boolean, actual: string) {
    console.log(ok ? `PASS ${name}` : `FAIL ${name} (got ${actual})`);
    if (!ok) { failures++; }
}
