# syntax=docker/dockerfile:1
# books-app:hardened - the interim app image for the Oracle VM until the fork image (lane L1,
# Multitec-UA/mt-books) exists. Built by ./build.sh ON THE VM. A1 (books fortress) section 3.1:
#  - calibre is baked in at BUILD time from the linuxserver mod pinned by index digest, so the
#    container never downloads or apt-installs anything at start (A1-05): no DOCKER_MODS, no s6.
#  - runs as the fixed uid 2001 (host account `books`), read-only root, HOME=/tmp.
#  - ImageMagick policy is an allow-list (A1-09); setuid/setgid bits are stripped (A1-02).
ARG CALIBRE_MOD=lscr.io/linuxserver/mods@sha256:ce8b4840c0c638f716a1c69a4748fe54bf42c2fa6a38e52856b849cc4d9b3f14
ARG BASE=books-base:local
FROM ${CALIBRE_MOD} AS calibre

FROM ${BASE}
COPY --from=calibre /calibre.txz /tmp/calibre.txz
COPY --from=calibre /CALIBRE_RELEASE /app/calibre-release
# the 12 libraries the mod's init-mod-universal-calibre-add-package installs at every start
RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      xz-utils libgl1 libglx-mesa0 libxdamage1 libegl1 libxkbcommon0 libnss3 libopengl0 \
      libxcomposite1 libxkbfile1 libxrandr2 libxtst6 >/dev/null \
 && mkdir -p /app/calibre && tar xf /tmp/calibre.txz -C /app/calibre \
 && rm -rf /tmp/* /var/lib/apt/lists/* \
 && /app/calibre/ebook-convert --version | head -1
COPY policy.xml /tmp/policy.xml
RUN rm -f /etc/ImageMagick-6/policy.xml /defaults/policy.xml \
 && install -m 0644 /tmp/policy.xml /etc/ImageMagick-6/policy.xml \
 && ln -s /etc/ImageMagick-6/policy.xml /defaults/policy.xml \
 && rm -f /tmp/policy.xml \
 && mkdir -p /app/calibre-web/cps/cache \
 && find / -xdev -type f -perm /6000 -exec chmod a-s {} + \
 && test -z "$(find / -xdev -type f -perm /6000 -print -quit)"
# the lsio base sets S6_STAGE2_HOOK=/docker-mods; s6 never runs here, and it is blanked anyway (A1-05)
ENV CALIBRE_DBPATH=/config HOME=/tmp TZ=CET S6_STAGE2_HOOK="" DOCKER_MODS=""
WORKDIR /app/calibre-web
USER 2001:2001
ENTRYPOINT []
CMD ["python3", "/app/calibre-web/cps.py"]
