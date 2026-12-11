// Local test target for the tunnel: echoes request facts as JSON, /big streams 8 MB of deterministic data
import http from "node:http";
import crypto from "node:crypto";

const port = Number(process.argv[2] ?? 0);
const BigSize = 8 * 1024 * 1024;

const server = http.createServer((req, res) => {
    if (req.url === "/big") {
        res.writeHead(200, { "content-type": "application/octet-stream", "content-length": BigSize });
        let sent = 0;
        const writeMore = () => {
            while (sent < BigSize) {
                const chunk = Buffer.alloc(64 * 1024, sent / 65536 % 251);
                sent += chunk.length;
                if (!res.write(chunk)) { res.once("drain", writeMore); return; }
            }
            res.end();
        };
        writeMore();
        return;
    }
    const hash = crypto.createHash("sha256");
    let length = 0;
    req.on("data", chunk => { hash.update(chunk); length += chunk.length; });
    req.on("end", () => {
        res.writeHead(200, { "content-type": "application/json", "x-echo": "1" });
        res.end(JSON.stringify({
            method: req.method,
            url: req.url,
            host: req.headers.host,
            bodyLength: length,
            bodySha256: hash.digest("hex")
        }));
    });
});

server.listen(port, "127.0.0.1", () => console.log(`echo listening on ${server.address().port}`));
