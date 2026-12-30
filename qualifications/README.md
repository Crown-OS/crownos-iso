# Publish a qualified distribution

This repository maintains the [existing x86 ISO channel](../docs/publishing.md)
and the independent installer catalog. The catalog can contain one release of
each platform. Both the Windows and Linux entries of a platform use the same
live image and different native assistants. Apple Silicon uses Aurora's signed
catalog in place of a USB image.

## Prepare the release

Use Node.js 24.2 or later, Bash, jq and GNU coreutils. Run
`node --test tests/distribution*.mjs` in the repository. These tests use only
synthetic files, fresh test signing keys and local storage doubles.

1. Use an exact `crownos-iso` release tag that includes the changes for the
   selected platform. Keep x86 packages byte-identical to the
   `repo-v<version>` release. Each other platform has its own release chain.
2. Build a `distribution-<platform>` Actions artifact. Put `release.json`,
   the signed native assistants and the image at its root. Use the formats
   below. Leave out GPG signatures and checksums. The promotion job adds them.
3. For PC images, extract only the required payload files from the same
   tested image. Preserve their relative paths, starting with `crownos/`,
   inside the artifact's `payload/` directory. Run the command below.
   Copy the resulting JSON array into the `payload` field. Mac releases have
   no PC staging files. Use an empty array for both Mac platforms.
4. Also upload a `repo-<platform>` Actions artifact from the same run. Put
   the exact tested `*.pkg.tar.zst` files at its root. Apple Silicon uses
   its own signed package pipeline and does not need this artifact.
5. Compute both digests below. Keep the release artifact available until
   qualification and promotion finish.

```sh
node scripts/catalog.mjs payload arm64 build/payload payload.json
node scripts/catalog.mjs candidate build/release.json build candidate.json
scripts/repository-digest.sh package-directory
```

The candidate digest covers the two download URLs, models, versions,
limitations, file sizes and hashes, including the exact live payload. Run
the candidate command again after any change. This example uses a synthetic
model and cannot qualify a real device.

```json
{
  "platform": "arm64",
  "version": "1.2.3",
  "status": "preview",
  "minimum_assistant": "0.1.0",
  "models": ["Synthetic-Board-A"],
  "windows_models": ["Synthetic-Board-A"],
  "guide": "https://crownos.org/download",
  "limitations": ["This example has no hardware qualification."],
  "image": "crownos-arm64.img",
  "assistants": {"windows": "migration-arm64.exe", "linux": "migration-arm64.tar.zst"},
  "payload": []
}
```

| Platform | Image | Required hosts | Models |
|---|---|---|---|
| `x86_64` | ISO | windows, linux | Empty for a generic UEFI PC, or exact identifiers |
| `arm64` | IMG or ISO | windows, linux | Exact supported UEFI boards |
| `snapdragon` | IMG or ISO | windows, linux | Exact supported laptop models |
| `mac-intel` | ISO | macos | Exact supported Intel Macs |
| `apple-silicon` | Signed Aurora JSON with pinned image URLs | macos | Exact supported Apple Silicon Macs |

For `arm64` and `snapdragon`, the build selects the names in `models` that
also occur in `crownos/aarch64/windows-models` on the image. It puts them in
`windows_models`. Include at least one tested Windows product name in each
of these releases. Linux can also use the first compatible string of a
device tree. Omit `windows_models` for all other platforms.

Windows uses a signed EXE. Linux uses a tar.gz, tar.xz, tar.zst or AppImage.
Mac uses a signed and notarized PKG with the helper. Each artifact's
`signature` URL points to a detached binary OpenPGP signature from the
ISO release key. The catalog itself has a separate Ed25519 signature.
Both versions in the example take the form X.Y.Z.
A preview can become stable at the same version
only if the status is the only change. A preview cannot displace a stable
release. An unavailable platform has no active entry.

## Record the results

For each physical model and source OS, record the test results and the link
to the hardware test report. For a generic PC, use the tested PC model name
in the results. Record installation time, peak memory, download size and
boot time in the linked report. Use synthetic disks and accounts. Do not
include serial numbers or personal files.

Add `qualifications/<platform>/v<version>.json` to a reviewed pull request.
Use the run identifier in the form `Crown-OS/crownos:123456`. Set
`candidate_sha256` and `repository_sha256` to the two digests above. Omit
`repository_sha256` only for Apple Silicon. Each result must have
`host`, `model` and an HTTPS URL in `report`. Set each flag to true only
after its test passes. The following incomplete report blocks promotion.

```json
{
  "run": "Crown-OS/crownos:123456",
  "candidate_sha256": "",
  "repository_sha256": "",
  "results": [{
    "host": "windows",
    "model": "Synthetic-Board-A",
    "report": "",
    "physical": false,
    "installation": false,
    "original_os": false,
    "reboot": false,
    "graphics": false,
    "input": false,
    "network": false,
    "suspend": false,
    "recovery": false,
    "interruption": false,
    "upgrade": false,
    "rollback": false,
    "signing": false,
    "data_integrity": false
  }]
}
```

Run the gate without uploading anything.

```sh
node scripts/catalog.mjs candidate build/release.json build candidate.json \
  qualifications/arm64/v1.2.3.json Crown-OS/crownos:123456
```

## Configure the release environment

- Protect the `distribution` GitHub environment and the release tags. Require
  an independent reviewer for hardware reports and the deployment.
- Configure the [package, ISO, B2 and SourceForge credentials](../docs/publishing.md).
  The cross-repository `CROWNOS_SOURCES_TOKEN` needs Actions read access to
  the source run. Use a private B2 bucket and an application key restricted
  to that bucket. Keep all versions of `catalog.current`. The publisher
  verifies old signed inventories before it considers removing any files.
- Set the secret `CROWNOS_CATALOG_SEED` to the distribution Ed25519 seed and
  the variable `CROWNOS_CATALOG_PUBLIC_KEY` to its public key. Each is 64
  lowercase hex digits. Keep the seed out of builds. Embed the same public
  key in the assistants and website. Aurora uses its separate inner key.
- Set `CROWNOS_B2_MAX_BYTES` to the approved bucket budget in bytes. The
  default is 10,000,000,000. Allow space for all versions already stored and
  a complete incoming release, including separate staging files. A budget
  failure stops publication before any B2 write.
- Deploy the worker from `download-worker/` using the existing read-only
  bucket key. Deploy the worker from `repo-worker/` on the proxied
  `repo.crownos.org` DNS record for legacy clients. Use the same commit
  for both workers. New clients use `https://download.crownos.org/repo/`
  followed by the platform and channel. Check that a platform manifest
  and its packages both redirect to the same GitHub tag before release.

## Promote and recover

Run **Promote a qualified distribution** from `main`. Select the repository,
platform and successful build run ID. Choose bootstrap only for the first
catalog. Keep the qualified files unchanged. The workflow checks the report
before it can sign the release. It publishes an immutable package archive,
then the assistant and image mirrors. It verifies their contents and the
uploaded B2 media. It switches the catalog with one object write and checks
the public responses. Stable promotion then advances the target's package
channel. The existing x86 tag release and Aurora jobs own their own channels.

The worker serves the exact bytes at `/catalog.json` and the detached hex
signature at `/catalog.sig`. The JSON response also includes the signature
in `X-CrownOS-Signature`. A client making two requests must verify the pair
and fetch both again if promotion occurs between requests. A client must
reject invalid signatures. Download files from the signed URLs. The payload
files use the image directory followed by `payload/<path>`. This also works
at `https://downloads.sourceforge.net/project/crownos/installers-<platform>-v<version>/payload/<path>`.
The publisher downloads each staged file from both hosts and checks its
size and SHA-256 digest before catalog promotion.

A retry reuses matching stored data and signatures. If the catalog already
contains the same candidate, the sequence stays unchanged. Repair a failed
mirror or incomplete upload and rerun the same job. Never overwrite a
published image with different bytes. For a defective release, publish a
new, tested version. Restore working installations through their tested
boot recovery process.

The cleanup step can remove only files from an earlier signed inventory
of the same platform. It preserves the active release and at least the last
two stable versions. Rapid consecutive releases can leave extra files until
a later promotion. The flat x86 publisher manages only the legacy ISO name
and its sidecars. Package archives stay available for updates.
