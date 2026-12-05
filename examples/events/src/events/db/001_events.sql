-- Events go into one of three partitions, and once every consumer is past the oldest, it's emptied with `truncate`, so reading leaves no dead rows behind.
create sequence events_id;

create table events_event (
  slot bigint not null,
  id bigint not null default nextval('events_id'),
  txid xid8 not null default pg_current_xact_id(),
  queue text not null,
  kind text not null,
  payload text not null,
  source text not null, -- who published it, as a publisher's key is only theirs
  tenant text not null,
  correlation text,
  created_at bigint not null
) partition by list (slot);
create table events_event_0 partition of events_event for values in (0);
create table events_event_1 partition of events_event for values in (1);
create table events_event_2 partition of events_event for values in (2);
create index events_event_txid on events_event (txid);

-- A publisher's key, for as long as it's kept, and the event it went with.
create table events_key (
  source text not null,
  tenant text not null,
  key text not null,
  event bigint not null,
  created_at bigint not null,
  primary key (source, tenant, key)
);

-- Which partition new events go into. Once one isn't, its `step2` is a transaction ID that's only reached once everything that could still be putting
-- events into it has finished, and once every consumer has a tick that's past that, it can be emptied.
create table events_slot (
  slot bigint primary key,
  state text not null, -- current, retired, draining or empty
  since bigint not null,
  step2 xid8
);
insert into events_slot (slot, state, since) values (0, 'current', 0), (1, 'empty', 0), (2, 'empty', 0);

-- A tick is a snapshot: a batch is what's visible in one tick and not in the one before.
create table events_tick (
  id bigint generated always as identity primary key,
  snapshot pg_snapshot not null,
  last_event bigint not null,
  at bigint not null
);

-- Where each consumer has got to. Its row is locked for as long as a batch is being run, which is how only one worker runs it at a time. An ordered consumer
-- waits behind `blocked_by`, the queue's job for an event that failed, with what of its batch it got through before that in `done_through`.
create table events_consumer (
  queue text not null,
  name text not null,
  last_tick bigint not null,
  blocked_by bigint,
  done_through bigint,
  primary key (queue, name)
);
