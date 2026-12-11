// Consumer test of the installed @faulpeltz/dertunnel tarball: connect with an endpoint prefix, send
// traffic, check the callbacks, shut down and exit on its own (a hanging handle fails via timeout).
// Usage (from a dir where the tarball is installed): node npm-consumer.cjs <client.json from the admin API>
const assert = require("node:assert/strict");
const { connectTunnel } = require("@faulpeltz/dertunnel");

const token = require(process.argv[2]).token;
const servicePort = Number(process.env.SMOKE_PORT ?? 4430);
const localPort = Number(process.env.SMOKE_ECHO_PORT ?? 18431);

(async () => {
    const seen = { protocol: new Set(), endpoint: new Set(), errors: [] };
    let assigned;
    const shutdown = await connectTunnel({
        clientToken: token,
        servicePort,
        endpointPrefix: "npm",
        localPort,
        waitForInitialConnection: true,
        protocols: { inspect: true },
        onConnected: ep => { assigned = ep; },
        onError: err => { seen.errors.push(err); },
        onProtocolData: type => { seen.protocol.add(type); },
        onEndpoint: event => { seen.endpoint.add(event); }
    });
    console.log("assigned endpoint:", assigned);
    assert.match(assigned, /^npm.+\.tun\.localhost$/);

    const url = `https://${assigned}:${servicePort}/from-npm-package?ok=1`;
    const res = await fetch(url, { method: "POST", body: "x".repeat(100_000) });
    const body = await res.json();
    console.log("status", res.status, "echo", body.url, "bodyLength", body.bodyLength);
    assert.equal(res.status, 200);
    assert.equal(body.bodyLength, 100_000);

    await new Promise(r => setTimeout(r, 400)); // let throttled stats callbacks fire
    console.log("protocol events:", [...seen.protocol].sort().join(", "));
    console.log("endpoint events:", [...seen.endpoint].sort().join(", "));
    assert.ok(seen.protocol.has("http-request-header") && seen.protocol.has("http-response-header"));
    assert.deepEqual(seen.errors, []);

    shutdown();
    await new Promise(r => setTimeout(r, 500));
    const after = await fetch(url).then(r => `status ${r.status}`, err => `failed (${err.cause?.code ?? err.message})`);
    console.log("after shutdown:", after);
    assert.ok(after.startsWith("failed"));
})().catch(err => { console.error("FAILED:", err); process.exit(1); });
