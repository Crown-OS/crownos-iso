import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { lstat, open, readdir, realpath } from "node:fs/promises";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import {
  allowedPayloadPath, architectures, filePattern, hashPattern, versionPattern,
} from "../../download-worker/src/paths.js";

export const origin = "https://download.crownos.org";
export const hosts = {
  x86_64: ["windows", "linux"], arm64: ["windows", "linux"], snapdragon: ["windows", "linux"],
  "apple-silicon": ["macos"], "mac-intel": ["macos"],
};
const formats = { windows: /\.exe$/, linux: /\.(tar\.(gz|zst|xz)|AppImage)$/, macos: /\.pkg$/ };
const validText = value => typeof value === "string" && !!value.trim() && value === value.trim();

export function check(expression, message) {
  if (!expression) throw new Error(message);
}

export function hash(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

export async function fileDetails(directory, relative) {
  const root = await realpath(directory);
  const path = join(root, relative);
  const stat = await lstat(path);
  check(stat.isFile() && stat.size > 0 && await realpath(path) === path, `invalid release file: ${relative}`);
  const digest = createHash("sha256");
  for await (const bytes of createReadStream(path)) digest.update(bytes);
  return { size: stat.size, sha256: digest.digest("hex") };
}

async function payloadPaths(platform, root) {
  check(Object.hasOwn(hosts, platform), "unknown platform");
  if (platform === "mac-intel" || platform === "apple-silicon") return [];
  if (platform !== "x86_64") return ["crownos/boot/aarch64/crownos.efi", "crownos/aarch64/airootfs.sfs"];
  const boot = "crownos/boot/x86_64";
  const names = await readdir(join(root, boot));
  const kernels = names.filter(name => name.startsWith("vmlinuz-"));
  check(kernels.length === 1, "expected one live kernel");
  const kernel = kernels[0].slice("vmlinuz-".length);
  return [`${boot}/vmlinuz-${kernel}`, `${boot}/initramfs-${kernel}.img`, "crownos/x86_64/airootfs.sfs"];
}

export async function payloadFiles(platform, root) {
  const payload = [];
  for (const path of await payloadPaths(platform, root)) {
    check(allowedPayloadPath(platform, path), `unexpected payload path: ${path}`);
    const file = await fileDetails(root, path);
    check(file.size < 2 ** 32, `file too large for FAT32: ${path}`);
    const handle = await open(join(root, path));
    try {
      const { buffer } = await handle.read({ length: 4 });
      if (path.endsWith(".sfs")) check(buffer.subarray(0, 4).toString() === "hsqs", "expected SquashFS");
      else if (!path.endsWith(".img")) check(buffer.subarray(0, 2).toString() === "MZ", "expected EFI executable");
    } finally {
      await handle.close();
    }
    payload.push({ path, ...file });
  }
  return payload;
}

function requireTextArray(values, field) {
  check(Array.isArray(values) && values.every(validText) &&
    values.length === new Set(values).size, `invalid ${field}`);
}

export async function candidate(release, directory) {
  const { platform, version, status, minimum_assistant, models, guide, limitations, image, assistants } = release;
  check(Object.hasOwn(hosts, platform) && validText(platform), "unknown platform");
  for (const value of [version, minimum_assistant]) {
    check(validText(value) && versionPattern.test(value) && value.split(".").every(n => Number.isSafeInteger(+n)),
      "expected a numeric version X.Y.Z");
  }
  check(["stable", "preview"].includes(status), "only tested builds can be released");
  check(status === "stable" || !hosts[platform].includes("macos"), "Mac installers select stable releases only");
  requireTextArray(models, "models");
  check((platform === "x86_64" || models.length) && models.every(model => !/[?*]|^qcom,|^apple,t/.test(model)),
    "explicit model identifiers required");
  const windowsModels = release.windows_models;
  if (platform === "arm64" || platform === "snapdragon") {
    requireTextArray(windowsModels, "windows_models");
    check(windowsModels.length && windowsModels.every(model => models.includes(model)),
      "select at least one qualified Windows product name from the image");
  } else {
    check(windowsModels === undefined, "windows_models is only for ARM PC media");
  }
  requireTextArray(limitations, "limitations");
  check(validText(guide) && /^https:\/\/(www\.)?crownos\.org\/[^#]*$/.test(guide), "expected a CrownOS guide URL");
  check(validText(image) && filePattern.test(image) &&
    (platform === "apple-silicon" ? image.endsWith(".json") : /\.(iso|img)$/.test(image)), "invalid image name");
  check(assistants && isDeepStrictEqual(Object.keys(assistants).sort(), [...hosts[platform]].sort()),
    "expected a native assistant for each host");
  if (!platform.startsWith("mac-") && platform !== "apple-silicon") {
    const root = join(await realpath(directory), "payload");
    check(await realpath(root) === root, "payload root must stay inside the build");
  }
  const payload = await payloadFiles(platform, join(directory, "payload"));
  check(isDeepStrictEqual(payload, release.payload), "signed payload must match the extracted live files");
  const tag = `installers-${platform}-v${version}`;
  async function artifact(name, mirror) {
    const details = await fileDetails(directory, name);
    const url = `${origin}/media/${platform}/v${version}/${details.sha256}/${name}`;
    return { url, mirrors: [mirror], ...details, signature: url + ".sig" };
  }
  const media = await artifact(image,
    `https://downloads.sourceforge.net/project/crownos/${tag}/${image}`);
  const entries = [];
  for (const host of hosts[platform]) {
    const name = assistants[host];
    check(validText(name) && filePattern.test(name) && formats[host].test(name), `invalid ${host} installer name`);
    const assistant = await artifact(name,
      `https://github.com/Crown-OS/crownos-iso/releases/download/${tag}/${name}`);
    check(assistant.size < 2 ** 31, "assistant exceeds the release asset limit");
    entries.push({
      host, architecture: architectures[platform], platform,
      models: host === "windows" && windowsModels ? windowsModels : models, status, version, minimum_assistant,
      handoff_version: 2, limitations, guide, assistant, image: media, payload,
    });
  }
  return { entries };
}

export function qualified(build, report, run) {
  const first = build.entries[0];
  check(report.run === run && report.candidate_sha256 === hash(serialize(build)), "qualification does not match run or files");
  check(Array.isArray(report.results), "missing hardware results");
  const tests = ["installation", "original_os", "reboot", "graphics", "input", "network",
    "suspend", "recovery", "interruption", "upgrade", "rollback", "signing", "data_integrity"];
  for (const entry of build.entries) {
    for (const model of entry.models.length ? entry.models : [null]) {
      const verified = report.results.some(result =>
        result.host === entry.host && validText(result.model) && (!model || result.model === model) &&
        result.physical === true && tests.every(test => result[test] === true) &&
        validText(result.report) && result.report.startsWith("https://"));
      check(verified, `hardware evidence missing for ${first.platform} ${entry.host} ${model ?? "PC"}`);
    }
  }
  if (report.repository_sha256 !== undefined) check(hashPattern.test(report.repository_sha256), "bad repository digest");
}

export function serialize(value) {
  return JSON.stringify(value) + "\n";
}

export function releaseFiles({entries}) {
  const files = new Map();
  for (const entry of entries) {
    for (const artifact of [entry.image, entry.assistant]) {
      if (!artifact) continue;
      const key = new URL(artifact.url).pathname.slice(1);
      const path = key.split("/").at(-1);
      files.set(key, {path, sha256: artifact.sha256, size: artifact.size});
      for (const suffix of [".sig", ".sha256"]) files.set(key + suffix, {path: path + suffix});
    }
    for (const file of entry.payload) {
      const path = "payload/" + file.path;
      files.set(new URL(path, entry.image.url).pathname.slice(1), {...file, path});
    }
  }
  return files;
}
