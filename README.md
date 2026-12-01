# Pixel Canvas

[![CI](https://github.com/ykp5138/Pixel-Canvas-Rate-Limiter/actions/workflows/ci.yml/badge.svg)](https://github.com/ykp5138/Pixel-Canvas-Rate-Limiter/actions/workflows/ci.yml)

A real-time multiplayer pixel canvas, in the spirit of r/place. Everyone shares one 100×100 grid, each user can place one pixel every 30 seconds, and every placement shows up live for everyone else.

The canvas is small on purpose. The project is about what's behind it: scaling WebSockets across servers, finding and fixing a real performance bottleneck under load, surviving server and database failures, and deploying to AWS with infrastructure as code and CI/CD.

**Live demo:** https://3-20-40-196.sslip.io (a single small EC2 server behind Caddy with a Let's Encrypt certificate; it may be offline when the AWS credits run out)

## Results at a glance

All load is from **simulated users** (k6), and the load generator ran on the same laptop as the system unless noted. Full methodology and every run are in [loadtest/RESULTS.md](loadtest/RESULTS.md).

| What was measured | Result |
|---|---|
| Fan-out bottleneck, found with CPU profiling | 43.6% of CPU samples were per-socket `writev` calls; each pixel blocked the event loop ~54 ms |
| Fix: batch broadcasts every 100 ms (3 servers, 3,000 users) | pixel round trip p95 **2.4 s → 124 ms**, snapshot p95 **12.4 s → 53 ms**, CPU 1.02 → 0.60 cores |
| Capacity after the fix (3 servers) | all **4,500** users connected with p95 184 ms (before: ~2,870 connected, p95 16.4 s) |
| Cost of the fix | median round trip at low load rose 16 ms → 63 ms (the batch wait) |
| Kill an app pod under load (Kubernetes, 1,500 users) | its 482 users reconnected within ~12 s, **0 failed writes** |
| Rolling restart of every pod (1,500 users) | **0 failed writes**, back to full connections in ~45 s |
| Kill Redis under load | no dropped connections, ~5 s of fast-failing writes, **canvas identical after restart** |
| Kill an app pod on **AWS EKS** (500 users) | exposed a load balancer / availability-zone gap; fixing it cut reconnect p95 **46.5 s → 1.05 s** |

## Architecture

```mermaid
flowchart LR
  B1[Browser] & B2[Browser] -- WebSocket --> LB[Load balancer<br/>nginx / k8s Service / AWS NLB]
  LB --> S1[App server 1] & S2[App server 2] & S3[App server 3]
  S1 & S2 & S3 -- "save pixel, claim cooldown<br/>(SETRANGE, SET NX EX)" --> R[(Redis<br/>AOF on disk)]
  R -- "pub/sub: pixels, cooldowns" --> S1 & S2 & S3
  P[Prometheus] -. scrapes :9100 .-> S1 & S2 & S3
  G[Grafana] -.-> P
```

**How a placement flows:**
1. The browser sends `{type: "place", x, y, color}` over its WebSocket.
2. The server validates it, then claims the user's cooldown with one atomic `SET NX EX`. Two tabs racing can't both get through.
3. The pixel is written into the canvas, which is a single Redis string with one byte per pixel (`SETRANGE`), and published on a Redis channel.
4. **Every** server receives it through pub/sub and queues it. Every 100 ms, each server sends one `pixels` batch to each of its sockets.

The app servers keep no canvas state, so any server can be killed or added. The canvas lives in Redis, which persists it to disk with an append-only file.

## Design decisions and trade-offs

- **Batching over per-pixel broadcast.** Every pixel goes to every user, so the work grows with users². Profiling showed the time going into one socket write per pixel per user. Batching makes sends per second depend on the number of sockets, not on pixels × sockets. In exchange, quiet periods get up to 100 ms of extra latency.
- **Fail fast when Redis is down.** The Redis client has no offline queue and a 2 s command timeout. Requests fail immediately with an error, and new connections get close code 1013 ("try again later"), instead of piling up in memory. The cooldown also fails closed: no placements while Redis is unreachable.
- **Liveness ≠ readiness.** `/healthz` (liveness) only checks the process. `/readyz` (readiness) also checks Redis. If liveness checked Redis, a Redis outage would make Kubernetes restart every app pod at once.
- **Graceful shutdown.** On SIGTERM, a pod turns unready, keeps serving for a 5 s drain while the load balancer stops sending it new users, flushes pending pixels, then closes sockets with 1001.
- **Client reconnects with exponential backoff and full jitter** (1 s base, 30 s cap). A pod's users spread their reconnects out instead of all arriving at the same instant (the "thundering herd" problem). Backoff resets only after a fresh snapshot arrives, not just when the socket opens.
- **Metrics on a separate port.** `/metrics` is served on :9100 for Prometheus and isn't reachable through the public load balancer. Metric labels never include user IDs, to keep the number of time series bounded.
- **Deploys without stored credentials.** GitHub Actions gets a short-lived AWS role through OIDC. The role's trust policy only accepts runs on `main` of this repo, by immutable owner and repo IDs. Its permissions only allow running commands on the one server, through SSM, so there are no SSH keys and no open port 22.

**Known limitations:**
- Redis is a single instance. It's persisted, but it's a single point of failure while it restarts.
- Long-lived WebSockets don't rebalance after a new server comes up.
- The single-server EC2 deploy has a few seconds of downtime while containers swap.
- There's no authentication: user IDs are random UUIDs.

## CI/CD

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every push:

1. **build-and-test:**
   1. Typecheck.
   2. Build the Docker image.
   3. Run it next to a real Redis.
   4. Run the end-to-end smoke test ([scripts/smoke.mjs](scripts/smoke.mjs)): health check, snapshot, place → broadcast, cooldown, persistence across connections, invalid-user rejection.
   5. On `main`, publish the tested image to GHCR, tagged `latest` and with the commit SHA.
2. **deploy** (on `main`, after tests pass):
   1. Assume the AWS role via OIDC.
   2. Send [scripts/deploy.sh](scripts/deploy.sh) to the EC2 server through SSM. It pulls the image for that exact commit and swaps the container.
   3. Health-check the new container. If it isn't healthy within 30 s, **roll back** to the previous image and fail the job.

## Running it

Requires Node.js 22+ and Docker.

**Development** (one server, hot reload; needs a Redis on localhost:6379):
```sh
npm install
docker run -d -p 6379:6379 redis:7-alpine
npm run dev            # http://localhost:3000
```

**Full stack with Docker Compose:** nginx + 3 app servers + Redis + Prometheus + Grafana.
```sh
docker compose up -d --build
# app http://localhost:8080 · Grafana http://localhost:3030 · Prometheus http://localhost:9090
```

**Load test:** simulated users, with results streaming into Grafana.
```sh
docker compose run --rm -e BOTS=lurker,placer -e PROFILE=ramp -e SCALE=50 k6 run /scripts/swarm.js
```
Bot types:
- `lurker`: watches only.
- `placer`: places on cooldown.
- `spammer`: ignores the cooldown.
- `hopper`: connects, places once, leaves.
- `garbage`: sends invalid IDs and messages.
- `survivor`: reconnects through failures.

**Kubernetes on your machine (kind):**
```sh
kind create cluster --config k8s/kind-config.yaml
docker compose build app
kind load docker-image pixel-canvas:latest --name pixel-canvas
kubectl kustomize --load-restrictor LoadRestrictionsNone k8s | kubectl apply -f -
# app http://localhost:8090 · Prometheus http://localhost:9091 · Grafana http://localhost:3031
```

**AWS** (Terraform, region us-east-2, AWS CLI profile `pixel`):
```sh
terraform -chdir=infra/ec2 apply     # single EC2 server: app + Redis behind Caddy (HTTPS)
./infra/eks/up.ps1                   # EKS cluster + app (billed hourly)
./infra/eks/down.ps1                 # deletes the cluster, then lists anything still billing
```

## Project layout

```
server/src/      WebSocket + HTTP server: index.ts (connections, batching, shutdown),
                 store.ts (Redis canvas, cooldowns, pub/sub), metrics.ts (Prometheus)
client/src/      Browser canvas, palette, cooldown timer, reconnect with backoff
shared/          Message types shared by client and server
loadtest/        k6 bot swarm and RESULTS.md (every measured run)
monitoring/      Prometheus config and the provisioned Grafana dashboard
k8s/             Kubernetes manifests (kind): Deployment, Redis StatefulSet, monitoring
infra/ec2/       Terraform: EC2 server, firewall, SSM role, GitHub OIDC deploy role
infra/eks/       Terraform: EKS cluster and node group, EKS manifest overlay, up/down scripts
scripts/         CI smoke test and the on-server deploy script
```

## Built with

TypeScript, Node.js, WebSockets (`ws`), Redis, Docker, nginx, Kubernetes (kind, Amazon EKS), Terraform, AWS (EC2, EKS, NLB, EBS, SSM, IAM/OIDC), GitHub Actions, GHCR, Prometheus, Grafana, k6.
