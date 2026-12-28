FROM debian:13.8-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN apt-get update \
    && apt-get install -y --no-install-recommends git python3 \
    && rm -rf /var/lib/apt/lists/*
COPY --chmod=0444 check.sh /usr/local/bin/check.sh
USER 1000:1000
ENV HOME=/work
WORKDIR /work
ENTRYPOINT ["/bin/sh", "/usr/local/bin/check.sh", "/input"]
