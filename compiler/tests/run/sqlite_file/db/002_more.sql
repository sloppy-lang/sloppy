alter table notes add column pinned boolean not null default 0;
create table loose (value integer, price real, flag boolean);
create view pinned_notes as select id, body from notes where pinned;
