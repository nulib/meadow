import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import initWasm, { WasmReader } from "@contentauth/c2pa-wasm";
import { loadC2paNode } from "@nulib/c2pa-signing";

const SIDECAR_FORMAT = "application/c2pa";
const WASM_FILE = "c2pa_bg.wasm";

let wasm;

// The deployed bundle has the WebAssembly module beside it (see the Makefile);
// anywhere else it is still in its package.
const loadWasm = () => {
  wasm ??= (async () => {
    const here = dirname(fileURLToPath(import.meta.url));
    const path = [
      join(here, WASM_FILE),
      join(here, "node_modules", "@contentauth", "c2pa-wasm", "pkg", WASM_FILE)
    ].find(existsSync);
    if (!path) throw new Error(`${WASM_FILE} not found`);
    await initWasm({ module_or_path: readFileSync(path) });
  })();
  return wasm;
};

// What validating the sidecar against the asset it describes found for the
// sidecar's own manifest.
const validate = async (manifest, asset, mimeType) => {
  const { Reader } = await loadC2paNode();
  const reader = await Reader.fromManifestDataAndAsset(manifest, { buffer: asset, mimeType });
  const { active_manifest: label, validation_results: results } = reader.json();
  return { label, results };
};

/**
 * Describes a sidecar manifest as crJSON, the C2PA specification's JSON view of
 * a manifest store and of what validating it found. It is a view for display:
 * the sidecar is the credential.
 *
 * Only c2pa-rs's WebAssembly build can write crJSON, and it can only read a
 * sidecar by itself, which leaves it reporting that the asset's hash doesn't
 * match. c2pa-node can check a sidecar against its asset but can't write
 * crJSON. So the document comes from the first and the sidecar's validation
 * results from the second; both report them in the same form.
 *
 * Once c2pa-node's Reader has a crJson() of its own, this is that one call.
 */
const crJson = async (manifest, asset, mimeType) => {
  await loadWasm();
  const reader = await WasmReader.fromBytes(SIDECAR_FORMAT, new Uint8Array(manifest));
  let document;
  try {
    document = JSON.parse(reader.crJson());
  } finally {
    reader.free();
  }

  const { label, results } = await validate(manifest, asset, mimeType);
  const described = document.manifests?.find((entry) => entry.label === label);
  if (!described || !results?.activeManifest) {
    throw new Error("The sidecar's validation results don't match its crJSON");
  }

  const { success = [], informational = [], failure = [] } = results.activeManifest;
  described.validationResults = {
    ...described.validationResults,
    success,
    informational,
    failure,
    validationTime: new Date().toISOString(),
    ...(results.specVersion ? { specVersion: results.specVersion } : {})
  };

  return document;
};

export { crJson };
