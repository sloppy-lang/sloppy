-- Rows chosen to break wrong claims: NULLs wherever they're allowed, users with no orders, orders with no lines.
insert into users (name, email, nickname, bio, age, tags, settings) values
  ('Ada', 'ada@x.no', 'ada', 'hi', 36, '{a,b}', '{"theme":"dark"}'),
  ('Bob', 'bob@x.no', null, null, null, '{}', null),
  ('Cy', 'cy@x.no', null, null, null, '{}', 'null');
insert into products (sku, title, price, weight, description) values
  ('a', 'Apple', 1.50, 0.2, 'nice'), ('b', 'Bread', 3.00, null, null), ('c', 'Cider', 9.99, null, null);
insert into orders (user_id, status, note, shipped_at, shipping) values
  (1, 'paid', 'gift', now(), row('Main', 'Oslo')), (1, 'draft', null, null, null), (2, 'shipped', null, null, row(null, null));
insert into order_lines values (1, 1, 2), (1, 2, 1), (3, 1, 5);
insert into reviews (product_id, user_id, stars, body) values (1, 1, 5, 'great'), (1, null, 1, null), (2, 2, 3, null);
insert into categories (parent_id, name) values (null, 'root'), (1, 'child'), (2, 'leaf');
