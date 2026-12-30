import test from "node:test";
import assert from "node:assert/strict";
import worker from "../download-worker/src/index.js";
import { repositoryAsset } from "../repo-worker/src/index.js";

function request(path, options) {
  return worker.fetch(new Request("https://download.crownos.org/" + path, options), {}, {});
}

function mockBucket(t, get) {
  t.mock.method(globalThis, "fetch", async (url, options) => {
    if (url.endsWith("b2_authorize_account")) {
      return Response.json({authorizationToken: "fixture", apiInfo: {
        storageApi: {downloadUrl: "https://storage.example", bucketName: "test"},
      }});
    }
    const path = new URL(url).pathname.slice("/file/test/".length);
    return get(path, options);
  });
}

test("legacy and platform-qualified repository paths choose only matching release tags", () => {
  for (const path of ["/v1.0.0/manifest.toml", "/x86_64/v1.0.0/manifest.toml"]) {
    assert(repositoryAsset(path).endsWith("/repo-v1.0.0/manifest.toml"));
  }
  assert(repositoryAsset("/crownos.asc").endsWith("/repo-stable/crownos.asc"));
  assert(repositoryAsset("/arm64/testing/notes.md.sig").endsWith("/repo-arm64-testing/notes.md.sig"));
  assert(repositoryAsset("/snapdragon/v1.0.0/aarch64/crownos.db").endsWith("/repo-snapdragon-v1.0.0/crownos.db"));
  assert.equal(repositoryAsset("/apple-silicon/stable/aarch64/crownos.db"),
    "https://github.com/Crown-OS/crownos-iso/releases/download/repo-apple-silicon-stable/crownos.db");
  assert(repositoryAsset("/mac-intel/stable/x86_64/crownos-base-1.0.0-1-any.pkg.tar.zst.sig")
    .endsWith("/repo-mac-intel-stable/crownos-base-1.0.0-1-any.pkg.tar.zst.sig"));
  for (const path of ["/stable/aarch64/crownos.db", "/mac-intel/testing/aarch64/crownos.db",
    "/snapdragon/custom/aarch64/crownos.db", "/arm64/v1.1.0/aarch64/anything"]) {
    assert.equal(repositoryAsset(path), null);
  }
});

test("the download domain routes platform files without using legacy host redirects", async () => {
  for (const platform of ["arm64", "snapdragon", "mac-intel", "apple-silicon", "x86_64"]) {
    const x86 = platform === "x86_64";
    const tag = x86 ? "repo-stable" : `repo-${platform}-stable`;
    const arch = x86 || platform === "mac-intel" ? "x86_64" : "aarch64";
    for (const file of ["manifest.toml", "manifest.toml.sig", "notes.md", `${arch}/crownos.db`]) {
      const path = `repo/${platform}/stable/${file}`;
      const response = await request(path, {method: "HEAD"});
      assert.equal(response.status, 302);
      assert.equal(response.headers.get("Location"),
        `https://github.com/Crown-OS/crownos-iso/releases/download/${tag}/${file.split("/").at(-1)}`);
    }
  }
  assert.equal((await request("repo/arm64/stable/x86_64/crownos.db")).status, 404);
  assert.equal((await request("repo/fake/stable/manifest.toml")).status, 404);
  assert.equal((await request("repo/arm64/stable/manifest.toml", {method: "POST"})).status, 405);
});

test("absent catalogs are unpublished and storage failures remain unavailable", async t => {
  let status = 404;
  mockBucket(t, () => new Response(null, {status}));
  for (const name of ["catalog.json", "catalog.sig"]) {
    const response = await request(name);
    assert.equal(response.status, 404);
    assert.equal(response.headers.get("Access-Control-Allow-Origin"), "*");
  }
  status = 502;
  assert.equal((await request("catalog.json")).status, 503);
});

test("the two catalog endpoints share the exact signed bytes and expose no private pointer", async t => {
  const envelope = {catalog: '{"schema_version":1}\n', signature: "ab".repeat(64)};
  mockBucket(t, path => {
    assert.equal(path, "catalog.current");
    return Response.json(envelope);
  });
  const catalog = await request("catalog.json");
  assert.equal(await catalog.text(), envelope.catalog);
  const signature = await request("catalog.sig");
  for (const response of [catalog, signature]) {
    assert.equal(response.headers.get("Access-Control-Allow-Origin"), "*");
    assert.equal(response.headers.get("Access-Control-Expose-Headers"), "X-CrownOS-Signature");
    assert.equal(response.headers.get("X-CrownOS-Signature"), envelope.signature);
  }
  assert.equal(await signature.text(), envelope.signature);
  assert.equal(await (await request("catalog.sig", {method:"HEAD"})).text(), "");
  assert.equal((await request("catalog.current")).status, 404);
  assert.equal((await request("catalog.sig", {method:"POST"})).status, 405);
  envelope.signature = "invalid";
  assert.equal((await request("catalog.json")).status, 503);
});

test("legacy latest skips ARM images and keeps the x86 URLs", async t => {
  const iso = "crownos-2026.12.30-x86_64.iso";
  mockBucket(t, path => {
    if (path === "SHA256SUMS") return new Response(`${"a".repeat(64)}  crownos-aarch64.iso\n${"b".repeat(64)}  ${iso}\n`);
    assert.equal(path, iso);
    return new Response("x", {status:206, headers:{"Content-Range":"bytes 0-0/55", "x-bz-file-id":"old"}});
  });
  const facts = await (await request("latest.json")).json();
  assert.equal(facts.name, iso);
  assert.equal(facts.size, 55);
  assert.equal(facts.sha256, "b".repeat(64));
  for (const suffix of ["", ".sig", ".sha256"]) {
    const response = await request("latest" + suffix);
    assert.equal(response.status, 302);
    assert.equal(response.headers.get("Location"), facts.url + suffix);
  }
});

test("resume a staged payload and refuse unrecognized media paths", async t => {
  const base = "media/arm64/v1.2.3/" + "a".repeat(64);
  const key = base + "/payload/crownos/boot/aarch64/crownos.efi";
  mockBucket(t, (path, options) => {
    assert.equal(path, key);
    const range = options.headers.Range;
    assert(["bytes=0-0", "bytes=2-5"].includes(range));
    return new Response(range === "bytes=0-0" ? "a" : "cdef", {status:206, headers:{
      "Content-Range": range.replace("=", " ") + "/20", "x-bz-file-id":"fixture",
    }});
  });
  const response = await request(key, {headers:{Range:"bytes=2-5"}});
  assert.equal(response.status, 206);
  assert.equal(response.headers.get("content-range"), "bytes 2-5/20");
  assert.equal(response.headers.get("x-bz-file-id"), null);
  assert.equal(await response.text(), "cdef");
  for (const path of [base + "/payload/crownos/boot/x86_64/vmlinuz-linux",
    "anything/here", base + "/payload/readme", base + "/%2e%2e%2fthing", "media/a/v1/foo.iso"]) {
    assert.equal((await request(path)).status, 404);
  }
});

test("large staged payloads advertise byte ranges and honor the file revision", async t => {
  const key = "media/snapdragon/v1.0.0/" + "b".repeat(64) + "/payload/crownos/aarch64/airootfs.sfs";
  mockBucket(t, path => {
    assert.equal(path, key);
    return new Response("h", {status:206, headers:{
      "Content-Range": "bytes 0-0/2000000000", "x-bz-file-id":"revision",
    }});
  });
  const range = (value, etag) => request(key, {method:"HEAD", headers:{Range:value, "If-Range":etag}});
  const partial = await range("bytes=1000000000-", '"revision"');
  assert.equal(partial.status, 206);
  assert.equal(partial.headers.get("Accept-Ranges"), "bytes");
  assert.equal(partial.headers.get("Content-Range"), "bytes 1000000000-1999999999/2000000000");
  assert.equal(partial.headers.get("Content-Length"), "1000000000");
  assert.equal((await range("bytes=2000000000-", '"revision"')).status, 416);
  assert.equal((await range("bytes=1000000000-", '"retired"')).status, 200);
});
