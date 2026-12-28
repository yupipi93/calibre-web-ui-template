# books-edge: stock nginx stable on Alpine, with every Alpine package raised to the branch's
# latest at build time. nginx:1.30.9-alpine alone still ships zlib 1.3.2-r1, busybox 1.37.0-r31,
# OpenSSL 3.5.9-r0 and libxml2 2.13.9-r2 (CVE-2026-4738 and 40 more, vulnfix 2026-12-28);
# apk upgrade brings zlib 1.4-r0, busybox -r32, OpenSSL -r1 and libxml2 -r4.
# Built on the VM (arm64): `docker compose build --pull books-edge`, then
# `docker compose up -d books-edge`.
FROM docker.io/nginx:1.30.9-alpine@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce
RUN apk upgrade --no-cache
