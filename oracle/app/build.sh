#!/bin/bash
# Build books-app:hardened ON THE VM (arm64). Two steps, every external image pinned by digest:
#   1. books-base:local  = ../../calibre-web (the house Dockerfile, unchanged), with its two FROMs
#      overridden by digest through BuildKit named contexts, so nothing floats by tag;
#   2. books-app:hardened = app/Dockerfile on top (calibre baked in, uid 2001, policy allow-list).
# Runs niced on one CPU's worth of priority; the VM also runs Minecraft.
set -euo pipefail
cd "$(dirname "$0")"
LSIO='lscr.io/linuxserver/calibre-web:0.6.27-ls407@sha256:470b4ed9a7d6ea1475fef17dbcf957cb60880910296d226bd0dca652c05f68ca'
GOLANG='golang:1.25-alpine@sha256:1ae0735f00daffa3aaf1363a5184c0d2dc55c78e3db4ec70241cdac97bf84b59'
nice -n 15 docker buildx build --load -q \
  --build-context "lscr.io/linuxserver/calibre-web:0.6.27-ls407=docker-image://$LSIO" \
  --build-context "golang:1.25-alpine=docker-image://$GOLANG" \
  -t books-base:local ../../calibre-web
nice -n 15 docker buildx build --load -q -t books-app:hardened \
  --label "org.multitec.books.base=$LSIO" .
docker image inspect books-app:hardened -f 'books-app:hardened {{.Id}} {{.Created}}'
