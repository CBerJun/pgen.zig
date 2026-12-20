var wasmExports = null;

WebAssembly.instantiateStreaming(fetch("pgen-bridge.wasm")).then(
    (result) => {
        wasmExports = result.instance.exports;
    },
);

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
function runPgen(input, cstOwnsToken, algorithm, rrResolver, packing, nodeCountBits, indentSpaces, listAccepted, pruneUnreachable) {
    err = (message) => ({
        stderrText: message,
        stdoutText: "",
    });
    if (!/^[\x00-\x7F]*$/.test(input))
        return err("ASCII only please");
    if (wasmExports == null)
        return err("Loading... Try again later");
    if (input == "")
        return err("Type something...");
    const {
        memory, pgenRun, newMessagePtr,
        releaseMessage, newBuffer, freeBuffer,
        messagePtr, messageLen, invalidPtr,
    } = wasmExports;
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
    pgenRun(
        inBuffer, inLen, stderr, stdout,
        algorithm, cstOwnsToken, rrResolver, packing,
        nodeCountBits, indentSpaces, listAccepted, pruneUnreachable,
    );
    freeBuffer(inBuffer, inLen);

    obtainMessage = (msg) => new TextDecoder().decode(new Uint8Array(
        memory.buffer, messagePtr(msg), messageLen(msg)
    ));

    const stderrText = obtainMessage(stderr);
    const stdoutText = obtainMessage(stdout);
    releaseMessage(stderr);
    releaseMessage(stdout);
    return {stderrText, stdoutText};
}

document.addEventListener('DOMContentLoaded', () => {
    const inputSource = document.getElementById("input-source");
    const cstOwnsToken = document.getElementById("cst-owns-token");
    const algo = document.getElementById("algo");
    const rrResolverTag = document.getElementById("rr-resolver-tag");
    const packing = document.getElementById("packing");
    const nodeCountBits = document.getElementById("node-count-bits");
    const indentSpaces = document.getElementById("indent-spaces");
    const listAccepted = document.getElementById("list-accepted");
    const pruneUnreachable = document.getElementById("prune-unreachable");
    const stderrBox = document.getElementById("output-stderr");
    const stdoutBox = document.getElementById("output-stdout");
    let debounceTimer = null;
    function goParse() {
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
            inputSource.value, cstOwnsToken.checked,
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
    }
    function onInputChanged() {
        if (debounceTimer != null)
            clearTimeout(debounceTimer);
        debounceTimer = setTimeout(goParse, 500);
    }
    inputSource.addEventListener('input', onInputChanged);
    [cstOwnsToken, algo, rrResolverTag, packing, nodeCountBits, indentSpaces, listAccepted, pruneUnreachable].forEach((x) => {
        x.addEventListener('change', onInputChanged);
    });
});
