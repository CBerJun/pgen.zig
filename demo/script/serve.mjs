// Simple static HTTP host on localhost:8000
// Usage: node serve.mjs <path/to/content/root>
import http from 'node:http';
import path from 'node:path';
import fs from 'node:fs';

function guessContentType(subpath) {
    if (subpath.endsWith(".html")) {
        return "text/html; charset=utf-8";
    } else if (subpath.endsWith(".js")) {
        return "text/javascript";
    } else if (subpath.endsWith(".css")) {
        return "text/css";
    } else if (subpath.endsWith(".wasm")) {
        return "application/wasm";
    } else if (subpath.endsWith(".gz")) {
        return "application/gzip";
    } else {
        return "application/octet-stream";
    }
}

// Skip `node`, `serve.mjs`.
const [, , contentRoot] = process.argv;

const server = http.createServer((request, response) => {
    let subpath = decodeURIComponent(new URL(request.url, "http://xxx").pathname);
    if (subpath == "/") subpath = "/index.html";
    const fullPath = path.join(contentRoot, subpath);
    if (!fs.existsSync(fullPath) || !fs.statSync(fullPath).isFile()) {
        response.writeHead(404).end();
    } else {
        response.writeHead(200, {"content-type": guessContentType(subpath)});
        fs.createReadStream(fullPath).pipe(response);
    }
});
const port = 8000;
server.listen(port, "127.0.0.1", () => console.log(`http://localhost:${port}`));
