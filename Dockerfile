# Stage 1: Builder — install all build tools, compile Perl XS modules, generate JS/CSS assets
FROM ubuntu:24.04 AS builder
LABEL org.opencontainers.image.source=https://github.com/openwebwork/renderer

WORKDIR /usr/app
ARG DEBIAN_FRONTEND=noninteractive
ENV TZ=America/New_York

RUN apt-get update \
    && apt-get install -y --no-install-recommends --no-install-suggests \
    apt-utils \
    git \
    gcc \
    make \
    curl \
    dvipng \
    openssl \
    libc-dev \
    cpanminus \
    libssl-dev \
    libgd-perl \
    zlib1g-dev \
    imagemagick \
    libdbi-perl \
    libjson-perl \
    libcgi-pm-perl \
    libjson-xs-perl \
    ca-certificates \
    libstorable-perl \
    libdatetime-perl \
    libuuid-tiny-perl \
    libtie-ixhash-perl \
    libhttp-async-perl \
    libnet-ssleay-perl \
    libarchive-zip-perl \
    libcrypt-ssleay-perl \
    libclass-accessor-perl \
    libstring-shellquote-perl \
    libextutils-cbuilder-perl \
    libproc-processtable-perl \
    libmath-random-secure-perl \
    libdata-structure-util-perl \
    liblocale-maketext-lexicon-perl \
    libyaml-libyaml-perl \
    && curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y --no-install-recommends --no-install-suggests nodejs \
    && apt-get clean \
    && rm -fr /var/lib/apt/lists/* /tmp/*

COPY cpanfile .
RUN cpanm --notest --installdeps . \
    && rm -fr ./cpanm /root/.cpanm /tmp/*

COPY . .

RUN cp renderer.conf.dist renderer.conf

RUN cp conf/pg_config.yml lib/PG/conf/pg_config.yml

# Install all npm deps (including devDependencies for asset generation),
# then prune to production-only for the runtime image.
RUN cd public/ && npm install && npm prune --omit=dev && cd ..

RUN cd lib/PG/htdocs && npm install && npm prune --omit=dev && cd ../../..

# Stage 2: Runtime — only what's needed to serve requests
FROM ubuntu:24.04

LABEL org.opencontainers.image.source=https://github.com/openwebwork/renderer

WORKDIR /usr/app
ARG DEBIAN_FRONTEND=noninteractive
ENV TZ=America/New_York

# LaTeX for PG's TikZ, LaTeX and equation images: the standalone and article
# classes, xcolor, tikz and pgfplots with their libraries, amsmath/amsfonts,
# preview, and dvisvgm for SVG output.
# GAPPED=1 builds the image without image-conversion binaries (dvipng,
# ImageMagick, dvisvgm) or LaTeX; GD-drawn graphs still render. The build
# fails if any of them is on the path.
ARG GAPPED=
RUN apt-get update \
    && apt-get install -y --no-install-recommends --no-install-suggests \
    $( [ -n "$GAPPED" ] || echo dvipng imagemagick dvisvgm preview-latex-style \
        texlive-latex-base texlive-latex-recommended texlive-latex-extra texlive-pictures ) \
    apt-utils \
    curl \
    openssl \
    libgd-perl \
    libdbi-perl \
    libjson-perl \
    libcgi-pm-perl \
    libjson-xs-perl \
    ca-certificates \
    libstorable-perl \
    libdatetime-perl \
    libuuid-tiny-perl \
    libtie-ixhash-perl \
    libhttp-async-perl \
    libnet-ssleay-perl \
    libarchive-zip-perl \
    libcrypt-ssleay-perl \
    libclass-accessor-perl \
    libstring-shellquote-perl \
    libproc-processtable-perl \
    libmath-random-secure-perl \
    libdata-structure-util-perl \
    liblocale-maketext-lexicon-perl \
    libyaml-libyaml-perl \
    && apt-get clean \
    && rm -fr /var/lib/apt/lists/* /tmp/* \
    && if [ -n "$GAPPED" ]; then \
        for b in convert magick dvipng dvisvgm latex pdflatex xelatex; do \
            if command -v "$b"; then echo "GAPPED image has $b" >&2; exit 1; fi; \
        done; \
    fi

# Copy cpanm-installed Perl modules (XS .so + pure Perl) and Mojo binaries.
# Copies all of /usr/local/ to stay architecture-independent (avoids hardcoding aarch64/x86_64 paths).
COPY --from=builder /usr/local /usr/local

# Copy the full app tree (includes pruned node_modules and generated assets)
COPY --from=builder /usr/app /usr/app

# Version — populated at build time from `git describe --always --dirty
# --abbrev=8 --tags` on the build host. Surfaces in /health as renderer_version
# and is forwarded to OPL on registration so consumers know which renderer build
# is talking to them. Defaults to 'unknown' when the build was launched without
# --build-arg. Convention: all LT-deployed services accept --build-arg VERSION=.
ARG VERSION=unknown
ENV VERSION=${VERSION}
# Full commit SHA (`git rev-parse HEAD`), reported on /health as sha.
ARG GIT_SHA=unknown
ENV GIT_SHA=${GIT_SHA}
# PG checkout identity: `git -C lib/PG describe --tags --always --abbrev=8` and
# `git -C lib/PG rev-parse HEAD` on the build host. Reported on /health as pg_describe
# and pg_sha.
ARG PG_DESCRIBE=unknown
ENV PG_DESCRIBE=${PG_DESCRIBE}
ARG PG_SHA=unknown
ENV PG_SHA=${PG_SHA}

EXPOSE 3000

HEALTHCHECK CMD curl -I localhost:3000/health

# Entrypoint handles pre-launch tasks: cache wipe (opt out with PRESERVE_CACHE)
# and RSERVE_HOST substitution into pg_config.yml. The CMD is then exec'd so
# signals propagate cleanly to hypnotoad.
COPY docker-entrypoint.sh /usr/app/docker-entrypoint.sh
RUN chmod +x /usr/app/docker-entrypoint.sh
ENTRYPOINT ["/usr/app/docker-entrypoint.sh"]
CMD ["hypnotoad", "-f", "./script/renderer"]
