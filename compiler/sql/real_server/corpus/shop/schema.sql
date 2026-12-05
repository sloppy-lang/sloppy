-- A small shop, in the shape real schemas take: serials, identity, domains, enums, composite keys, a view.
create domain email as text check (value like '%@%');
create type order_status as enum ('draft', 'paid', 'shipped', 'cancelled');
create type address as (street text, city text);

create table users (
  id bigserial primary key,
  name text not null,
  email email not null unique,
  nickname text,
  bio varchar(280),
  active boolean not null default true,
  age int check (age > 0),
  tags text[] not null default '{}',
  settings jsonb,
  created_at timestamptz not null default now()
);

create table products (
  id int generated always as identity primary key,
  sku text not null,
  title text not null,
  price numeric(10, 2) not null,
  weight real,
  description text,
  constraint products_sku_unique unique (sku)
);

create table orders (
  id bigserial primary key,
  user_id bigint not null references users (id),
  status order_status not null default 'draft',
  note text,
  shipped_at timestamptz,
  shipping address
);

create table order_lines (
  order_id bigint not null references orders (id) on delete cascade,
  product_id int not null references products (id),
  qty int not null check (qty > 0),
  primary key (order_id, product_id)
);

create table reviews (
  id uuid primary key default gen_random_uuid(),
  product_id int not null references products (id),
  user_id bigint references users (id) on delete set null,
  stars smallint not null,
  body text
);

create table categories (
  id serial primary key,
  parent_id int references categories (id),
  name text not null
);

create unique index users_lower_nick on users (lower(nickname));
create unique index reviews_one_per_user on reviews (product_id, user_id) where user_id is not null;

-- Only one draft per user: this doesn't make user_id a key.
create unique index orders_one_draft on orders (user_id) where status = 'draft';

create view active_users as
  select id, name, email from users where active;

create view order_totals as
  select o.id as order_id, o.user_id, sum(l.qty * p.price) as total, count(*) as lines
  from orders o
  join order_lines l on l.order_id = o.id
  join products p on p.id = l.product_id
  group by o.id, o.user_id;

create function nothing_for(i int) returns text language sql as $$ select null::text $$;
create table renamed (old_name text not null, gone text);
alter table renamed rename column old_name to new_name;
alter table renamed drop column gone;
alter table renamed add column added int not null default 0;
create function full_title(p products) returns text language sql as $$ select p.sku || ' ' || p.title $$;
create function user_orders(uid bigint) returns setof orders language sql stable as $$ select * from orders where user_id = uid $$;
create function top_products(lim int) returns table (product_id int, sold bigint) language sql stable as $$
  select product_id, sum(qty)::bigint from order_lines group by 1 order by 2 desc limit lim
$$;
