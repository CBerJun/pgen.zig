// Main entry point JS file, will get `rollup`-ed during build time.
import {File, Directory, WASI, PreopenDirectory, ConsoleStdout, OpenFile} from "@bjorn3/browser_wasi_shim";

// Turns a directory tree in bundle to a WASI shim directory content map.
function expandBundleDir(jsonMap, blob) {
    const ans = new Map();
    for (const [name, valueRaw] of Object.entries(jsonMap)) {
        let value;
        if (Array.isArray(valueRaw)) { // a file
            const [blobOffset, blobLen] = valueRaw;
            value = new File(blob.subarray(blobOffset, blobOffset + blobLen));
        } else {
            value = new Directory(expandBundleDir(valueRaw, blob));
        }
        ans.set(name, value);
    }
    return ans;
}
// Unpack bundle.gz (see script/pack.mjs) into a WASI directory.
// Don't ask why this is async...
async function unpackBundle(bundleBuffer) {
    // Seems like we have to use this sophisticated process to decompress data
    const compressedStream = new Blob([bundleBuffer]).stream();
    const decompressedStream = compressedStream.pipeThrough(new DecompressionStream("gzip"));
    const packedData = await (new Response(decompressedStream).arrayBuffer());
    // Now unpack our custom format
    const indexBytes = (new DataView(packedData)).getUint32(0, true);
    const indexBlob = new Uint8Array(packedData, 4, indexBytes);
    const indexJson = JSON.parse((new TextDecoder()).decode(indexBlob));
    const blob = new Uint8Array(packedData, 4 + indexBytes);
    const rootContentMap = expandBundleDir(indexJson, blob);
    return new Directory(rootContentMap);
}
async function loadBundle() {
    const response = await fetch("bundle.gz");
    // TODO: error handling?
    if (!response.ok) throw new Error("fetch bundle.gz failed");
    const buffer = await response.arrayBuffer();
    return await unpackBundle(buffer);
}

var pgenWasmExports = null;

// --- Keep the following tables in sync with bridge.zig!
const algorithmMap = {
    slr: 0,
    lr0: 1,
    lr1: 2,
};
const rrResolverMap = {
    graph_scan: 0,
    dp: 1,
};
const packingMap = {
    packed: 0,
    nested_switch: 1,
};
// ---

// Config input field validation already done
function runPgen(input, algorithm, rrResolver, packing, nodeCountBits, indentSpaces, listAccepted, pruneUnreachable) {
    const err = (message) => ({
        stderrText: message,
        stdoutText: "",
    });
    if (!/^[\x00-\x7F]*$/.test(input))
        return err("ASCII only please");
    if (pgenWasmExports == null)
        return err("Loading... Try again later");
    if (input == "")
        return err("Type something...");
    const {
        memory, pgenRun, newMessagePtr,
        releaseMessage, newBuffer, freeBuffer,
        messagePtr, messageLen, invalidPtr,
    } = pgenWasmExports;
    const nullPtr = invalidPtr();
    const inLen = input.length;
    const inBuffer = newBuffer(inLen);
    if (inBuffer == nullPtr)
        return err("Out of memory");
    const stderr = newMessagePtr();
    const stdout = newMessagePtr();
    if (stderr == nullPtr || stdout == nullPtr) {
        freeBuffer(inBuffer, inLen);
        return err("Out of memory");
    }
    new TextEncoder().encodeInto(input, new Uint8Array(memory.buffer, inBuffer, inLen));
    // cstOwnsToken makes `Parser.deinit` call `Token.deinit` which is undefined
    // if we don't specify -token-extra.
    pgenRun(
        inBuffer, inLen, stderr, stdout,
        algorithm, /*cstOwnsToken=*/ false, rrResolver, packing,
        nodeCountBits, indentSpaces, listAccepted, pruneUnreachable,
    );
    freeBuffer(inBuffer, inLen);

    const obtainMessage = (msg) => new TextDecoder().decode(new Uint8Array(
        memory.buffer, messagePtr(msg), messageLen(msg)
    ));

    const stderrText = obtainMessage(stderr);
    const stdoutText = obtainMessage(stdout);
    releaseMessage(stderr);
    releaseMessage(stdout);
    return {stderrText, stdoutText};
}

// Working directory of WASI (containing std lib etc.)
let wasiDirectory = null;
// Precompile zig.wasm since it is instantiated multiple times
let precompiledZigWasmModule = null;
// The bytes (array buffer) of runtime.zig (Zig always uses UTF-8)
let runtimeZigBytes = null;

async function asyncMain() {
    wasiDirectory = await loadBundle();
    // Load the bridge to keep today's behavior.
    const bridgeFile = wasiDirectory.contents.get("bridge.wasm");
    if (!(bridgeFile && bridgeFile.data)) {
        throw new Error("no bridge.wasm in bundle");
    }
    const bridgeWasm = await WebAssembly.instantiate(bridgeFile.data);
    pgenWasmExports = bridgeWasm.instance.exports;
    const zigWasm = wasiDirectory.contents.get('zig.wasm');
    if (!(zigWasm && zigWasm.data)) {
        throw new Error("no zig.wasm in bundle");
    }
    precompiledZigWasmModule = await WebAssembly.compile(zigWasm.data);
    const runtimeZigResponse = await fetch("runtime.zig");
    runtimeZigBytes = await runtimeZigResponse.arrayBuffer();
}

// "/cache" directory for Zig compiler
const cacheDirectory = new Map();

// Compile a source directory. `srcDirectory` is a recursive `Map` like
// `wasiDirMap`, with "main.zig" which can potentially import other Zig source.
// The source should `export` functions and not define a `fn main()`.
async function compileZigCode(srcDirectory) {
    if (wasiDirectory == null || precompiledZigWasmModule == null) {
        return {"status": "loading"};
    }
    // Don't use a build script. That requires time to compile the build script etc.
    const args = [
        "zig.wasm", "build-exe",
        "src/main.zig", "compiler_rt.o",
        "--zig-lib-dir", "lib",
        "-target", "wasm32-freestanding",
        // TODO: which optimize level?
        "-femit-bin=out.wasm", "-fno-entry", "-rdynamic",
        // We explicitly pass compiler_rt and don't bundle compiler_rt.zig so
        // must tell Zig not to search for it
        "-fno-compiler-rt",
        // To resolve: lib/ubsan_rt.zig:1:1: error: unable to load "ubsan_rt.zig": FileNotFound
        "-fno-ubsan-rt",
    ];
    const fds = [
        new OpenFile(new File([])), // stdin
        // TODO: show Zig's stdout/stderr? Normally it shouldn't emit anything
        ConsoleStdout.lineBuffered(msg => console.log(`zig.wasm stdout: ${msg}`)), // stdout
        ConsoleStdout.lineBuffered(msg => console.error(`zig.wasm stderr: ${msg}`)), // stderr
        new PreopenDirectory(".", [
            ...wasiDirectory.contents,
            ["src", srcDirectory],
        ]),
        // Zig always looks for "/cache"
        new PreopenDirectory("/cache", cacheDirectory),
    ];
    const wasi = new WASI(args, [], fds, {
        // Otherwise it floods the console with debug log messages:
        debug: false,
    });
    const zigWasmInstance = await WebAssembly.instantiate(
        precompiledZigWasmModule, {wasi_snapshot_preview1: wasi.wasiImport},
    );
    const exitCode = wasi.start(zigWasmInstance);
    if (exitCode == 0) {
        // Retrieve the compiled WASM from WASI
        const cwd = wasi.fds[3]; // a PreopenDirectory
        const outFile = cwd.dir.contents.get("out.wasm");
        if (outFile) {
            return {"status": "ok", "wasm": outFile.data};
        }
    }
    return {"status": "compileFailed"};
}

async function runCompile() {
    const inputSource = document.getElementById("input-source");
    const algo = document.getElementById("algo");
    const rrResolverTag = document.getElementById("rr-resolver-tag");
    const packing = document.getElementById("packing");
    const nodeCountBits = document.getElementById("node-count-bits");
    const indentSpaces = document.getElementById("indent-spaces");
    const listAccepted = document.getElementById("list-accepted");
    const pruneUnreachable = document.getElementById("prune-unreachable");
    const stderrBox = document.getElementById("output-stderr");
    const stdoutBox = document.getElementById("output-stdout");
    const playInputsDiv = document.getElementById("play-inputs");

    function generateParserSrc() {
        const nodeCountBitsValue = nodeCountBits.valueAsNumber;
        if (!Number.isInteger(nodeCountBitsValue) || nodeCountBitsValue < nodeCountBits.min || nodeCountBitsValue > nodeCountBits.max) {
            stderrBox.textContent = "invalid node count bits";
            return;
        }
        const indentSpacesValue = indentSpaces.valueAsNumber;
        if (!Number.isInteger(indentSpacesValue) || indentSpacesValue < indentSpaces.min || indentSpacesValue > indentSpaces.max) {
            stderrBox.textContent = "invalid indent spaces";
            return;
        }
        const {stderrText, stdoutText} = runPgen(
            inputSource.value,
            algorithmMap[algo.value],
            rrResolverMap[rrResolverTag.value],
            packingMap[packing.value],
            nodeCountBitsValue,
            indentSpacesValue,
            listAccepted.checked,
            pruneUnreachable.checked,
        );
        stderrBox.textContent = (stderrText.length > 0) ? stderrText : "(no error)";
        stdoutBox.textContent = (stdoutText.length > 0) ? stdoutText : "(no output)";
        return stdoutText;
    }

    const parserSrc = generateParserSrc();
    if (parserSrc == "") {
        // stdout is empty when pgen.zig errors
        return;
    }

    function utf8File(string) {
        return new File((new TextEncoder()).encode(string));
    }

    let compileResult;
    if (runtimeZigBytes == null) {
        compileResult = {"status": "loading"};
    } else {
        const srcMap = new Map();
        srcMap.set("parser.zig", utf8File(parserSrc));
        srcMap.set("main.zig", new File(runtimeZigBytes));
        compileResult = await compileZigCode(new Directory(srcMap));
    }

    function playInputsError(message) {
        const errorTextbox = document.createElement('pre');
        errorTextbox.textContent = message;
        playInputsDiv.appendChild(errorTextbox);
    }

    if (compileResult.status == "loading") {
        playInputsError("The compiler is loading. Try again later.");
    } else if (compileResult.status == "compileFailed") {
        playInputsError("Compile failed! This is a bug.");
    } else if (compileResult.status == "ok") {
        // Now call the testing `numTerminals` function to see if it works!
        const wasmInstantiation = await WebAssembly.instantiate(compileResult.wasm);
        const exports = wasmInstantiation.instance.exports;
        try {
            buildPlayInputs(exports, playInputsDiv);
        } catch (err) {
            playInputsDiv.innerHTML = "";
            playInputsError(err.message);
        }
    } else {
        throw new Error("unreachable");
    }
}

let playInputsState = {};

// Build div.play-inputs interactive box from WASM exports of runtime.zig
function buildPlayInputs(exports, playInputsDiv) {
    // We can treat pointers as index into this; don't store .buffer as that
    // can be detached! Always use `mem.buffer`.
    const mem = exports.memory;
    const nullPtr = exports.invalidPtr();

    function utf8String(handle) { // handle must be `*String`
        if (handle == nullPtr) {
            throw new Error("out of memory when retrieving string from WASM");
        }
        const bytes = new Uint8Array(
            mem.buffer, exports.stringOffset(handle), exports.stringLen(handle)
        );
        const content = new TextDecoder().decode(bytes);
        exports.stringFree(handle);
        return content;
    }

    // Place buttons for typing/editing token stream
    playInputsState.tokenIds = new Array();
    const numTokenTags = exports.numTokenTags();
    const tokenButtonsDiv = document.createElement("div");
    playInputsDiv.appendChild(tokenButtonsDiv);
    const tokenStreamEditHint = document.createElement("p");
    tokenStreamEditHint.textContent = "Input tokens (push button to add/backspace; click on token chips to move cursor):";
    playInputsDiv.appendChild(tokenStreamEditHint);
    // We need a wrapper so that the edit div still occupies some height even
    // when there is no `.token-chip`.
    const tokenStreamEditWrapperDiv = document.createElement("div");
    tokenStreamEditWrapperDiv.id = "token-stream-edit-wrapper";
    const tokenStreamEditDiv = document.createElement("div");
    tokenStreamEditWrapperDiv.appendChild(tokenStreamEditDiv);
    tokenStreamEditDiv.id = "token-stream-edit";
    const dummyChip = document.createElement("pre");
    dummyChip.textContent = " ";
    dummyChip.id = "token-stream-edit-dummy-chip";
    dummyChip.style.visibility = "hidden";
    tokenStreamEditWrapperDiv.appendChild(dummyChip);
    // wrapper fills the row while edit doesn't, as wrapper is the out-most
    // flex box.
    tokenStreamEditWrapperDiv.onclick = () => moveTokenCursorToEnd();
    playInputsDiv.appendChild(tokenStreamEditWrapperDiv);
    playInputsState.cursor = 0; // cursor is BEFORE the element with this index
    updateTokenCursor();

    playInputsState.tokenTagNames = new Array();
    const tokenButtons = new Array();
    for (let i = 0; i < numTokenTags; ++i) {
        const button = document.createElement("button");
        button.type = "button";
        button.onclick = () => addToken(i);
        const tagName = utf8String(exports.tokenTagName(i));
        playInputsState.tokenTagNames.push(tagName);
        button.textContent = tagName;
        tokenButtons.push({btn: button, tokenId: i});
    }

    // Sort and place the buttons in `tokenButtons` onto DOM
    tokenButtons.sort((a, b) => {
        const aName = playInputsState.tokenTagNames[a.tokenId];
        const bName = playInputsState.tokenTagNames[b.tokenId];
        return aName.localeCompare(bName);
    });
    tokenButtons.forEach((o) => tokenButtonsDiv.appendChild(o.btn));

    const backspaceButton = document.createElement("button");
    backspaceButton.type = "button";
    backspaceButton.onclick = () => deleteToken();
    backspaceButton.textContent = "Backspace";
    backspaceButton.id = "token-stream-backspace";
    tokenButtonsDiv.appendChild(backspaceButton);

    // Key binds
    playInputsDiv.onkeydown = (event) => {
        if (event.key == "Backspace") {
            deleteToken();
            event.stopPropagation();
        } else if (event.key == "ArrowLeft" && playInputsState.cursor > 0) {
            playInputsState.cursor -= 1;
            updateTokenCursor();
            event.stopPropagation();
            event.preventDefault(); // no scrolling the page
        } else if (event.key == "ArrowRight" && playInputsState.cursor < playInputsState.tokenIds.length) {
            playInputsState.cursor += 1;
            updateTokenCursor();
            event.stopPropagation();
            event.preventDefault(); // no scrolling the page
        }
    };

    // The Parse button and feedback

    function parseInput() {
        const inputTokens = playInputsState.tokenIds;
        const parseResult = document.getElementById("parse-result");
        const tokenListHandle = exports.tokenListNew(inputTokens.length);
        parseResult.innerHTML = "";
        const parseFeedback = document.createElement("pre");
        parseResult.appendChild(parseFeedback);
        if (tokenListHandle == nullPtr) {
            parseFeedback.textContent = "Out of memory!";
            return;
        }
        for (let i = 0; i < inputTokens.length; ++i) {
            exports.tokenListSet(tokenListHandle, i, inputTokens.at(i));
        }
        const parseResultHandle = exports.parse(tokenListHandle);
        exports.tokenListFree(tokenListHandle);
        if (parseResultHandle == nullPtr) {
            parseFeedback.textContent = "Out of memory!";
            return;
        }

        function newCstLi() {
            const r = document.createElement("li");
            r.classList.add("cst-li");
            r.classList.add("collapsed");
            return r;
        }

        function render(li, cstHandle) {
            if (exports.cstIsInternal(cstHandle)) {
                li.classList.add("internal");
                const it = exports.cstIterateChildren(cstHandle);
                if (it == nullPtr) {
                    throw new Error("out of memory");
                }
                const ntTag = document.createElement("pre");
                ntTag.classList.add("cst-nt-tag");
                ntTag.textContent = utf8String(exports.cstGetInternalNtName(cstHandle));
                ntTag.onclick = (event) => {
                    event.stopPropagation(); // isn't really necessary
                    li.classList.toggle("collapsed");
                };
                li.appendChild(ntTag);
                const ul = document.createElement("ul");
                ul.classList.add("cst-ul");
                let childHandle;
                while ((childHandle = exports.cstItGetNext(it)) != nullPtr) {
                    const subLi = newCstLi();
                    ul.appendChild(subLi);
                    render(subLi, childHandle); // recursively render subtree
                }
                // Second child must hold the collapsible content (see CSS)
                if (ul.childElementCount > 0) {
                    li.appendChild(ul);
                } else {
                    const derivedFromEpsilon = document.createElement("span");
                    derivedFromEpsilon.classList.add("cst-derived-from-epsilon");
                    derivedFromEpsilon.textContent = "(empty)";
                    li.appendChild(derivedFromEpsilon);
                }
                exports.cstItFree(it);
            } else {
                li.classList.add("leaf");
                // Otherwise the pre's border extends to screen right all the
                // way. We can't just set display: inline too as that will give
                // the wrong margin which causes overlapping chips.
                const wrapper = document.createElement("p");
                wrapper.classList.add("cst-token-wrapper");
                const tokenTag = document.createElement("pre");
                tokenTag.classList.add("cst-token-tag");
                tokenTag.classList.add("token-chip");
                const tokenId = exports.cstGetLeafTag(cstHandle);
                tokenTag.textContent = playInputsState.tokenTagNames[tokenId];
                wrapper.appendChild(tokenTag);
                li.appendChild(wrapper);
            }
        }

        if (exports.parseResultSuccessful(parseResultHandle)) {
            parseFeedback.textContent = "Parse successful. See the parse tree below.";
            // Render the parse tree now
            const rootUl = document.createElement("ul");
            rootUl.classList.add("cst-ul");
            const rootLi = newCstLi();
            rootUl.appendChild(rootLi);
            try {
                render(rootLi, exports.parseResultGetCst(parseResultHandle));
            } catch (err) {
                console.error(err);
                parseFeedback.textContent = `Parse successful. Failed to render parse tree: ${err.message}`;
            }
            parseResult.appendChild(rootUl);
        } else {
            const pos = exports.parseResultGetFailPos(parseResultHandle);
            let spot;
            if (pos == inputTokens.length) {
                spot = "end of input";
            } else {
                spot = `token ${pos} (0-indexed)`;
            }
            parseFeedback.textContent = `Parse failed at ${spot}`;
        }
        exports.parseResultFree(parseResultHandle);
    }

    const parseButton = document.createElement("button");
    parseButton.type = "button";
    parseButton.textContent = "Parse!";
    parseButton.onclick = () => parseInput();
    playInputsDiv.appendChild(parseButton);
    const parseResult = document.createElement("div");
    parseResult.id = "parse-result";
    playInputsDiv.appendChild(parseResult);
}

function addToken(tokenId) {
    const pos = playInputsState.cursor;
    playInputsState.tokenIds.splice(pos, 0, tokenId);
    const tokenStreamEditDiv = document.getElementById("token-stream-edit");
    const chip = document.createElement("pre");
    chip.textContent = playInputsState.tokenTagNames.at(tokenId);
    chip.classList.add("token-chip");
    chip.onclick = (event) => { // Clicking on an existing chip moves the cursor
        clearTokenCursor();
        playInputsState.cursor = Array.from(tokenStreamEditDiv.children).indexOf(chip);
        updateTokenCursor(chip);
        event.stopPropagation(); // So the cursor doesn't get sent to end again
    };
    // Remember the cursor is also an element
    if (pos + 1 == tokenStreamEditDiv.childElementCount) {
        tokenStreamEditDiv.appendChild(chip);
    } else {
        tokenStreamEditDiv.insertBefore(chip, tokenStreamEditDiv.children.item(pos + 1));
    }
    playInputsState.cursor += 1; // cursor moves as you type in more
    updateTokenCursor();
}
function deleteToken() {
    const pos = playInputsState.cursor;
    if (pos == 0) {
        return; // nothing to delete
    }
    playInputsState.tokenIds.splice(pos - 1, 1);
    const tokenStreamEditDiv = document.getElementById("token-stream-edit");
    tokenStreamEditDiv.removeChild(tokenStreamEditDiv.children.item(pos - 1));
    playInputsState.cursor -= 1;
    updateTokenCursor();
}
function clearTokenCursor() {
    const tokenStreamEditDiv = document.getElementById("token-stream-edit");
    const cursors = tokenStreamEditDiv.getElementsByClassName("token-cursor");
    if (cursors.length > 1) throw new Error("unexpected multiple cursors");
    if (cursors.length == 1) cursors.item(0).remove();
}
// `chipAtPos` is an optional optimization
function updateTokenCursor(chipAtPos = null) {
    clearTokenCursor();
    const newCursor = document.createElement("div");
    newCursor.classList.add("token-cursor");
    const pos = playInputsState.cursor;
    const tokenStreamEditDiv = document.getElementById("token-stream-edit");
    if (pos == tokenStreamEditDiv.childElementCount) {
        tokenStreamEditDiv.appendChild(newCursor);
    } else {
        if (chipAtPos == null) {
            chipAtPos = tokenStreamEditDiv.children.item(pos);
        }
        tokenStreamEditDiv.insertBefore(newCursor, chipAtPos);
    }
}
function moveTokenCursorToEnd() {
    playInputsState.cursor = playInputsState.tokenIds.length;
    updateTokenCursor();
}

// This is called by HTML when the user pushes the `compileButton`.
export function requestCompile() {
    const compileButton = document.getElementById("compile-button");
    compileButton.disabled = true;
    const playInputsDiv = document.getElementById("play-inputs");
    // Last round's result no longer works
    playInputsDiv.innerHTML = "";
    playInputsDiv.onkeydown = null;
    playInputsState = {};
    runCompile().finally(() => {
        compileButton.disabled = false;
    });
}

// Load all resources
asyncMain()
    .then(() => console.log("Load okay!"))
    .catch((reason) => {
        console.error("Oops!");
        console.log(reason);
    });
