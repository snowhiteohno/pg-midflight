-- Left open on purpose: none of this is on disk in a form a restart would keep.
begin;
update customers set name = 'renamed' where id = 1;
create temp table scratch as select id from orders where id <= 42;
prepare cheap(int) as select count(*) from orders where total < $1;
declare cur cursor for select id from orders order by id;
fetch 5 from cur;
