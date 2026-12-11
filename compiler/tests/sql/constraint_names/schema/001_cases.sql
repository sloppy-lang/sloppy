-- Every constraint tests/sql/constraint_names names, made in the schema the connection's `search_path` starts with, but `cn_app`.
-- The four kinds, by their default names, and a few shapes of each.
create table cn_teams (id int primary key, name text not null);
create table cn_users (
  id int primary key,
  email text not null unique,
  team int references cn_teams,
  handle text,
  age int check (age >= 0),
  lo int,
  hi int,
  nick text constraint cn_nick_unique unique,
  check (lo < hi),
  unique (team, handle)
);
create unique index cn_users_lower_email on cn_users (lower(email));
-- Longer than 63 bytes together, so PostgreSQL cuts both names to fit.
create table a_table_with_a_rather_long_name_for_the_sake_of_it (an_equally_long_column_name_of_some_kind text unique);
-- Renaming a table or a column renames none of its constraints.
create table cn_old (code text unique);
alter table cn_old rename to cn_renamed;
alter table cn_renamed rename column code to label;

-- The query's own edges: a quoted table, one in another schema, a partial index, `include`, a whole row, a name two tables have, and a
-- foreign key to its own table's unique index, which isn't a constraint.
create table "CnQuoted" (id int primary key, "Email" text unique);
-- Commented as main.slop's `MARK` says, in the same transaction, so no run that stops leaves it without its comment.
create schema cn_app;
comment on schema cn_app is 'made by tests/sql/constraint_names in the Sloppy repository, which drops it';
create table cn_app.items (id int primary key, sku text unique);
create table cn_p (a int, b int);
create unique index cn_p_live on cn_p (a) where b > 0;
create table cn_inc (email text, name text, unique (email) include (name));
create table cn_w (a int, b int, check (cn_w is not null));
create table cn_s1 (a int constraint cn_same check (a > 0));
create table cn_s2 (a int constraint cn_same check (a < 100));
create table cn_n (code text, parent text);
create unique index cn_n_code on cn_n (code);
alter table cn_n add foreign key (parent) references cn_n (code);

-- Names the compiler works out in ways it once got wrong.
create table cn_inc2 (email text, name text, unique (email) include (name), unique (email, name));
create table cn_ii (email text, name text);
create unique index on cn_ii (email) include (name);
create table cn_ui (a int);
create unique index cn_ui_idx on cn_ui (a);
alter table cn_ui add constraint cn_ui_a unique using index cn_ui_idx;
create domain cn_age as int check (value >= 0);
create table cn_d (age cn_age check (age < 200));
create table cn_g (a int, b int);
create unique index on cn_g ((greatest(a, b)::text));
create table cn_c (a int);
create unique index on cn_c ((case when a > 0 then a end));
create table cn_r (a int unique);
alter table cn_r_a_key rename to cn_r_a_renamed;
create table cn_cc (a int check (a > b), b int);
create table cn_l8 (a int, check (a > 0 and tableoid is not null));

-- The order keys are checked in, where a row breaks two.
create table cn_l5 (email text);
create unique index cn_l5_lower on cn_l5 (lower(email));
alter table cn_l5 add unique (email);
create table cn_l6 (a int, b int, unique (a), unique (a, b));
create table cn_l7 (a int, b int, unique (a) deferrable, unique (a, b) deferrable);
create table cn_l9 (email text unique, name text);
create table cn_l9kid () inherits (cn_l9);
alter table cn_l9 add unique (email, name);
create table cn_dp (a int, b int, unique (a, b) deferrable, unique (a));
create table cn_pk (a int, b int, unique (a, b));
alter table cn_pk add primary key (a);
create table cn_l7p (a int, b int, unique (a, b) deferrable);
alter table cn_l7p add primary key (a) deferrable;
create table cn_dr (a int, b int, unique (a), unique (a, b));
alter table cn_dr drop constraint cn_dr_a_key, add unique (a);

-- A key made `using index` after a wider one, and a key on a column whose name sorts before a lower-case one's by its bytes.
create table cn_uo (a int, b int, unique (a, b));
create unique index cn_uo_idx on cn_uo (a);
alter table cn_uo add constraint cn_uo_a unique using index cn_uo_idx;
create table cn_mx ("Zed" int, alpha int, unique ("Zed", alpha));

-- What a violation says where it isn't plain.
create table cn_di (email text unique deferrable);
create table cn_m (id int, at date, primary key (id, at)) partition by range (at);
create table cn_m1 partition of cn_m for values from ('2020-01-01') to ('2030-01-01');
create table cn_mref (id int, at date, foreign key (id, at) references cn_m);
create table cn_q (x int check (x > 0)) partition by list (x);
create table cn_q1 partition of cn_q for values in (-1, 1);
create table cn_nnd (a int, unique nulls not distinct (a));
create table cn_nn2 (a int, unique (a), unique nulls not distinct (a));
create table cn_par (x int check (x > 0));
create table cn_ch () inherits (cn_par);
create domain cn_pos as int check (value > 0);
create table cn_dt (v cn_pos);
create table cn_rt (id int primary key);
create table cn_rr (t int references cn_rt on delete restrict);
-- Longer than 63 bytes with a character of two bytes where it's cut, in quotes so the server's encoding doesn't decide its folding.
create table "cn_mb_ääääääääääääääääääääääääääääääääääääääää" (x int unique);
-- What only a partition or a table that inherits has, met through the table above; a partition that's detached; cascades.
create table cn_pdt (id int primary key);
create table cn_pd (id int, v int, w int) partition by range (id);
create table cn_pd1 partition of cn_pd (constraint cn_pd1_v check (v > 0)) for values from (0) to (100);
create unique index cn_pd1_w on cn_pd1 (w);
alter table cn_pd1 add constraint cn_pd1_fk foreign key (w) references cn_pdt;
create table cn_pdref (r int references cn_pd1 (w));
create table cn_ip (x int, k text);
create table cn_ic (y int) inherits (cn_ip);
alter table cn_ic add constraint cn_ic_x check (x < 100);
alter table cn_ic add constraint cn_ic_k unique (k);
create table cn_ict (k text primary key);
alter table cn_ic add constraint cn_ic_fk foreign key (k) references cn_ict;
create table cn_icref (r text references cn_ic (k));
create table cn_dx (id int primary key, t int references cn_pdt, v int check (v > 0)) partition by range (id);
create table cn_dx1 partition of cn_dx for values from (0) to (100);
alter table cn_dx detach partition cn_dx1;
create table cn_oq (id int, at date, v int, primary key (id, at)) partition by range (at);
create table cn_oq1 partition of cn_oq for values from ('2020-01-01') to ('2030-01-01');
create unique index cn_oq1_v on cn_oq1 (v);
create table cn_cs1 (id int primary key);
create table cn_cs2 (r int primary key references cn_cs1 on delete cascade on update cascade);
create table cn_cs3 (d int references cn_cs2 on delete restrict);
create table cn_cs4 (d int not null references cn_cs1 on delete set null);
create table cn_un1 (id int primary key);
create table cn_un2 (r int references cn_un1 on delete cascade);
-- A default that's NULL; a `not null` only a partition or a child has; a `merge` into `only` a partitioned table; keys a partition
-- takes as PostgreSQL does, or doesn't.
create table cn_sd1 (id int primary key);
create table cn_sd2 (a int not null references cn_sd1 on delete set default);
create table cn_snt (id int primary key);
create table cn_sn (id int, r int references cn_snt on delete set null) partition by range (id);
create table cn_sn1 partition of cn_sn (r not null) for values from (0) to (100);
create table cn_pn (id int, v int) partition by range (id);
create table cn_pn1 partition of cn_pn (v not null) for values from (0) to (100);
create table cn_nnp (v int);
create table cn_nnc () inherits (cn_nnp);
alter table cn_nnc alter column v set not null;
create table cn_k12 (a int, at int, constraint cn_k12_u unique (a, at)) partition by range (at);
create table cn_k12c (a int, at int);
create unique index cn_k12c_own on cn_k12c (a, at);
alter table cn_k12 attach partition cn_k12c for values from (0) to (100);
create table cn_k13 (a int, at int, constraint cn_k13_u unique nulls not distinct (a, at)) partition by range (at);
create table cn_k13c (a int, at int, constraint cn_k13c_own unique (a, at));
alter table cn_k13 attach partition cn_k13c for values from (0) to (100);
create table cn_q15 (a int, at int) partition by range (at);
create table cn_q15c partition of cn_q15 (a not null, at not null, constraint cn_q15c_own unique (a, at)) for values from (0) to (100);
alter table cn_q15 add primary key (a, at);
alter table cn_q15 detach partition cn_q15c;
-- `match full`, which a key that's part NULL breaks, as a cascade that sets only some of its columns leaves it; a default that's written
-- `null`; and a foreign key added `not valid` over a row it doesn't hold for.
create table cn_fmt (x int, y int, primary key (x, y));
create table cn_fm1 (a int default 1, b int, foreign key (a, b) references cn_fmt match full on delete set default);
create table cn_mft (x int, y int, primary key (x, y));
create table cn_mf1 (a int, b int, foreign key (a, b) references cn_mft match full on delete set null (a));
create table cn_dnt (id int primary key);
create table cn_dn1 (a int not null default null references cn_dnt on delete set default);
create table cn_wt (id int primary key);
create table cn_w1 (r int, constraint cn_w1_u unique (r));
insert into cn_w1 (r) values (2);
alter table cn_w1 add constraint cn_w1_fk foreign key (r) references cn_wt on update cascade not valid;
-- A default a column has from its domain, and one `alter domain` gives it later; and a partition attached with a foreign key of its own that's
-- the partitioned table's, which PostgreSQL takes for it.
create domain cn_dfl as int default 999;
create table cn_dft (id int primary key);
create table cn_df1 (a cn_dfl references cn_dft on delete set default);
create domain cn_dfs as int;
create table cn_dft2 (id int primary key);
create table cn_df2 (a cn_dfs not null references cn_dft2 on delete set default);
alter domain cn_dfs set default 5;
create table cn_vt (id int primary key);
create table cn_v9 (id int, t int references cn_vt) partition by range (id);
create table cn_v9c (id int, t int, constraint cn_v9c_own_fk foreign key (t) references cn_vt);
alter table cn_v9 attach partition cn_v9c for values from (0) to (100);
-- A domain over another has that one's default as it was when it was made, and `alter domain` on that one doesn't reach it.
create domain cn_d7b as int;
create domain cn_d7 as cn_d7b;
create table cn_dft7 (id int primary key);
create table cn_df7 (a cn_d7 not null references cn_dft7 on delete set default);
alter domain cn_d7b set default 1;
create domain cn_d8b as int default 999;
create domain cn_d8 as cn_d8b;
create table cn_dft8 (id int primary key);
create table cn_df8 (a cn_d8 references cn_dft8 on delete set default);
alter domain cn_d8b drop default;
