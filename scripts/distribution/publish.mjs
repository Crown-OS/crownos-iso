import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { candidate, check, fileDetails, hash, origin, qualified, releaseFiles, serialize } from "./candidate.mjs";
import { authorize, checkSpace, listVersions, upload } from "./bucket.mjs";
import { merge, seal, superseded, validated } from "./inventory.mjs";

const pointer = "catalog.current";

async function verifyDownload(url, file) {
  let current = url;
  for (let redirects = 0; redirects < 6; redirects++) {
    const parsed = new URL(current);
    check(parsed.protocol === "https:" && !parsed.username && !parsed.password, "unexpected mirror URL");
    const response = await fetch(current, {redirect: "manual"});
    if (response.status >= 300 && response.status <= 399 && response.headers.has("location")) {
      current = new URL(response.headers.get("location"), current).href;
      await response.body?.cancel();
      continue;
    }
    check(response.status === 200, `HTTP ${response.status} downloading ${url}`);
    const digest = createHash("sha256");
    let size = 0;
    for await (const bytes of response.body) {
      size += bytes.length;
      check(size <= file.size, `oversized download at ${url}`);
      digest.update(bytes);
    }
    check(size === file.size && digest.digest("hex") === file.sha256, `download mismatch at ${url}`);
    return;
  }
  throw new Error(`too many redirects: ${url}`);
}

export async function verifyMirrors(build) {
  const checked = new Set();
  for (const entry of build.entries) {
    const payload = entry.payload.map(file => ({
      ...file, mirrors: entry.image.mirrors.map(url => new URL("payload/" + file.path, url).href),
    }));
    for (const file of [entry.assistant, entry.image, ...payload]) {
      for (const url of file.mirrors) {
        if (checked.has(url)) continue;
        for (let tries = 0; ; tries++) {
          try {
            await verifyDownload(url, file);
            checked.add(url);
            break;
          } catch (error) {
            if (tries >= 9 || !error.message.startsWith("HTTP ")) throw error;
            await delay(30_000);
          }
        }
      }
    }
  }
}

async function inventoryHistory(bucket, versions, publicKey) {
  const records = versions.filter(file => file.fileName === pointer);
  const catalogs = [];
  for (const record of records) {
    check(record.action === "upload", "catalog history is not intact");
    const catalog = validated(await bucket.download(record.fileId), publicKey);
    const newer = catalogs.at(-1);
    if (newer) check(newer.sequence > catalog.sequence, "unexpected catalog history");
    catalogs.push(catalog);
  }
  return catalogs;
}

export async function promote(bucket, build, directory, options) {
  const { publicKey, seed, limit, bootstrap } = options;
  const versions = await listVersions(bucket);
  const history = await inventoryHistory(bucket, versions, publicKey);
  check(history.length || bootstrap, "first catalog requires explicit bootstrap");
  const inventory = merge(history[0], build);
  if (inventory === history[0]) {
    console.log("Candidate already published");
    return;
  }
  const envelope = seal(inventory, seed, publicKey);
  check(Buffer.byteLength(envelope.catalog) <= 1024 * 1024, "catalog exceeds the assistant limit");
  const bytes = Buffer.from(serialize(envelope));
  const metadata = {key: pointer, bytes, size: bytes.length, sha256: hash(bytes)};
  const files = [];
  for (const [key, file] of releaseFiles(build)) {
    const details = file.sha256 ? file : await fileDetails(directory, file.path);
    files.push({ ...details, key, path: join(directory, file.path) });
  }
  const pending = checkSpace(versions, [...files, metadata], limit);
  for (const file of pending) {
    if (file.key === pointer) continue;
    console.log("Uploading", file.key);
    await upload(bucket, file);
  }
  for (const file of files) await verifyDownload(`${origin}/${file.key}`, file);
  const latest = files => files.find(file => file.fileName === pointer)?.fileId;
  check(latest(await listVersions(bucket)) === latest(versions), "another publisher committed a catalog");
  await upload(bucket, metadata);
  await verifyDownload(origin + "/catalog.json", {size: Buffer.byteLength(envelope.catalog), sha256: hash(envelope.catalog)});
  await verifyDownload(origin + "/catalog.sig", {size: 128, sha256: hash(envelope.signature)});
  console.log("Published catalog", inventory.sequence);

  // Retire only objects in a prior verified release. A minimum age protects in-flight downloads.
  const expired = superseded([inventory, ...history], build.entries[0].platform);
  const grace = 48 * 60 * 60 * 1000;
  const previous = versions.find(file => file.fileName === pointer);
  if (!(previous?.uploadTimestamp < Date.now() - grace)) return;
  for (const {fileName, fileId, action} of versions) {
    if (action !== "upload" || !expired.has(fileName)) continue;
    await bucket.api("delete_file_version", {bucketId: undefined, fileName, fileId});
  }
}

async function run(directory, evidence, source, platform) {
  const release = JSON.parse(await readFile(join(directory, "release.json"), "utf8"));
  check(release.platform === platform, "wrong source platform");
  const build = await candidate(release, directory);
  qualified(build, JSON.parse(await readFile(evidence, "utf8")), source);
  await verifyMirrors(build);
  const env = process.env;
  const bucket = await authorize(env.B2_KEY_ID, env.B2_APPLICATION_KEY);
  await promote(bucket, build, directory, {
    publicKey: env.CROWNOS_CATALOG_PUBLIC_KEY,
    seed: env.CROWNOS_CATALOG_SEED,
    bootstrap: env.CROWNOS_BOOTSTRAP === "true",
    limit: Number(env.CROWNOS_B2_MAX_BYTES || 10_000_000_000),
  });
}

if (import.meta.main) {
  run(...process.argv.slice(2)).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
