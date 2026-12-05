create table orders (
  id serial primary key,
  note text nul -- // error `nul`: syntax error at or near "nul"
);
