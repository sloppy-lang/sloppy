create table notes (id integer primary key, body text not null);
create index notes_body on notes (body);
