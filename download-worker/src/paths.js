export const architectures = {
  x86_64: "x86_64",
  arm64: "aarch64",
  snapdragon: "aarch64",
  "mac-intel": "x86_64",
  "apple-silicon": "aarch64",
};

export const versionPattern = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
export const filePattern = /^[a-zA-Z0-9][a-zA-Z0-9._+-]{0,199}$/;
export const hashPattern = /^[0-9a-f]{64}$/;

export function allowedPayloadPath(platform, path) {
  if (platform === "x86_64") {
    return path === "crownos/x86_64/airootfs.sfs" ||
      /^crownos\/boot\/x86_64\/(vmlinuz-linux[-a-z0-9]*|initramfs-linux[-a-z0-9]*\.img)$/.test(path);
  }
  return (platform === "arm64" || platform === "snapdragon") &&
    (path === "crownos/aarch64/airootfs.sfs" || path === "crownos/boot/aarch64/crownos.efi");
}

export function mediaPath(path) {
  const [prefix, platform, release, hash, file, ...rest] = path.split("/");
  if (prefix !== "media" || !Object.hasOwn(architectures, platform) ||
      !release?.startsWith("v") || !versionPattern.test(release.slice(1)) ||
      !hashPattern.test(hash) || !file) return false;
  if (file === "payload") return allowedPayloadPath(platform, rest.join("/"));
  return !rest.length && filePattern.test(file);
}
