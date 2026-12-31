test:
	./test.sh

# The same test in a container that has Postgres and CRIU.
docker-test:
	docker build -t midflight-test .
	docker run --rm --privileged midflight-test

bench:
	./bench.sh

.PHONY: test docker-test bench
