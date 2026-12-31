-- Has to wait for the row that alice holds.
update customers set name = name || ' + bob' where id = 1;
