const architectures = {
  x86_64: "x86_64", arm64: "aarch64", snapdragon: "aarch64",
  "mac-intel": "x86_64", "apple-silicon": "aarch64",
};

export function repositoryAsset(pathname) {
  const path = pathname.split("/").slice(1);
  const platform = Object.hasOwn(architectures, path[0]) ? path.shift() : "x86_64";
  if (path.length === 1 && path[0] === "crownos.asc") path.unshift("stable");
  const [channel, ...asset] = path;
  if (!/^(stable|testing|v\d+\.\d+\.\d+)$/.test(channel)) return null;
  const file = asset.at(-1);
  if (asset.length === 1) {
    if (!/^(crownos\.asc|(manifest\.toml|notes\.md)(\.sig)?)$/.test(file)) return null;
  } else if (asset.length !== 2 || asset[0] !== architectures[platform] ||
      !/^(crownos\.(db|files)(\.tar\.zst)?|[a-zA-Z0-9][a-zA-Z0-9@._+:-]*\.pkg\.tar\.zst)(\.sig)?$/.test(file)) {
    return null;
  }
  const tag = platform === "x86_64" ? channel : `${platform}-${channel}`;
  return `https://github.com/Crown-OS/crownos-iso/releases/download/repo-${tag}/${file}`;
}

export default {
  fetch(request) {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response(null, { status: 405, headers: { Allow: "GET, HEAD" } });
    }
    const url = repositoryAsset(new URL(request.url).pathname);
    return url ? Response.redirect(url, 302) : new Response(null, { status: 404 });
  },
};
