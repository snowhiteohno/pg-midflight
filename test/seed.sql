-- A small shop: enough rows that loading takes a moment.
create table customers (id int primary key, name text not null, email text not null unique);
create table orders (
	id bigint primary key,
	customer_id int not null references customers,
	total numeric(10, 2) not null,
	placed_at timestamptz not null
);

insert into customers
select g, 'customer ' || g, 'c' || g || '@example.com' from generate_series(1, 50000) g;

insert into orders
select g, 1 + g % 50000, (g % 9000) / 7.0, timestamptz '2026-01-01' + g * interval '1 second'
from generate_series(1, 500000) g;

create index orders_customer on orders (customer_id);
create index orders_placed on orders (placed_at);
analyze;
