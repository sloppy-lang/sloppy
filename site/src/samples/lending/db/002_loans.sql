create table loans (
  book_id integer not null,
  reader text not null,
  returned text
);

create view out_now as
  select b.title, l.reader
  from loans l join books b on b.id = l.book_id
  where l.returned is null;
