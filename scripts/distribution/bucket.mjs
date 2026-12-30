import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import { check } from "./candidate.mjs";

const version = "b2api/v4";
const defaultPartSize = 96 * 1024 * 1024;

async function json(url, options) {
  const response = await fetch(url, { ...options, redirect: "error" });
  if (!response.ok) {
    await response.body?.cancel();
    throw new Error(`storage request failed: ${response.status}`);
  }
  return response.json();
}

export async function authorize(keyId, applicationKey) {
  check(keyId && applicationKey, "B2 credentials are missing");
  const authorization = Buffer.from(`${keyId}:${applicationKey}`).toString("base64");
  const account = await json(`https://api.backblazeb2.com/${version}/b2_authorize_account`,
    { headers: { Authorization: "Basic " + authorization } });
  const { apiUrl, downloadUrl, allowed } = account.apiInfo.storageApi;
  check(allowed.buckets?.length === 1 && !allowed.namePrefix, "use a key restricted to one bucket");
  const bucketId = allowed.buckets[0].id;
  const headers = { Authorization: account.authorizationToken };
  return {
    api: (method, params) => json(`${apiUrl}/${version}/b2_${method}`, {
      method: "POST", headers: {...headers, "Content-Type": "application/json"},
      body: JSON.stringify({bucketId, ...params}),
    }),
    download: fileId => json(`${downloadUrl}/${version}/b2_download_file_by_id?fileId=${encodeURIComponent(fileId)}`, { headers }),
  };
}

export async function listVersions(bucket) {
  const versions = [];
  let startFileName, startFileId;
  do {
    const page = await bucket.api("list_file_versions", { startFileName, startFileId, maxFileCount: 1000 });
    versions.push(...page.files);
    startFileName = page.nextFileName;
    startFileId = page.nextFileId;
  } while (startFileName);
  return versions;
}

export function checkSpace(versions, files, limit) {
  check(Number.isSafeInteger(limit) && limit > 0, "invalid B2 budget");
  const remaining = [];
  const used = versions.reduce((sum, file) => sum + file.contentLength, 0);
  let required = used;
  for (const file of files) {
    const previous = versions.find(remote => remote.fileName === file.key);
    if (previous && file.key !== "catalog.current") {
      check(previous.action === "upload" && previous.contentLength === file.size &&
        previous.fileInfo?.sha256 === file.sha256, `immutable release conflict for ${file.key}`);
      continue;
    }
    required += file.size;
    remaining.push(file);
  }
  check(required <= limit, `B2 holds ${used} bytes. Need ${required} bytes with this release. Limit is ${limit}.`);
  return remaining;
}

async function part(bucket, file, start, end, fileId, partNumber) {
  const source = () => file.bytes || createReadStream(file.path, {start, end});
  const checksum = createHash("sha1");
  if (file.bytes) checksum.update(file.bytes);
  else for await (const bytes of source()) checksum.update(bytes);
  const digest = checksum.digest("hex");
  const fields = fileId ? { "X-Bz-Part-Number": String(partNumber) } : {
    "X-Bz-File-Name": encodeURIComponent(file.key),
    "Content-Type": "application/octet-stream",
    "X-Bz-Info-sha256": file.sha256,
  };
  for (let attempt = 0; ; attempt++) {
    try {
      const target = fileId
        ? await bucket.api("get_upload_part_url", {bucketId: undefined, fileId})
        : await bucket.api("get_upload_url", {});
      const result = await json(target.uploadUrl, {
        method: "POST", duplex: "half", body: source(),
        headers: {...fields, Authorization: target.authorizationToken, "X-Bz-Content-Sha1": digest,
          "Content-Length": String(end - start + 1)},
      });
      check(result.contentSha1 === digest && result.contentLength === end - start + 1, "upload checksum mismatch");
      return result;
    } catch (error) {
      // A timed-out single upload can already be visible. Reconcile it in the next job.
      if (!fileId || attempt >= 4) throw error;
      await delay(1000 * (2 ** attempt));
    }
  }
}

export async function upload(bucket, file, partSize = defaultPartSize) {
  if (file.size <= partSize) return part(bucket, file, 0, file.size - 1);
  const {fileId} = await bucket.api("start_large_file", {
    fileName: file.key, contentType: "application/octet-stream", fileInfo: {sha256: file.sha256},
  });
  const partSha1Array = [];
  try {
    for (let start = 0; start < file.size; start += partSize) {
      const end = Math.min(file.size, start + partSize) - 1;
      const result = await part(bucket, file, start, end, fileId, partSha1Array.length + 1);
      partSha1Array.push(result.contentSha1);
    }
    return await bucket.api("finish_large_file", {bucketId: undefined, fileId, partSha1Array});
  } catch (error) {
    await bucket.api("cancel_large_file", {bucketId: undefined, fileId}).catch(() => {});
    throw error;
  }
}
