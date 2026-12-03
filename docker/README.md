# Docker Build

Docker images for SwiftStateTree servers, with clear separation between **build image** and **run image**. Designed for CI/CD and Kubernetes deployment.

## Image Types

| Image | Purpose | Use Case |
|-------|---------|----------|
| **Build image** | Full Swift toolchain for compilation | CI pipelines, local builds |
| **Run image** | Runtime only (`swift:<tag>-noble-slim`: Swift runtime libs and Foundation's system packages, no compiler) | Deployment, Kubernetes |

Run images use the `swift:<tag>-noble-slim` image of the builder's toolchain: the Swift runtime libraries and the system packages Foundation needs (libicu, libcurl, libxml2, tzdata, ca-certificates), with no compiler. There is no hand-kept `apt-get` list and no copy of the runtime libraries from the builder.

The builder stage is pinned by digest, to the same `swift:<tag>@sha256:…` as CI. The runtime stage is pinned by its own digest, the slim image's (`SLIM_PIN` in `scripts/check-ci-image-pin.sh`; read it with `docker buildx imagetools inspect swift:<tag>-noble-slim`). The two digests move together when the toolchain is bumped, and `scripts/check-ci-image-pin.sh` checks both: the builder's digest against the workflows' pin, the slim digest against `SLIM_PIN`, and the slim tag against the workflows' tag plus `-slim`.

The digest pin has a cost: it freezes the runtime image's OS and security packages (libicu, libcurl, libxml2, tzdata, ca-certificates) at the day swift-docker built that image, until the pin moves: on a toolchain bump, or when the same tag is re-resolved after swift-docker rebuilds it (it rebuilt `6.4.3-noble-slim` on 2026-12-02), which picks up OS fixes without a toolchain change. The hand-built `ubuntu:24.04` stage took the current Ubuntu packages on every rebuild. This is accepted because the pin makes the image reproducible and the toolchain bumps regularly; a rebuild alone does not pick up Ubuntu security fixes. See [the measurement and the trade-off](../Notes/solutions/2026-11-28-an-official-slim-runtime-image-isnt-smaller-and-a-digest-pin-freezes-its-os-updates.md).

### Why not as small as Node Alpine?

| Factor | Node | Swift (this project) |
|--------|------|----------------------|
| **Alpine** | Official `node:alpine` (~40MB); single runtime binary. | No official Swift Alpine. Swift uses glibc and dynamic Swift runtime libs (~50–80MB of `.so`). |
| **Static binary** | Not required for Node. | `--static-swift-stdlib` exists but still needs system libs (libicu, libcurl). Fully static/musl is a Swift 6+ feature and not used here. |
| **Result** | Can be ~40MB with Alpine. | Run image is the toolchain's `-noble-slim` image plus the binary (see the sizes `docker image ls` reports). |

To get closer to “Alpine small” you’d need either (1) official Swift support for Alpine/musl, or (2) a Swift 6 static Linux (musl) build and an Alpine base—both are outside this Dockerfile’s scope for now.

## Quick Start

```bash
# Build all images (build + DemoServer run + GameServer run)
./docker/build.sh

# Or build individually
./docker/build.sh build   # Build image only
./docker/build.sh demo    # DemoServer run image
./docker/build.sh game    # GameServer run image
```

## Run Images

### DemoServer

```bash
docker build -f docker/Dockerfile.DemoServer -t demo:latest .
docker run -p 8080:8080 demo:latest
```

### GameServer (Hero Defense)

```bash
docker build -f docker/Dockerfile.GameServer -t game:latest .
docker run -p 8080:8080 game:latest
```

## Environment Variables

Both run images support:

| Variable | Default | Description |
|----------|---------|--------------|
| `HOST` | `0.0.0.0` | Bind address |
| `PORT` | `8080` | Listen port |
| `TRANSPORT_ENCODING` | (varies) | `json`, `jsonOpcode`, `opcode`, or `messagepack` |

Example:

```bash
docker run -p 3000:3000 -e PORT=3000 -e TRANSPORT_ENCODING=messagepack game:latest
```

## E2E Verification

```bash
# Build, run container, and run E2E tests against it
./docker/test-e2e-docker.sh          # All encodings (json, jsonOpcode, opcode, messagepack)
./docker/test-e2e-docker.sh json     # Single encoding
```

## Kubernetes

Run images are k8s-ready:

- Non-root user (`appuser`)
- Minimal attack surface (slim base)
- Configurable via env vars

Example Deployment (placeholder for future k8s manifests):

```yaml
# k8s/ will be added in a follow-up
# apiVersion: apps/v1
# kind: Deployment
# ...
```

## Custom Tags

```bash
DOCKER_BUILD_TAG=myorg/build:1.0 \
DOCKER_DEMO_TAG=myorg/demo:v1 \
DOCKER_GAME_TAG=myorg/game:v1 \
./docker/build.sh all
```
