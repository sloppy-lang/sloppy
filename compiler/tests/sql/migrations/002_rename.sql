alter table people rename to users;
alter table users rename column full_name to name;
alter table users alter column nick set not null;
alter table users add column age int;
create view named_pets as select p.name, u.name as owner_name from pets p left join users u on u.id = p.owner;
