-- IBI CHECKERS 9: read-only statistics, daily ranking and private replay history.
-- Run once in SQL Editor. Does not change existing auth, moves, ratings, coins or payments.
-- New replay/contest records begin after installation. Safe to rerun.
begin;
create table if not exists public.ibi_v9_frames (
  game_id uuid not null references public.games(id) on delete cascade,
  revision bigint not null,
  board jsonb not null,
  primary key(game_id,revision)
);
create table if not exists public.ibi_v9_results (
  game_id uuid primary key references public.games(id) on delete cascade,
  completed_at timestamptz not null default clock_timestamp(),
  ranked boolean not null default false
);
create index if not exists ibi_v9_results_day on public.ibi_v9_results(completed_at) where ranked;
alter table public.ibi_v9_frames enable row level security;
alter table public.ibi_v9_results enable row level security;
revoke all on public.ibi_v9_frames,public.ibi_v9_results from public,anon,authenticated;

create or replace function public.ibi_v9_capture() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if tg_op='INSERT' then
    if new.board is not null and new.revision is not null then
      insert into public.ibi_v9_frames values(new.id,new.revision,to_jsonb(new.board)) on conflict do nothing;
    end if;
  elsif tg_op='UPDATE' then
    if new.board is distinct from old.board and new.board is not null and new.revision is not null then
      if old.board is not null and old.revision is not null then
        insert into public.ibi_v9_frames values(old.id,old.revision,to_jsonb(old.board)) on conflict do nothing;
      end if;
      if new.revision<=500 then
        insert into public.ibi_v9_frames values(new.id,new.revision,to_jsonb(new.board)) on conflict do nothing;
      end if;
    end if;
    if old.status='active' and new.status='finished' then
      if new.board is not null and new.revision is not null then
        insert into public.ibi_v9_frames values(new.id,new.revision,to_jsonb(new.board)) on conflict do nothing;
      end if;
      insert into public.ibi_v9_results(game_id, ranked) values(new.id,
        coalesce(to_jsonb(new)->>'ranked',to_jsonb(new)->>'is_ranked','false')='true') on conflict do nothing;
    end if;
  end if;
  return new;
end $$;
revoke all on function public.ibi_v9_capture() from public,anon,authenticated;
drop trigger if exists zz_ibi_v9_capture on public.games;
create trigger zz_ibi_v9_capture after insert or update on public.games for each row execute function public.ibi_v9_capture();

create or replace function public.ibi_v9_hub() returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  me uuid:=auth.uid(); xp bigint:=null; hist jsonb; daily jsonb;
  day_start timestamptz:=date_trunc('day',now() at time zone 'Asia/Bishkek') at time zone 'Asia/Bishkek';
begin
  if me is null or not exists(select 1 from public.players where id=me) then raise exception 'Authentication required'; end if;
  -- XP is the already established IBI 8 experience total, when its migration exists.
  if to_regclass('public.ibi_v8_matches') is not null then
    execute 'select coalesce(sum(case when p1=$1 then xp1 else xp2 end),0) from public.ibi_v8_matches where completed_at is not null and (p1=$1 or p2=$1)' into xp using me;
  end if;
  select coalesce(jsonb_agg(to_jsonb(h) order by h.date desc),'[]'::jsonb) into hist from (
    select g.id,coalesce(r.completed_at,g.created_at) as date,
      p.username as opponent,
      case when g.winner is null then 'draw' when g.winner=me then 'win' else 'loss' end as outcome,
      exists(select 1 from public.ibi_v9_frames f where f.game_id=g.id) as has_replay
    from public.games g left join public.ibi_v9_results r on r.game_id=g.id
    left join public.players p on p.id=case when g.player1=me then g.player2 else g.player1 end
    where g.status='finished' and (g.player1=me or g.player2=me)
    order by coalesce(r.completed_at,g.created_at) desc limit 50
  ) h;
  select coalesce(jsonb_agg(to_jsonb(s) order by s.points desc,s.rating desc,s.id),'[]'::jsonb) into daily from (
    select p.id,p.username,p.avatar,p.rating,sum(case when g.winner=p.id then 3 when g.winner is null then 1 else 0 end)::int as points
    from public.ibi_v9_results r join public.games g on g.id=r.game_id
    join public.players p on p.id in (g.player1,g.player2)
    where r.ranked and r.completed_at>=day_start and r.completed_at<day_start+interval '1 day' and g.status='finished'
    group by p.id,p.username,p.avatar,p.rating
    having sum(case when g.winner=p.id then 3 when g.winner is null then 1 else 0 end)>0
    order by points desc,p.rating desc,p.id limit 50
  ) s;
  return jsonb_build_object('xp',xp,'history',hist,'daily',daily);
end $$;

create or replace function public.ibi_v9_replay(p_game uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare me uuid:=auth.uid(); g public.games%rowtype; frames jsonb; first_rev bigint; last_rev bigint; frame_count bigint;
begin
  if me is null then raise exception 'Authentication required'; end if;
  select * into g from public.games where id=p_game and status='finished' and (player1=me or player2=me);
  if not found then raise exception 'Game unavailable'; end if;
  select coalesce(jsonb_agg(f.board order by f.revision),'[]'::jsonb),min(f.revision),max(f.revision),count(*)
    into frames,first_rev,last_rev,frame_count from public.ibi_v9_frames f where f.game_id=p_game;
  return jsonb_build_object('frames',frames,'complete',coalesce(first_rev=0 and last_rev=g.revision and frame_count=last_rev-first_rev+1,false));
end $$;
revoke all on function public.ibi_v9_hub(),public.ibi_v9_replay(uuid) from public,anon,authenticated;
grant execute on function public.ibi_v9_hub(),public.ibi_v9_replay(uuid) to authenticated;
commit;
