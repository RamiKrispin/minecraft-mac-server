# Version pins

**Status:** Approved by the operator on 2026-12-05 (decision 1, option A). Checked on 2026-12-05. `java -version` in a container has not been run yet.

`config/versions.env` is the single machine-readable record of the pins. This file explains them and holds the evidence.

## Pinned set

The decision is recorded in `ai/plans/v0.0.1-plan.md`.

| Item | Pin | Details |
|---|---|---|
| Container image | `itzg/minecraft-server:2026.11.1-java25` | Latest itzg release, published 2026-11-23 |
| Image index digest | `sha256:0634ff76eee896c7e9760a35117d24fad394857d10bc8c1d9bc7f7ff7deef3c2` | Multi-arch index |
| ARM64 manifest | `sha256:5422bfceb2bbe80f27892fffada6b2f61058a3bd55947667b4f307c11fb68261` | `linux/arm64` |
| Java | major 25 | Image config reports `jdk-25.0.5.1+2` (indirect, see below) |
| Minecraft | 26.3 | Released 2026-09-15; Mojang metadata requires Java 25 |
| Paper | build 273, channel `STABLE` | Built 2026-12-01T09:41:35Z |
| Paper jar | `paper-26.3-273.jar`, 55322066 bytes | SHA-256 `2279e4e07120679c8847eee24565b37494b8189b7fd9f33767a3757f2f041364`, as published by the API; the jar was not downloaded |

## How the image takes the pins

At tag `2026.11.1`, the image passes `VERSION` (set it from `MINECRAFT_VERSION`) and `PAPER_BUILD` to its Paper installer when `TYPE=PAPER`. `PAPER_CHANNEL` defaults to `default`; the docs say experimental builds need `PAPER_CHANNEL=experimental`. Build 273 is `STABLE`, so leave it unset. Do not set `PAPER_DOWNLOAD_URL` or `PAPER_CUSTOM_JAR`, which bypass the version and build pins.

## Notes for choosing

- Paper marks 26.3 `SUPPORTED` and 26.2 `UNSUPPORTED` (support ended 2026-11-03). The first `STABLE` 26.3 build is 175 (2026-10-11).
- A world upgraded to 26.3 cannot be downgraded ([Paper 26.3 announcement](https://papermc.io/news/26-3)). Rollback means restoring a pre-upgrade backup.
- For 0.2.0: the Geyser wiki lists Java 26.3 as the supported version, and says a server on another version needs ViaVersion. The Floodgate setup page lists Paper/Spigot but no Minecraft versions. Neither bridge was installed or tested. Their builds are recorded separately.
- The itzg 2026.11.1 notes include a Java4Shell fix in the base image. Public reports say that flaw affects x86-64 CPUs with AVX-512, not ARM64; this was not checked against an official OpenJDK advisory.

## Sources

- Paper downloads API: <https://fill.papermc.io/v3/projects/paper/versions/26.3>, <https://fill.papermc.io/v3/projects/paper/versions/26.3/builds/273>
- Paper docs: <https://docs.papermc.io/paper/getting-started/> (26.1 and later use Java 25), <https://docs.papermc.io/misc/downloads-service/> (use stable builds)
- Mojang version manifest: <https://piston-meta.mojang.com/mc/game/version_manifest_v2.json>
- itzg release: <https://github.com/itzg/docker-minecraft-server/releases/tag/2026.11.1>
- itzg Paper docs and script at the pinned tag: <https://github.com/itzg/docker-minecraft-server/blob/2026.11.1/docs/types-and-platforms/server-types/paper.md>, <https://github.com/itzg/docker-minecraft-server/blob/2026.11.1/scripts/start-deployPaper>
- itzg image tags: <https://docker-minecraft-server.readthedocs.io/en/latest/versions/java/>
- Docker Hub registry: `registry-1.docker.io/v2/itzg/minecraft-server`
- Geyser: <https://geysermc.org/wiki/geyser/supported-versions/>, <https://geysermc.org/wiki/geyser/setup/>; Floodgate: <https://geysermc.org/wiki/floodgate/setup/>

## Verification

Run from the repository root.

### ARM64 manifest (passed)

```sh
. config/versions.env
docker manifest inspect "$MINECRAFT_IMAGE" | jq -c '.manifests[]|{p:(.platform.os+"/"+.platform.architecture),digest}'
```

```text
{"p":"linux/amd64","digest":"sha256:d730a1978d4a0e5ae5852784a29e4692864a051a47ba9ef8e43228c9bbafb3e2"}
{"p":"linux/arm64","digest":"sha256:5422bfceb2bbe80f27892fffada6b2f61058a3bd55947667b4f307c11fb68261"}
{"p":"linux/riscv64","digest":"sha256:2e5f8ef60d44243e0752f0109986a2848775e8305fd5ca6122f090f79512ec64"}
```

`docker buildx imagetools inspect` on the same reference reported index digest `sha256:0634ff76...f3c2` and the same three platforms. A SHA-256 of the index body fetched from the registry API matched that digest.

### Paper build (passed)

```sh
curl -sS -A "version-check-client/1.0" https://fill.papermc.io/v3/projects/paper/versions/26.3/builds/273 \
  | jq -c '{id,channel,time,sha256:.downloads["server:default"].checksums.sha256,size:.downloads["server:default"].size,name:.downloads["server:default"].name}'
```

```text
{"id":273,"channel":"STABLE","time":"2026-12-01T09:41:35Z","sha256":"2279e4e07120679c8847eee24565b37494b8189b7fd9f33767a3757f2f041364","size":55322066,"name":"paper-26.3-273.jar"}
```

### Docker engine (not running)

```sh
docker info --format '{{.ServerVersion}}'
```

```text
failed to connect to the docker API at unix://$HOME/.docker/run/docker.sock; check if the path is correct and if the daemon is running: dial unix $HOME/.docker/run/docker.sock: connect: no such file or directory
```

Exit status 1. The home directory path is replaced with `$HOME`.

### Java runtime (blocked)

**Blocker:** the Docker engine was not running, so the image was not pulled and `java -version` was not run. Start Docker Desktop, then run:

```sh
. config/versions.env
docker pull --platform linux/arm64 "$MINECRAFT_IMAGE"
docker run --rm --network none --entrypoint java "$MINECRAFT_IMAGE" -version
```

This runs only `java`: it does not start the server or accept the EULA. Expect major version 25.

**Indirect evidence only:** the ARM64 image config blob (`sha256:edc38b673b4ab6d71d5030dcdcb21ad59f9c0f8b9cdf4ac3dcf5adf25065a4ed`) sets `JAVA_VERSION=jdk-25.0.5.1+2`, and its build history fetches the Temurin 25 aarch64 JRE.

**Download size:** the ARM64 manifest lists 25 layers totalling 364549699 compressed bytes (about 365 MB), plus a 20672-byte config. The size on disk after unpacking was not measured.

## Not verified

- `java -version` in a container (blocked above).
- That the image installs Paper 26.3 build 273 and that the server boots. That is a 0.0.2 check and needs explicit EULA acceptance.
- Geyser and Floodgate behaviour on this set (0.2.0).
