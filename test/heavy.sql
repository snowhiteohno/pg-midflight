-- For the benchmark: session state that takes a while to build.
create temp table big as select g as id, md5(g::text) as v from generate_series(1, 1500000) g;
create index on big (v);
