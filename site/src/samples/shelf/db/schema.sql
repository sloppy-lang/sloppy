-- A database's schema, from `sloppy sql pull`. Pull it again rather than changing it here.

CREATE TABLE books (
    id integer primary key,
    title text not null,
    year integer
  );

CREATE TABLE loans (
    book_id integer not null references books (id),
    reader text not null,
    returned text
  );

CREATE INDEX loans_reader on loans (reader);

