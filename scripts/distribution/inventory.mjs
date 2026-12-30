import { createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { hashPattern, mediaPath } from "../../download-worker/src/paths.js";
import { check, origin, releaseFiles, serialize } from "./candidate.mjs";

function keyParameters(publicKey) {
  check(hashPattern.test(publicKey), "CROWNOS_CATALOG_PUBLIC_KEY must be a 32-byte hex key");
  return { kty: "OKP", crv: "Ed25519", x: Buffer.from(publicKey, "hex").toString("base64url") };
}

export function seal(inventory, seed, publicKey) {
  check(hashPattern.test(seed), "CROWNOS_CATALOG_SEED must be a 32-byte hex seed");
  const key = createPrivateKey({
    key: { ...keyParameters(publicKey), d: Buffer.from(seed, "hex").toString("base64url") },
    format: "jwk",
  });
  const catalog = serialize(inventory);
  const envelope = { catalog, signature: sign(null, Buffer.from(catalog), key).toString("hex") };
  validated(envelope, publicKey);
  return envelope;
}

export function validated({catalog, signature}, publicKey) {
  const key = createPublicKey({key: keyParameters(publicKey), format: "jwk"});
  check(typeof catalog === "string" && /^[0-9a-f]{128}$/.test(signature) &&
    verify(null, Buffer.from(catalog), key, Buffer.from(signature, "hex")), "catalog signature mismatch");
  const inventory = JSON.parse(catalog);
  check(inventory.schema_version === 1 && Number.isSafeInteger(inventory.sequence) &&
    inventory.sequence > 0 && Array.isArray(inventory.entries) && inventory.entries.length > 0, "invalid inventory");
  for (const entry of inventory.entries) {
    for (const artifact of [entry.image, entry.assistant]) {
      if (artifact) check(new URL(artifact.url).origin === origin, "unexpected release host");
    }
  }
  for (const path of releaseFiles(inventory).keys()) check(mediaPath(path), "unexpected inventory path");
  return inventory;
}

function compareVersions(left, right) {
  const previous = right.split(".").map(Number);
  return left.split(".").map((value, index) => Number(value) - previous[index]).find(Boolean) ?? 0;
}

export function merge(previous, candidate) {
  const {platform, version, status} = candidate.entries[0];
  check(candidate.entries.every(entry => entry.platform === platform &&
    entry.version === version && entry.status === status), "a candidate must describe a single platform");
  const entries = previous?.entries ?? [];
  const old = entries.filter(entry => entry.platform === platform);
  if (isDeepStrictEqual(old, candidate.entries)) return previous;
  for (const entry of old) {
    if (entry.status === "development") continue;
    check(entry.status !== "stable" || status === "stable", "preview cannot replace a stable release");
    const change = compareVersions(version, entry.version);
    check(change >= 0, "refusing a version downgrade");
    if (change === 0) {
      const promotion = candidate.entries.find(item => item.host === entry.host);
      check(status === "stable" && entry.status === "preview" &&
        isDeepStrictEqual({...entry, status}, promotion), "use a new version for different release bytes");
    }
  }
  for (const entry of entries.filter(entry => entry.platform !== platform)) {
    check(!candidate.entries.some(item => entry.host === item.host && entry.architecture === item.architecture &&
      item.models.some(model => entry.models.includes(model))), "ambiguous hardware model");
  }
  return {
    schema_version: 1,
    sequence: (previous?.sequence ?? 0) + 1,
    entries: [...entries.filter(entry => entry.platform !== platform), ...candidate.entries],
  };
}

// Histories are newest first. A release may occur in several consecutive catalogs.
export function superseded(histories, platform) {
  const protectedKeys = new Set();
  const seen = new Set();
  const available = new Set();
  for (const catalog of histories) {
    for (const entry of catalog.entries) {
      if (entry.platform !== platform || entry.status === "development") continue;
      if (entry.status === "stable") seen.add(entry.version);
      const keep = catalog === histories[0] || (entry.status === "stable" && seen.size <= 2);
      for (const key of releaseFiles({entries: [entry]}).keys()) {
        check(mediaPath(key) && key.startsWith(`media/${platform}/`), "refusing unscoped retention");
        if (keep) protectedKeys.add(key);
        else available.add(key);
      }
    }
  }
  return new Set([...available].filter(key => !protectedKeys.has(key)));
}
