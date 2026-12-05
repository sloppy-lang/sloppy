-- For comparing the analyzer with real SQLite. Deliberately awkward: a primary key that can be NULL, loose types, generated
-- columns, composite keys, views over outer joins, and every kind of table.
create table users (
  id integer primary key,
  name text not null,
  nick text,
  email text unique not null,
  age integer,
  active boolean not null default 1,
  balance real not null default 0,
  avatar blob,
  created_at text not null default current_timestamp
);
create table orders (
  id integer primary key autoincrement,
  user_id integer not null references users (id) on delete cascade,
  status text not null default 'draft' check (status in ('draft', 'paid', 'shipped')),
  total numeric,
  note text,
  shipped_at datetime
);
create table items (
  order_id integer not null references orders (id) on delete cascade,
  sku text not null,
  qty integer not null check (qty > 0),
  price real not null,
  primary key (order_id, sku)
) without rowid;
create table tags (name text primary key, weight integer) strict;
-- A primary key that isn't `integer` can hold NULL here, and SQLite keeps that for compatibility.
create table loose_pk (code text primary key, value);
create table typed (a int, b integer not null, c real, d text, e blob, f boolean, g varchar(10), h decimal(10, 2), i date, j) ;
create table computed (
  id integer primary key,
  width integer not null,
  height integer,
  area integer generated always as (width * height) virtual,
  doubled integer generated always as (width * 2) stored
);
create table parents (id integer primary key, parent_id integer references parents (id) on delete set null, label text not null);
create table orphans (code text unique, ref integer references users (id));
create table part (id integer primary key, kind text not null, live integer not null);
create unique index part_one on part (kind) where live = 1;
create table Mixed (Id integer primary key, createdAt text not null, "Odd Name" text);
create virtual table docs using fts5 (title, body);
create unique index users_lower_name on users (lower(name));
create unique index orders_note on orders (note) where note is not null;
create view user_orders as select u.id, u.name, o.id as order_id, o.total from users u left join orders o on o.user_id = u.id;
create view big_orders as select id, user_id, total from orders where total > 100;
create view named (who, how_many) as select name, count(*) from users group by name;
