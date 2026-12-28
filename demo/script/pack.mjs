// Part of the build process. See build.zig.
// Usage:
//      pack.mjs <path/to/pgen-bridge.wasm> <path/to/compiler.wasm>
//      <path/to/compiler_rt.o> <path/to/zig/lib/std> <path/to/out.gz>
// Creates a .gz archive of a custom packed format. When unpacked, you get the
// following items in root:
//      bridge.wasm
//      zig.wasm
//      compiler_rt.o
//      lib/std/
// We preserve the lib/std/ nesting since that's what Zig expects at runtime.

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";

// The first two args are `node` and this file's name.
const [
    , , pathBridgeWasm, pathCompilerWasm, pathCompilerRt, pathStd,
    pathBundleOut,
] = process.argv;

// TODO: switch to async? does it matter?
const bridgeWasm = fs.readFileSync(pathBridgeWasm);
const compilerWasm = fs.readFileSync(pathCompilerWasm);
const compilerRt = fs.readFileSync(pathCompilerRt);

// It's better to preserve the {"root": {"file1.zig": content1, "file2.zig": content2}}
// structure since we need that back at runtime to feed the WASI shim anyway.
// That's why we don't use fs.readdir with `recursive: true`.

// Now write the index as a JSON of the form {"file": content, "dir": {...}}

const indexJson = {};
const chunks = new Array(); // array of blobs
let chunkBytes = 0;

// Add a binary buffer to the final bundle
function addBlob(buffer) {
    const offset = chunkBytes;
    chunkBytes += buffer.length;
    chunks.push(buffer);
    return [offset, buffer.length];
}

indexJson["bridge.wasm"] = addBlob(bridgeWasm);
indexJson["zig.wasm"] = addBlob(compilerWasm);
indexJson["compiler_rt.o"] = addBlob(compilerRt);

function exploreLib(dirPath, map) {
    const dir = fs.opendirSync(dirPath);
    let dirent;
    while ((dirent = dir.readSync()) !== null) {
        const subpath = path.join(dir.path, dirent.name);
        if (dirent.isDirectory()) {
            const subMap = {};
            exploreLib(subpath, subMap);
            map[dirent.name] = subMap;
        }
        if (dirent.isFile()) {
            map[dirent.name] = addBlob(fs.readFileSync(subpath));
        }
    }
}

const stdLib = {};
exploreLib(pathStd, stdLib);
indexJson["lib"] = {"std": stdLib};

// Structure of packed data:
//      4 bytes of index size (little endian)
//      that many bytes of index JSON (UTF-8)
//      binary blobs
// This entire thing is gzipped as the bundle.
const serializedIndex = (new TextEncoder()).encode(JSON.stringify(indexJson));
const packedData = new Uint8Array(4 + serializedIndex.length + chunkBytes);

(new DataView(packedData.buffer, packedData.byteOffset, 4)).setUint32(0, serializedIndex.length, true);
packedData.set(serializedIndex, 4);

let offset = 4 + serializedIndex.length;
chunks.forEach((buffer) => {
    packedData.set(buffer, offset);
    offset += buffer.length;
});
fs.writeFileSync(pathBundleOut, zlib.gzipSync(packedData));
