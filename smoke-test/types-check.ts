// Compile-only check of the published typings
import { connectTunnel, type ClientOptions, type ProtocolData } from "@faulpeltz/dertunnel";

const opts: ClientOptions = {
    clientToken: "token",
    endpointPrefix: "npm",
    localUrl: "http://localhost:8080",
    protocols: { inspect: true },
    onProtocolData: (type, cid, data: ProtocolData) => { console.log(type, cid, data.method, data.status); },
    onEndpoint: (event, stats) => { console.log(event, stats.bytesSent); }
};
const close: Promise<() => void> = connectTunnel(opts);
void close;
