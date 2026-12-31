# Postgres from Ubuntu and CRIU built from a release, Ubuntu 24.04 has no criu package.
FROM ubuntu:24.04
ARG CRIU_VERSION=4.3.1
ARG CRIU_SHA256=76656dc287aa2e101141052e746cb3816314d9640b973e210505fce85fb42de2
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
	build-essential ca-certificates curl pkg-config python3 python3-protobuf \
	libaio-dev libbsd-dev libcap-dev libnet1-dev libnl-3-dev libprotobuf-c-dev libprotobuf-dev \
	protobuf-c-compiler protobuf-compiler uuid-dev \
	postgresql && rm -rf /var/lib/apt/lists/*
# pycriu comes along for state.py, which reads the images.
RUN cd /tmp && \
	curl -fsSL -o criu.tar.gz https://github.com/checkpoint-restore/criu/archive/refs/tags/v${CRIU_VERSION}.tar.gz && \
	echo "${CRIU_SHA256}  criu.tar.gz" | sha256sum -c && \
	tar xzf criu.tar.gz && \
	make -C criu-${CRIU_VERSION} -j"$(nproc)" criu lib && \
	install criu-${CRIU_VERSION}/criu/criu /usr/local/sbin/criu && \
	cp -r criu-${CRIU_VERSION}/lib/pycriu /usr/lib/python3/dist-packages/ && \
	rm -rf criu.tar.gz criu-${CRIU_VERSION}
COPY . /midflight
WORKDIR /midflight
CMD ["make", "test"]
