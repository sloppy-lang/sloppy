insert into users (id, name, nick, email, age, active, balance, avatar) values
  (1, 'Ada', 'a', 'ada@x', 36, 1, 10.5, x'00ff'),
  (2, 'Bob', null, 'bob@x', null, 0, 0, null),
  (3, 'Cy', null, 'cy@x', 20, 1, -1.5, null),
  (4, '', '', '', 0, 0, 0, x'');
insert into orders (id, user_id, status, total, note, shipped_at) values
  (1, 1, 'paid', 150, 'gift', '2026-01-01'),
  (2, 1, 'draft', 19.5, null, null),
  (3, 3, 'shipped', null, 'x', null);
insert into items values (1, 'a', 1, 1.5), (1, 'b', 2, 0.25), (2, 'a', 3, 9);
insert into tags values ('x', 1), ('y', null);
insert into part values (1, 'a', 1), (2, 'a', 0), (3, 'b', 0);
insert into Mixed values (1, 'now', null);
insert into docs values ('hello', 'world'), ('a', null);
insert into loose_pk values (null, 1), (null, 'two'), ('k', 2.5);
insert into typed (a, b, c, d, e, f, g, h, i, j) values (1, 2, 3.5, 'd', x'01', 1, 'g', 1.5, '2026-01-01', 'any'), (null, 3, null, null, null, null, null, null, null, null);
insert into computed (id, width, height) values (1, 2, 3), (2, 4, null);
insert into parents values (1, null, 'root'), (2, 1, 'child');
insert into orphans values (null, null), (null, null), ('c', 1);
