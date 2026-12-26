-- Loose Surface leaderboard setup. Paste all of this into Supabase > SQL Editor and press Run.
-- It only adds new things. It runs as one step, so if anything fails nothing is changed.
begin;

-- The tables live in a private area the game's web key cannot reach.
-- The game only ever calls the four lb_ functions near the bottom.
create schema lb;
revoke all on schema lb from public, anon, authenticated;

create table lb.stages (id text primary key, min_ms int not null, max_ms int not null);
insert into lb.stages values
 ('canyon',48000,900000),('forest',62000,900000),('alpine',72000,900000),('coast',56000,900000),('summit',66000,900000),
 ('goldrush',300000,2400000),('pikes',220000,2400000),('otago',22500,600000),('ruapuna',8500,60000);

create table lb.players (
  id bigint generated always as identity primary key,
  key_hash bytea not null unique,           -- hash of a random key kept on the player's phone
  name text not null,
  hidden boolean not null default false,    -- set true to take someone off the board
  created_at timestamptz not null default now(),
  last_at timestamptz not null default now());
create unique index players_name on lb.players (lower(name));

create table lb.times (
  player_id bigint not null references lb.players(id) on delete cascade,
  stage text not null references lb.stages(id),
  ms int not null,
  car text not null check (car in ('evo65','evo65x','evo3')),
  sky smallint not null default 0 check (sky between 0 and 3),
  at timestamptz not null default now(),
  primary key (player_id, stage));
create index times_board on lb.times (stage, ms, at);

-- A short-lived counter so nobody can flood the board.
-- Internet addresses are only kept as a scrambled hash, and cleared after about a day.
create table lb.salt (one boolean primary key default true check (one), v bytea not null);
insert into lb.salt(v) values (sha256(convert_to(gen_random_uuid()::text || gen_random_uuid()::text,'utf8')));
create table lb.hits (who bytea not null, hour timestamptz not null, kind text not null, n int not null default 1, primary key (who, hour, kind));

-- Words not allowed in nicknames.
create table lb.words (w text primary key);
insert into lb.words select unnest(array['fuck','fuk','fck','shit','cunt','bitch','bastard','wank','twat','slut','whore','dick','cock','penis','vagina','pussy','tits','boob','porn','rape','rapist','pedo','paedo','molest','nazi','hitler','nigg','negro','fagg','faggot','retard','spastic','chink','kike','tranny','dyke','jizz','semen','dildo','boner','arsehole','asshole','bollock','hori','coon','gook','isis','kkk','suicide','killyour','kys','bugger','prick','anus','orgasm','horny','incest','masturb']);

alter table lb.stages enable row level security;
alter table lb.players enable row level security;
alter table lb.times enable row level security;
alter table lb.salt enable row level security;
alter table lb.hits enable row level security;
alter table lb.words enable row level security;
revoke all on all tables in schema lb from public, anon, authenticated;

create function lb.clean_name(p text) returns text language plpgsql stable set search_path = '' as $$
declare n text := btrim(regexp_replace(coalesce(p,''),'\s+',' ','g')); k text;
begin
  if n !~ '^[A-Za-z0-9āēīōūĀĒĪŌŪ _.-]{2,12}$' or n !~ '[A-Za-zāēīōūĀĒĪŌŪ]' or n ~ '([0-9][^0-9]*){6}' then return null; end if;
  k := regexp_replace(translate(lower(n),'0134578','oieastb'),'[^a-z]','','g');
  if exists (select 1 from lb.words where position(w in k) > 0 or position(w in regexp_replace(k,'(.)\1+','\1','g')) > 0) then return null; end if;
  return n;
end $$;

create function lb.allow(p_kind text, p_max int) returns boolean language plpgsql volatile set search_path = '' as $$
declare h json := nullif(current_setting('request.headers', true),'')::json; ip text; k bytea; c int;
begin
  ip := coalesce(h->>'cf-connecting-ip', split_part(coalesce(h->>'x-forwarded-for',''),',',1), '');
  k := sha256((select v from lb.salt) || convert_to(ip,'utf8'));
  delete from lb.hits where hour < now() - interval '1 day';
  insert into lb.hits(who,hour,kind) values (k, date_trunc('hour',now()), p_kind)
    on conflict (who,hour,kind) do update set n = lb.hits.n + 1 returning n into c;
  return c <= p_max;
end $$;

-- 1. Join the board, or change your name.
create function public.lb_join(p_key uuid, p_name text) returns json language plpgsql volatile security definer set search_path = '' as $$
declare n text := lb.clean_name(p_name); k bytea := sha256(convert_to(p_key::text,'utf8'));
begin
  if p_key is null then return json_build_object('error','key'); end if;
  if not lb.allow('join',20) then return json_build_object('error','busy'); end if;
  if n is null then return json_build_object('error','name'); end if;
  begin
    insert into lb.players(key_hash,name) values (k,n) on conflict (key_hash) do update set name = excluded.name, last_at = now();
  exception when unique_violation then return json_build_object('error','taken'); end;
  return json_build_object('name',n);
end $$;

-- 2. Send a time. Only a personal best is kept.
create function public.lb_submit(p_key uuid, p_stage text, p_ms int, p_car text, p_sky int default 0) returns json language plpgsql volatile security definer set search_path = '' as $$
declare pl lb.players; s lb.stages; b int; r int; t int;
begin
  if not lb.allow('time',240) then return json_build_object('error','busy'); end if;
  select * into pl from lb.players where key_hash = sha256(convert_to(p_key::text,'utf8'));
  if pl.id is null then return json_build_object('error','player'); end if;
  select * into s from lb.stages where id = p_stage;
  if s.id is null or p_ms is null or p_ms < s.min_ms or p_ms > s.max_ms or p_car is null or p_car not in ('evo65','evo65x','evo3')
     or (p_car = 'evo65x' and p_stage <> 'ruapuna') or coalesce(p_sky,0) not between 0 and 3 then
    return json_build_object('error','time'); end if;
  insert into lb.times(player_id,stage,ms,car,sky) values (pl.id,s.id,p_ms,p_car,coalesce(p_sky,0))
    on conflict (player_id,stage) do update set ms = excluded.ms, car = excluded.car, sky = excluded.sky, at = now() where excluded.ms < lb.times.ms;
  update lb.players set last_at = now() where id = pl.id;
  select ms into b from lb.times where player_id = pl.id and stage = s.id;
  select count(*) filter (where x.ms < b) + 1, count(*) into r, t from lb.times x join lb.players q on q.id = x.player_id where x.stage = s.id and not q.hidden;
  return json_build_object('ms',b,'rank',r,'of',t);
end $$;

-- 3. Read the board for one stage: the fastest 50, and you if you are further down.
create function public.lb_board(p_stage text, p_key uuid default null) returns json language sql stable security definer set search_path = '' as $$
  with me as (select id from lb.players where p_key is not null and key_hash = sha256(convert_to(p_key::text,'utf8'))),
  a as (select rank() over (order by t.ms) as r, row_number() over (order by t.ms, t.at) as o, p.name, t.ms, t.car, t.sky, t.player_id = (select id from me) as mine
        from lb.times t join lb.players p on p.id = t.player_id where t.stage = p_stage and not p.hidden)
  select json_build_object('of',(select count(*) from a),'rows',coalesce((select json_agg(json_build_object('r',r,'n',name,'t',ms,'c',car,'k',sky,'me',coalesce(mine,false)) order by o) from a where o <= 50 or mine),'[]'::json));
$$;

-- 4. Leave: takes your name and every time off the board.
create function public.lb_leave(p_key uuid) returns json language plpgsql volatile security definer set search_path = '' as $$
begin
  if not lb.allow('leave',20) then return json_build_object('error','busy'); end if;
  delete from lb.players where key_hash = sha256(convert_to(p_key::text,'utf8'));
  return json_build_object('ok',true);
end $$;

-- The game's public key may call those four and nothing else.
revoke execute on all functions in schema lb from public, anon, authenticated;
revoke execute on function public.lb_join(uuid,text), public.lb_submit(uuid,text,int,text,int), public.lb_board(text,uuid), public.lb_leave(uuid) from public, authenticated;
grant execute on function public.lb_join(uuid,text), public.lb_submit(uuid,text,int,text,int), public.lb_board(text,uuid), public.lb_leave(uuid) to anon;

commit;
