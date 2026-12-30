import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";

const root = join(import.meta.dirname, "..");

async function scratch(t) {
  const directory = await mkdtemp(join(tmpdir(), "legacy-"));
  t.after(() => rm(directory, {recursive:true,force:true}));
  return directory;
}

test("legacy publish retains the prior ISO, the catalog, unrelated files and the complete ARM tree", async t => {
  const directory = await scratch(t);
  const old = "crownos-2025.09.30-x86_64.iso";
  const previous = "crownos-2026.10.11-x86_64.iso";
  const current = "crownos-2026.11.03-x86_64.iso";
  const names = [old, old + ".sig", old + ".sha256", previous, previous + ".sig", previous + ".sha256",
    "catalog.current", "media/arm64/v2.3.4/test", "crownos-2025.06.01-aarch64.iso", "notes.md"];
  await writeFile(join(directory,"versions"), JSON.stringify({files:names.map((fileName,index) => ({
    fileName, action:"upload", fileId:"fixture-"+index, contentLength:15, uploadTimestamp:index,
  }))}));
  const files = [current, current+".sig", current+".sha256", "SHA256SUMS"];
  for (const file of files) await writeFile(join(directory, file), "local");
  const curl = `#!/usr/bin/env bash
set -euo pipefail
case "${"${!#}"}" in
    */b2_authorize_account) echo '{"authorizationToken":"fixture","apiInfo":{"storageApi":{"apiUrl":"fixture","bucketId":"bucket"}}}' ;;
    */b2_list_file_versions) cat versions ;;
    */b2_get_upload_url) echo '{"uploadUrl":"upload","authorizationToken":"fixture"}' ;;
    upload) echo '{"fileId":"new"}' ;;
    */b2_delete_file_version)
        while [[ "$1" != --data ]]; do shift; done
        echo "$2" | jq -r .fileName >> deleted ;;
    *) exit 1 ;;
esac
`;
  await writeFile(join(directory,"curl"), curl, {mode:0o755});
  await writeFile(join(directory,"sleep"), "#!/bin/sh\nexit 0\n", {mode:0o755});
  const run = budget => spawnSync(join(root, "scripts/b2-publish.sh"), files, {
    cwd: directory, env: {PATH: directory+":"+process.env.PATH, CROWNOS_B2_MAX_BYTES:budget,
      B2_APPLICATION_KEY:"fixture", B2_KEY_ID:"fixture"}, encoding:"utf8",
  });
  const full = run("150");
  assert.notEqual(full.status, 0);
  assert.match(full.stderr,/budget/);
  const published = run("1000");
  assert.equal(published.status, 0, published.stderr);
  const deleted = await readFile(join(directory,"deleted"),"utf8");
  assert.deepEqual(deleted.trim().split("\n"),names.slice(0,3));
});

test("repository publication requires the correct target package and native architecture", async t => {
  const directory = await scratch(t);
  const manifest = join(directory, "manifest.toml");
  const check = (platform = "arm64") => spawnSync("bash", ["-c", 'root=$PWD; source scripts/lib.sh; source scripts/repo.sh; check_repository_manifest "$1"', "check", manifest],
    {cwd:root, env:{...process.env,CROWNOS_PLATFORM:platform}, encoding:"utf8"});
  const data = 'platform="arm64"\narchitecture="aarch64"\npackages=["crownos-platform-arm64"]\n';
  await writeFile(manifest,data);
  const valid = check();
  assert.equal(valid.status, 0, valid.stderr);
  for (const changed of [data.replace("aarch64","x86_64"), data.replace("arm64","snapdragon"),
    data.replace("arm64\"]","snapdragon\"]"), data.replace("]",', "crownos-platform-mac-intel"]')]) {
    await writeFile(manifest,changed);
    assert.notEqual(check().status,0);
  }
  for (const [platform, architecture] of [["mac-intel", "x86_64"], ["apple-silicon", "aarch64"]]) {
    await writeFile(manifest, data.replaceAll("arm64", platform).replace("aarch64", architecture));
    const result = check(platform);
    assert.equal(result.status, 0, result.stderr);
    assert.notEqual(check().status, 0);
  }
});
