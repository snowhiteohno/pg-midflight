# Postgres from Ubuntu and CRIU built from a release, Ubuntu 24.04 has no criu package.
FROM ubuntu:24.04
ARG CRIU_VERSION=4.3.1
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
	build-essential ca-certificates curl make pkg-config python3 \
	libaio-dev libbsd-dev libcap-dev libnet1-dev libnl-3-dev libprotobuf-c-dev libprotobuf-dev \
	protobuf-c-compiler protobuf-compiler uuid-dev \
	postgresql && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://github.com/checkpoint-restore/criu/archive/refs/tags/v${CRIU_VERSION}.tar.gz | tar xz -C /tmp && \
	make -C /tmp/criu-${CRIU_VERSION} -j"$(nproc)" criu && \
	install /tmp/criu-${CRIU_VERSION}/criu/criu /usr/local/sbin/criu && \
	rm -rf /tmp/criu-${CRIU_VERSION}
COPY . /midflight
WORKDIR /midflight
CMD ["make", "test"]
