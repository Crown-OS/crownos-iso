import test from "node:test";
import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { mkdtemp, mkdir, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { execFileSync } from "node:child_process";
import {
  candidate, hash, origin, payloadFiles, qualified, releaseFiles, serialize,
} from "../scripts/distribution/candidate.mjs";
import { merge, seal, superseded, validated } from "../scripts/distribution/inventory.mjs";
import { checkSpace, upload } from "../scripts/distribution/bucket.mjs";
import { promote, verifyMirrors } from "../scripts/distribution/publish.mjs";

function signingKeys() {
  const key = generateKeyPairSync("ed25519").privateKey.export({format: "jwk"});
  return {
    seed: Buffer.from(key.d, "base64url").toString("hex"),
    publicKey: Buffer.from(key.x, "base64url").toString("hex"),
  };
}

async function fixture(t, platform = "x86_64") {
  const directory = await mkdtemp(join(tmpdir(), "distribution-"));
  t.after(() => rm(directory, {recursive: true, force: true}));
  const mac = ["mac-intel", "apple-silicon"].includes(platform);
  const paths = mac ? [] : platform === "x86_64"
    ? ["crownos/boot/x86_64/vmlinuz-linux", "crownos/boot/x86_64/initramfs-linux.img", "crownos/x86_64/airootfs.sfs"]
    : ["crownos/boot/aarch64/crownos.efi", "crownos/aarch64/airootfs.sfs"];
  for (const relative of paths) {
    const path = join(directory, "payload", relative);
    await mkdir(dirname(path), {recursive: true});
    await writeFile(path, relative.endsWith(".sfs") ? "hsqs-data" : "MZ-live");
  }
  const release = {
    platform, version: "1.2.3", status: "stable", minimum_assistant: "0.1.0",
    models: platform === "x86_64" ? [] : ["Synthetic-Board-A"],
    ...(["arm64", "snapdragon"].includes(platform) && { windows_models: ["Synthetic-Board-A"] }),
    guide: "https://crownos.org/download", limitations: [],
    image: platform === "apple-silicon" ? "catalog.signed.json" : "live.iso",
    assistants: mac ? {macos: "CrownOS.pkg"} : {windows: "setup.exe", linux: "migrate.tar.zst"},
    payload: await payloadFiles(platform, join(directory, "payload")),
  };
  for (const file of [release.image, ...Object.values(release.assistants)]) {
    for (const suffix of ["", ".sig", ".sha256"]) await writeFile(join(directory, file + suffix), file + suffix);
  }
  const build = await candidate(release, directory);
  return {directory, release, build};
}

test("all seven choices resolve to architecture-specific artifacts and staged files", async t => {
  let inventory;
  for (const platform of ["x86_64", "arm64", "snapdragon", "mac-intel", "apple-silicon"]) {
    const {build} = await fixture(t, platform);
    if (platform === "snapdragon") for (const entry of build.entries) entry.models = ["Synthetic-Board-B"];
    inventory = merge(inventory, build);
    assert.equal(new Set(build.entries.map(entry => entry.image.url)).size, 1);
  }
  assert.equal(inventory.entries.length, 8);
  assert.equal(inventory.sequence, 5);
  assert.equal(inventory.entries.filter(entry => entry.platform === "snapdragon").length, 2);
  const files = releaseFiles(inventory);
  assert.equal([...files.keys()].filter(path => path.endsWith("airootfs.sfs")).length, 3);
  const {seed, publicKey} = signingKeys();
  const envelope = seal(inventory, seed, publicKey);
  assert.deepEqual(validated(envelope, publicKey), inventory);
  assert.throws(() => validated({...envelope, catalog: envelope.catalog + " "}, publicKey), /signature/);
  assert.throws(() => seal(inventory, seed, signingKeys().publicKey), /signature|Invalid JWK/);
});

test("candidate refuses changed payload, unknown models, foreign paths, or a missing host", async t => {
  const {directory, release} = await fixture(t, "snapdragon");
  for (const models of [[], ["*"], ["qcom,x1e80100"], ["apple,t1"]]) {
    await assert.rejects(candidate({...release, models}, directory), /model/);
  }
  for (const windows_models of [undefined, [], ["Unlisted"], [...release.models, ...release.models]]) {
    await assert.rejects(candidate({...release, windows_models}, directory), /windows_models|Windows product/);
  }
  await assert.rejects(candidate({...release, image: "../live.iso"}, directory), /image/);
  await assert.rejects(candidate({...release, assistants: {}}, directory), /host/);
  await writeFile(join(directory, "payload/crownos/boot/aarch64/crownos.efi"), "MZ-changed");
  await assert.rejects(candidate(release, directory), /extracted/);
});

test("qualification ties every host/model pair to the reviewed build", async t => {
  const {build} = await fixture(t, "arm64");
  const run = "Crown-OS/crownos:43";
  const hardware = {
    model: "Synthetic-Board-A", report: "https://example.com/results", physical: true,
    installation: true, original_os: true, reboot: true, graphics: true, input: true, network: true,
    suspend: true, recovery: true, interruption: true, upgrade: true, rollback: true, signing: true, data_integrity: true,
  };
  const report = {run, candidate_sha256: hash(serialize(build)), results: [{host: "linux", ...hardware}]};
  assert.throws(() => qualified(build, report, run), /windows/);
  report.results.push({host: "windows", ...hardware});
  qualified(build, report, run);
  assert.throws(() => qualified(build, report, run + "9"), /run/);
  report.results[0].data_integrity = false;
  assert.throws(() => qualified(build, report, run), /linux/);
});

test("preserve two stable images per platform and reject regressions or ambiguous models", async t => {
  const {directory, release} = await fixture(t);
  const arm = await fixture(t, "arm64");
  const catalogs = [merge(undefined, arm.build)];
  for (const version of ["1.0.0", "1.1.0", "1.2.0"]) {
    catalogs.unshift(merge(catalogs[0], await candidate({...release, version}, directory)));
  }
  const keys = [...superseded(catalogs, "x86_64")];
  assert.equal(keys.length, 12);
  assert(keys.every(path => path.startsWith("media/x86_64/v1.0.0/")));
  assert.throws(() => merge(catalogs[0], catalogs[2]), /single platform/);
  const rollback = await candidate({...release, version:"1.0.0"}, directory);
  assert.throws(() => merge(catalogs[0], rollback), /downgrade/);
  const preview = await candidate({...release, status: "preview"}, directory);
  assert.throws(() => merge(catalogs[0], preview), /stable/);
  const snap = await fixture(t, "snapdragon");
  assert.throws(() => merge(catalogs[0], snap.build), /ambiguous/);
});

test("repository and legacy channel names stay independent", () => {
  for (const [platform, tag] of [["x86_64", "repo-stable"], ["arm64", "repo-arm64-stable"],
    ["mac-intel", "repo-mac-intel-stable"], ["apple-silicon", "repo-apple-silicon-stable"],
    ["snapdragon", "repo-snapdragon-stable"]]) {
    const output = execFileSync("bash", ["-c", "source scripts/lib.sh; source scripts/repo.sh; release_tag stable"],
      {cwd: join(import.meta.dirname, ".."), env: {...process.env, CROWNOS_PLATFORM: platform}});
    assert.equal(output.toString().trim(), tag);
  }
});

test("capacity counts all stored versions and refuses an immutable collision", () => {
  const files = [{key: "test.iso", size: 5, sha256: hash("bytes")}];
  const versions = [{fileName: "other", contentLength: 10}];
  assert.throws(() => checkSpace(versions, files, 14), /budget|Limit/);
  versions.push({fileName: "test.iso", action: "upload", contentLength: 5, fileInfo: {sha256: hash("bytes")}});
  assert.deepEqual(checkSpace(versions, files, 15), []);
  assert.throws(() => checkSpace(versions, [{...files[0], sha256: hash("more")}], 20), /conflict/);
});

test("multipart delivery uploads exact slices in order and checks the result", async t => {
  const {directory} = await fixture(t);
  const chunks = [];
  const bucket = {
    api: async (method, payload) => {
      if (method === "start_large_file") return {fileId: "id"};
      if (method === "get_upload_part_url") return {uploadUrl:"https://example.com/parts"};
      assert.equal(method, "finish_large_file");
      assert.equal(payload.partSha1Array.length, 3);
    },
  };
  t.mock.method(globalThis, "fetch", async (_, {body, headers}) => {
    const bytes = Buffer.from(await new Response(body).arrayBuffer());
    chunks.push(bytes);
    assert.equal(headers["X-Bz-Part-Number"], String(chunks.length));
    return Response.json({contentLength: bytes.length, contentSha1: headers["X-Bz-Content-Sha1"]});
  });
  await upload(bucket, {path: join(directory, "live.iso"), size: 8}, 3);
  assert.equal(Buffer.concat(chunks).toString(), "live.iso");
});

test("a corrupt upload cannot advance the catalog, and a retry can resume", async t => {
  const {directory, build} = await fixture(t);
  const data = new Map(), versions = [];
  const bucket = {
    api: async method => {
      if (method === "list_file_versions") return {files: versions};
      assert.equal(method, "get_upload_url");
      return {uploadUrl: "https://example.com/upload"};
    },
    download: async fileId => JSON.parse(data.get(fileId)),
  };
  let corrupt = true;
  const stagedMirrors = [];
  t.mock.method(globalThis, "fetch", async (url, {body, headers}) => {
    if (body) {
      const path = decodeURIComponent(headers["X-Bz-File-Name"]);
      const bytes = Buffer.from(await new Response(body).arrayBuffer());
      data.set(path, bytes);
      versions.unshift({fileName:path, action:"upload", fileId:path, contentLength:bytes.length,
        fileInfo:{sha256:headers["X-Bz-Info-sha256"]}});
      return Response.json({contentLength: bytes.length, contentSha1: headers["X-Bz-Content-Sha1"]});
    }
    if (!url.startsWith(origin)) {
      if (url.includes("/payload/")) {
        stagedMirrors.push(url);
        return new Response(url.endsWith(".sfs") ? "hsqs-data" : "MZ-live");
      }
      return new Response(url.split("/").at(-1));
    }
    const path = url.slice(origin.length + 1);
    if (path.startsWith("catalog.")) return new Response(JSON.parse(data.get("catalog.current"))[path === "catalog.json" ? "catalog" : "signature"]);
    return new Response(corrupt ? "error" : data.get(path));
  });
  await verifyMirrors(build);
  assert.deepEqual(stagedMirrors, build.entries[0].payload.map(file =>
    "https://downloads.sourceforge.net/project/crownos/installers-x86_64-v1.2.3/payload/" + file.path));
  const options = {...signingKeys(), limit:50000, bootstrap:true};
  await assert.rejects(promote(bucket, build, directory, {...options,bootstrap:false}), /bootstrap/);
  await assert.rejects(promote(bucket, build, directory, options), /mismatch|oversized/);
  assert(!data.has("catalog.current"));
  corrupt = false;
  await promote(bucket, build, directory, options);
  assert.equal(validated(JSON.parse(data.get("catalog.current")), options.publicKey).sequence, 1);
  await promote(bucket, build, directory, options);
  assert.equal(versions.filter(file => file.fileName === "catalog.current").length, 1);
});
