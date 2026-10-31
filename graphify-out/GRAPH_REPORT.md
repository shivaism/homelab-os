# Graph Report - homelab-os  (2026-10-31)

## Corpus Check
- 39 files · ~28,010 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 60 file(s) not represented in the graph (top: .service 15, (none) 14, .conf 14)

## Summary
- 368 nodes · 440 edges · 40 communities (13 shown, 27 thin omitted)
- Extraction: 99% EXTRACTED · 1% INFERRED · 0% AMBIGUOUS · INFERRED: 5 edges (avg confidence: 0.86)
- Token cost: 0 input · 0 output

## Graph Freshness
- Built from commit: `b5445a9c`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- with
- homelab-os
- build-caddy.yml
- with
- lint.yml
- Maintenance
- build.yml
- test-drive-changes.sh
- updates
- test-photos-ingest.sh
- docker
- router-backup
- self-hosted-runner
- 50-homelab-services.sh
- image-fingerprint.sh
- package-diff.sh
- CLAUDE.md
- smoke-test.sh
- test-drive-watch.sh

## God Nodes (most connected - your core abstractions)
1. `with` - 13 edges
2. `homelab-os` - 11 edges
3. `Maintenance` - 11 edges
4. `with` - 10 edges
5. `steps` - 9 edges
6. `env` - 8 edges
7. `Storage` - 8 edges
8. `updates` - 7 edges
9. `steps` - 7 edges
10. `Fresh installation` - 7 edges

## Surprising Connections (you probably didn't know these)
- None detected - all connections are within the same source files.

## Import Cycles
- None detected.

## Communities (40 total, 27 thin omitted)

### Community 1 - "with"
Cohesion: 0.07
Nodes (28): steps, COSIGN_PASSWORD, COSIGN_PRIVATE_KEY, EVENT, FORCE, GH_TOKEN, NTFY_TOPIC, ON_MAIN (+20 more)

### Community 2 - "homelab-os"
Cohesion: 0.06
Nodes (32): 1. Boot a Fedora live environment, 2. Install to NVMe, 3. First boot, 4. Set up data disk, 5. Check the signature policy, 6. Finish the one-time setup, Add a device, Backups (+24 more)

### Community 3 - "build-caddy.yml"
Cohesion: 0.10
Nodes (21): permissions, runs-on, timeout-minutes, concurrency, cancel-in-progress, group, jobs, build (+13 more)

### Community 4 - "with"
Cohesion: 0.11
Nodes (18): steps, COSIGN_PASSWORD, COSIGN_PRIVATE_KEY, env, if, name, run, uses (+10 more)

### Community 5 - "lint.yml"
Cohesion: 0.11
Nodes (17): jobs, lint, runs-on, steps, timeout-minutes, name, on, pull_request (+9 more)

### Community 6 - "Maintenance"
Cohesion: 0.12
Nodes (17): Automatic upgrades, Automation account, Fedora release tracking, First-time setup, Future actions, GitHub Actions, Image signing, Maintenance (+9 more)

### Community 8 - "build.yml"
Cohesion: 0.07
Nodes (27): permissions, runs-on, timeout-minutes, concurrency, cancel-in-progress, group, default, description (+19 more)

### Community 9 - "test-drive-changes.sh"
Cohesion: 0.24
Nodes (8): CALLS, CREDENTIALS_DIRECTORY, fail(), FAKE_START, PATH, run(), test-drive-changes.sh script, STATE_DIRECTORY

### Community 11 - "updates"
Cohesion: 0.18
Nodes (10): prefix, interval, updates, commit-message, directory, labels, open-pull-requests-limit, package-ecosystem (+2 more)

### Community 14 - "test-photos-ingest.sh"
Cohesion: 0.43
Nodes (6): add_photo(), fail(), PHOTOS_ROOT, PHOTOS_SCRATCH, run_ingest(), test-photos-ingest.sh script

### Community 18 - "docker"
Cohesion: 0.50
Nodes (3): docker, ghcr.io/shivaism, use-sigstore-attachments

### Community 19 - "router-backup"
Cohesion: 0.31
Nodes (3): fail(), make_snapshots(), test-router-backup.sh script

### Community 39 - "test-drive-watch.sh"
Cohesion: 0.24
Nodes (8): CALLS, DRIVE_WATCH_QUIET, EVENTS, fail(), PATH, play(), test-drive-watch.sh script, STATE

## Knowledge Gaps
- **12 isolated node(s):** `PATH`, `STATE_DIRECTORY`, `CREDENTIALS_DIRECTORY`, `CALLS`, `FAKE_START` (+7 more)
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 203 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **27 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `homelab-os` connect `homelab-os` to `Maintenance`?**
  _High betweenness centrality (0.042) - this node is a cross-community bridge._
- **What connects `PATH`, `STATE_DIRECTORY`, `CREDENTIALS_DIRECTORY` to the rest of the system?**
  _12 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `photos-review` be split into smaller, more focused modules?**
  _Cohesion score 0.06976744186046512 - nodes in this community are weakly interconnected._
- **Why does `Repository layout` connect `Maintenance` to `homelab-os`?**
  _High betweenness centrality (0.028) - this node is a cross-community bridge._
- **Should `with` be split into smaller, more focused modules?**
  _Cohesion score 0.07142857142857142 - nodes in this community are weakly interconnected._
- **Why does `Maintenance` connect `Maintenance` to `homelab-os`?**
  _High betweenness centrality (0.015) - this node is a cross-community bridge._
- **Should `homelab-os` be split into smaller, more focused modules?**
  _Cohesion score 0.06060606060606061 - nodes in this community are weakly interconnected._