create table people (id serial primary key, full_name text not null, nick text);
create table pets (id serial primary key, owner int references people (id) on delete cascade, name text);
