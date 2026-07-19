FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates curl iproute2 iptables jq netcat-openbsd nftables \
        openssh-client tcpdump \
    && rm -rf /var/lib/apt/lists/*
