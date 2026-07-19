# linux/amd64 manifest for debian:bookworm, resolved 2026-07-19.
FROM debian:bookworm@sha256:41a613df4beca480a97c22b1f6837f7502cb95206e2cc2daf1ea3cb28f8755ab

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bc=1.07.1-3+b1 \
      binutils=2.40-2 \
      bison=2:3.8.2+dfsg-1+b1 \
      cpio=2.13+dfsg-7.1 \
      curl=7.88.1-10+deb12u15 \
      dwarves=1.24-4.1 \
      flex=2.6.4-8.2 \
      gcc=4:12.2.0-3 \
      libelf-dev=0.188-2.1 \
      libssl-dev=3.0.20-1~deb12u2 \
      make=4.3-4.1 \
      patch=2.7.6-7 \
      python3=3.11.2-1+b1 \
 && rm -rf /var/lib/apt/lists/*

CMD ["bash"]
