-- ============================================================
-- Round 1b server floor for «أسئلة وأحكام»
-- Run once in the Supabase SQL editor, AFTER round1a-server.sql
-- (which is already live). Safe to run again: every statement is
-- idempotent and additive.
--
-- What this does, in order:
--   1. Backs up the current row before touching anything.
--   2. Installs small helpers for the new families (pool and
--      permutation checks, play entries, authoritative award
--      finishing, xo/rps/wheel result computation).
--   3. Replaces apply_intent with the Round 1a function extended
--      by the remaining game families, each with a written guard:
--      mini answer/reveal and writing games (مين أكتر؟, لو خيّروك,
--      خمّن إجابتي, أكمل الجملة, لو كنا…, رسالة من القلب,
--      سؤال عميق), صح ولا غلط عني, رتّبها على ذوقي, أكمل القصة,
--      إكس أو, حجرة ورقة مقص, عجلة الحظ (result generated here,
--      under the spin id), لعبة الذاكرة, كلمة السر, صيد الكنز,
--      أغنية وكلمة, أسئلة على السريع, and tournaments. أحكام as
--      its own entry already rides the cards.* intents from 1a,
--      including the wheel's dare segment below.
--   4. Fixes the dare index bound from Round 1a: the dares bank
--      has 100 entries, so every dare bound is 0..99 (draw, swap,
--      dare_change, solo_seen, wheel dare deal).
--
-- Scoring: the current award amount of each game, as shared
-- points to both players and equal XP to both, exactly once per
-- round id through tdg_award. The XP delta of each event is the
-- one the pre-1b client already paid. Statistics counters ride
-- in the entitled actor's patch, exactly as in Round 1a; scores,
-- XP, the awarded set, the ledger and the play log are always
-- recomputed here from the stored state, never trusted.
--
-- Nothing is migrated and no state is rewritten: the couple's
-- zeroed fresh state and every statistics count survive as-is.
-- Direct writes are NOT revoked in this round. That is Round 1c,
-- with chess and drawing.
-- ============================================================

begin;

-- 1) Backup of the row as it is now ---------------------------------
create table if not exists public.tdg_round1b_backup (
  id text primary key,
  state jsonb,
  version bigint,
  created_at timestamptz not null default now()
);
alter table public.tdg_round1b_backup enable row level security;
insert into public.tdg_round1b_backup (id, state, version)
select id, state::jsonb, version from public.topics_dares_game where id = 'main'
on conflict (id) do nothing;

-- 2) Helpers for the Round 1b families ------------------------------

create or replace function public.tdg_other(p text)
returns text language sql immutable as $$
  select case when p = 'a' then 'b' else 'a' end
$$;

create or replace function public.tdg_name(s jsonb, p text)
returns text language sql immutable as $$
  select coalesce(nullif(s->>(case when p = 'a' then 'nameA' else 'nameB' end), ''),
                  case when p = 'a' then 'محمد' else 'هاجر' end)
$$;

-- Guard number or null when absent/invalid.
create or replace function public.tdg_gnum(g jsonb, k text)
returns numeric language sql immutable as $$
  select public.tdg_jnum(g, array[k], null)
$$;

create or replace function public.tdg_text_ok(t text, max_len integer)
returns boolean language sql immutable as $$
  select t is not null and char_length(btrim(t)) between 1 and max_len
$$;

create or replace function public.tdg_rid_ok(r text)
returns boolean language sql immutable as $$
  select r is not null and char_length(r) between 4 and 40
$$;

-- A dealt index must sit inside its bank and be recorded in the
-- used pool the client patched in; the pool itself stays in range.
create or replace function public.tdg_pool_ok(pool jsonb, idx integer, bank_size integer)
returns boolean language plpgsql immutable as $$
begin
  return jsonb_typeof(pool) = 'array'
     and idx is not null
     and bank_size between 1 and 1000
     and idx between 0 and bank_size - 1
     and pool @> to_jsonb(idx)
     and jsonb_array_length(pool) <= bank_size
     and not exists (select 1 from jsonb_array_elements_text(pool) e
                      where e !~ '^[0-9]+$' or e::integer not between 0 and bank_size - 1);
end $$;

create or replace function public.tdg_perm4(a jsonb)
returns boolean language plpgsql immutable as $$
begin
  return jsonb_typeof(a) = 'array'
     and jsonb_array_length(a) = 4
     and (select count(distinct e) from jsonb_array_elements_text(a) e) = 4
     and not exists (select 1 from jsonb_array_elements_text(a) e
                      where e !~ '^[0-3]$');
end $$;

create or replace function public.tdg_ar_num(n numeric)
returns text language sql immutable as $$
  select translate(trunc(n)::bigint::text, '0123456789', '٠١٢٣٤٥٦٧٨٩')
$$;

-- Mirrors the client's fmtDur for play-log text.
create or replace function public.tdg_fmt_dur(sec numeric)
returns text language plpgsql immutable as $$
declare
  s integer := round(coalesce(sec, 0))::integer;
  m integer;
begin
  if s % 60 = 0 then
    m := s / 60;
    if m = 1 then return 'دقيقة'; end if;
    if m = 2 then return 'دقيقتين'; end if;
    if m <= 10 then return public.tdg_ar_num(m) || ' دقايق'; end if;
    return public.tdg_ar_num(m) || ' دقيقة';
  end if;
  m := s / 60;
  if m = 0 then return public.tdg_ar_num(s) || ' ثانية'; end if;
  return (case when m = 1 then 'دقيقة' when m = 2 then 'دقيقتين'
               else public.tdg_ar_num(m) || ' دقايق' end)
         || ' و' || public.tdg_ar_num(s % 60) || ' ثانية';
end $$;

create or replace function public.tdg_play_entry(
  kind text, txt text, asker text, answerer text,
  rating numeric, points numeric, now_ms numeric)
returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', now_ms::bigint, 'kind', kind, 'text', txt,
    'askerKey', asker, 'answererKey', answerer,
    'rating', rating, 'points', points,
    'createdAt', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
$$;

-- Strip every authoritative and meta slice back to the stored
-- state. Non-scoring intents end here, so a patch can never smuggle
-- points or counters into a move that earned none.
create or replace function public.tdg_reset_meta(new_s jsonb, old_s jsonb)
returns jsonb language plpgsql immutable as $$
declare k text;
begin
  foreach k in array array['scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily',
                           'sess','celeb','achA','achB','streak','champs','tourney',
                           'memMeta','v2'] loop
    new_s := jsonb_set(new_s, array[k], coalesce(old_s->k, 'null'::jsonb));
  end loop;
  new_s := jsonb_set(new_s, '{awarded}', coalesce(old_s->'awarded', '{}'::jsonb));
  new_s := jsonb_set(new_s, '{plays}', coalesce(old_s->'plays', '[]'::jsonb));
  return new_s;
end $$;

-- Finish a scoring intent: meta counters from the entitled actor's
-- patch (type-checked, as in Round 1a), then scores, XP, the
-- awarded set, the ledger and the play entry recomputed here.
-- The daily-challenge XP (+15) and tournament-champion XP (+20)
-- the client already paid optimistically are added when the patch
-- shows that exact flip against the stored state. A round id that
-- was already awarded changes no score, counter or log entry.
create or replace function public.tdg_finish_award(
  new_s jsonb, old_s jsonb, patch jsonb, round_id text, kind text,
  actor text, shared numeric, xp_each numeric, entry jsonb)
returns jsonb language plpgsql stable as $$
declare
  daily_flip boolean;
  tourney_flip boolean;
  k text;
begin
  if round_id is null or round_id = ''
     or coalesce(old_s->'awarded', '{}'::jsonb) ? round_id
     or exists (select 1 from jsonb_array_elements(coalesce(old_s #> '{v2,ledger}', '[]'::jsonb)) e
                 where e->>'id' = round_id) then
    return public.tdg_reset_meta(new_s, old_s);
  end if;
  daily_flip :=
    (coalesce((patch #>> '{v2,night,challenge,done}')::boolean, false)
     or coalesce((patch #>> '{daily,done}')::boolean, false))
    and not coalesce((old_s #>> '{v2,night,challenge,done}')::boolean, false);
  tourney_flip :=
    coalesce((patch #>> '{tourney,done}')::boolean, false)
    and not coalesce((old_s #>> '{tourney,done}')::boolean, false)
    and coalesce(old_s #>> '{tourney,rid}', '') <> ''
    and (patch #>> '{tourney,rid}') = (old_s #>> '{tourney,rid}')
    and (patch #>> '{tourney,champ}') in ('a', 'b');
  foreach k in array array['cntA','cntB','day','daily','sess','achA','achB','streak','memMeta'] loop
    if jsonb_typeof(patch->k) = 'object' then
      new_s := jsonb_set(new_s, array[k], patch->k);
    else
      new_s := jsonb_set(new_s, array[k], coalesce(old_s->k, '{}'::jsonb));
    end if;
  end loop;
  if jsonb_typeof(patch->'champs') = 'array' and jsonb_array_length(patch->'champs') <= 20 then
    new_s := jsonb_set(new_s, '{champs}', patch->'champs');
  else
    new_s := jsonb_set(new_s, '{champs}', coalesce(old_s->'champs', '[]'::jsonb));
  end if;
  if jsonb_typeof(patch->'tourney') = 'object' or patch->'tourney' = 'null'::jsonb then
    new_s := jsonb_set(new_s, '{tourney}', patch->'tourney');
  else
    new_s := jsonb_set(new_s, '{tourney}', coalesce(old_s->'tourney', 'null'::jsonb));
  end if;
  if jsonb_typeof(patch->'celeb') = 'object' or patch->'celeb' = 'null'::jsonb then
    new_s := jsonb_set(new_s, '{celeb}', patch->'celeb');
  else
    new_s := jsonb_set(new_s, '{celeb}', coalesce(old_s->'celeb', 'null'::jsonb));
  end if;
  new_s := jsonb_set(new_s, '{scoreA}', old_s->'scoreA');
  new_s := jsonb_set(new_s, '{scoreB}', old_s->'scoreB');
  new_s := jsonb_set(new_s, '{xpA}', old_s->'xpA');
  new_s := jsonb_set(new_s, '{xpB}', old_s->'xpB');
  new_s := jsonb_set(new_s, '{awarded}', coalesce(old_s->'awarded', '{}'::jsonb));
  new_s := jsonb_set(new_s, '{v2}', old_s->'v2');
  new_s := public.tdg_award(new_s, round_id, kind, actor, shared, xp_each);
  if daily_flip then
    new_s := jsonb_set(new_s, '{v2,night,challenge,done}', 'true'::jsonb);
    new_s := jsonb_set(new_s, '{xpA}', to_jsonb(public.tdg_jnum(new_s, '{xpA}') + 15));
    new_s := jsonb_set(new_s, '{xpB}', to_jsonb(public.tdg_jnum(new_s, '{xpB}') + 15));
    new_s := jsonb_set(new_s, '{v2,xp}', jsonb_build_object(
      'a', public.tdg_jnum(new_s, '{xpA}'), 'b', public.tdg_jnum(new_s, '{xpB}')));
  end if;
  if tourney_flip then
    new_s := jsonb_set(new_s, '{xpA}', to_jsonb(public.tdg_jnum(new_s, '{xpA}') + 20));
    new_s := jsonb_set(new_s, '{xpB}', to_jsonb(public.tdg_jnum(new_s, '{xpB}') + 20));
    new_s := jsonb_set(new_s, '{v2,xp}', jsonb_build_object(
      'a', public.tdg_jnum(new_s, '{xpA}'), 'b', public.tdg_jnum(new_s, '{xpB}')));
  end if;
  if entry is not null then
    new_s := jsonb_set(new_s, '{plays}', (
      select coalesce(jsonb_agg(e order by ord), '[]'::jsonb) from (
        select e, ord from (
          select entry as e, 0 as ord
          union all
          select e, row_number() over () from jsonb_array_elements(coalesce(old_s->'plays','[]'::jsonb)) e
        ) all_e order by ord limit 100
      ) capped(e, ord)));
  else
    new_s := jsonb_set(new_s, '{plays}', coalesce(old_s->'plays', '[]'::jsonb));
  end if;
  return new_s;
end $$;

-- إكس أو result from the board itself: {mark, line} or null.
create or replace function public.tdg_xo_result(board jsonb)
returns jsonb language plpgsql immutable as $$
declare
  lines integer[][] := array[[0,1,2],[3,4,5],[6,7,8],[0,3,6],[1,4,7],[2,5,8],[0,4,8],[2,4,6]];
  l integer[];
  v text;
begin
  if jsonb_typeof(board) <> 'array' or jsonb_array_length(board) <> 9 then
    return 'null'::jsonb;
  end if;
  foreach l slice 1 in array lines loop
    v := board->>l[1];
    if v is not null and v = board->>l[2] and v = board->>l[3] then
      return jsonb_build_object('mark', v, 'line', to_jsonb(l));
    end if;
  end loop;
  return 'null'::jsonb;
end $$;

-- حجرة ورقة مقص winner by player, or null on a tie.
create or replace function public.tdg_rps_winner(pick_a text, pick_b text)
returns text language sql immutable as $$
  select case
    when pick_a = pick_b then null
    when (pick_a, pick_b) in (('rock','scissors'), ('scissors','paper'), ('paper','rock')) then 'a'
    else 'b' end
$$;

-- عجلة الحظ point segments, mirroring WHEEL_SEGS in the client.
create or replace function public.tdg_wheel_pts(seg integer)
returns integer language sql immutable as $$
  select case seg when 0 then 2 when 2 then 3 when 4 then 5 when 6 then 1 else 0 end
$$;

create or replace function public.apply_intent(
  p_expected_version bigint,
  p_intent_id text,
  p_actor text,
  p_type text,
  p_payload jsonb,
  p_build integer)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  row_rec record;
  old_s jsonb;
  new_s jsonb;
  guard jsonb := coalesce(p_payload->'guard', '{}'::jsonb);
  patch jsonb := coalesce(p_payload->'patch', '{}'::jsonb);
  solo_seen jsonb := coalesce(p_payload->'soloSeen', '[]'::jsonb);
  allowed text[];
  k text;
  prior record;
  slice jsonb := '{}'::jsonb;
  ver_after bigint;
  cur jsonb;
  idx integer;
  kind text;
  other_player text;
  entry jsonb;
  mem_list jsonb;
  nq integer;
  matches integer;
  complete boolean;
  last_rose numeric;
  patch_daily_done boolean := false;
  sub jsonb;
  pts numeric;
  exact_n integer;
  winner_p text;
  cell_n integer;
  board jsonb;
  xo_res jsonb;
  seg_n integer;
  rid_t text;
  seq_n numeric;
  flag_b boolean;
  now_ms numeric := (extract(epoch from now()) * 1000);
begin
  if p_actor not in ('a','b') then
    return jsonb_build_object('status','rejected','reason','bad_actor');
  end if;
  if p_intent_id is null or char_length(p_intent_id) not between 4 and 120 then
    return jsonb_build_object('status','rejected','reason','bad_intent_id');
  end if;
  if coalesce(p_build, 0) < 38 then
    return jsonb_build_object('status','upgrade_required','reason','old_build');
  end if;
  allowed := case p_type
    when 'cards.draw' then array['current','usedTopics','usedDares','cardSeq','v2']
    when 'cards.complete' then array['current','turn','plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','v2']
    when 'cards.pass' then array['current','v2']
    when 'cards.swap' then array['current','usedDares','v2']
    when 'cards.dare_change' then array['current','usedDares','v2']
    when 'cards.replace_ai' then array['current','v2']
    when 'compat.start' then array['compat','compatRecent','v2']
    when 'compat.answer' then array['compat','plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','v2']
    when 'compat.close' then array['compat','v2']
    when 'invite.propose' then array['room','v2']
    when 'invite.accept' then array['room','v2']
    when 'invite.cancel' then array['room','v2']
    when 'invite.close' then array['room','v2']
    when 'invite.expire' then array['room','v2']
    when 'rose.send' then array['roses','v2']
    when 'rose.collect' then array['roses','v2']
    when 'memory.save' then array['memories','v2']
    when 'memory.edit' then array['memories','v2']
    when 'memory.remove' then array['memories','v2']
    when 'solo_seen.sync' then array['v2']
    when 'system.migrate' then array['v2']
    when 'mini.draw' then array['currentMini','usedMini','cardSeq','v2']
    when 'mini.resolve' then array['currentMini','usedMini','cardSeq'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'mini.skip' then array['currentMini','usedMini','cardSeq','v2']
    when 'mini.who_vote' then array['currentMini'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'mini.who_next' then array['currentMini','usedMini','cardSeq','v2']
    when 'mini.close' then array['currentMini','v2']
    when 'tf.draw' then array['tf','usedPools','v2']
    when 'tf.guess' then array['tf','v2']
    when 'tf.truth' then array['tf'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'tf.close' then array['tf','v2']
    when 'rank.start' then array['rank','usedPools','v2']
    when 'rank.owner' then array['rank','v2']
    when 'rank.guess' then array['rank'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'rank.close' then array['rank','v2']
    when 'story.start' then array['story','usedPools','v2']
    when 'story.line' then array['story'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'story.end' then array['story'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'story.close' then array['story','v2']
    when 'xo.start' then array['xo','v2']
    when 'xo.move' then array['xo'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'xo.close' then array['xo','v2']
    when 'rps.start' then array['rps','v2']
    when 'rps.pick' then array['rps'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'rps.close' then array['rps','v2']
    when 'wheel.spin' then array['wheelSpin','cardSeq','v2']
    when 'wheel.result' then array['wheelSpin','wheelLast','current','currentMini','usedTopics','usedDares','usedMini','cardSeq'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'mem.start' then array['memory','v2']
    when 'mem.flip' then array['memory','v2']
    when 'mem.resolve' then array['memory'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'mem.close' then array['memory','v2']
    when 'word.start' then array['wordg','usedPools','v2']
    when 'word.guess' then array['wordg'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'word.close' then array['wordg','v2']
    when 'treasure.start' then array['treasure','usedPools','v2']
    when 'treasure.claim' then array['treasure'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'treasure.timeout' then array['treasure'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'treasure.close' then array['treasure','v2']
    when 'song.start' then array['song','usedPools','v2']
    when 'song.done' then array['song'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'song.close' then array['song','v2']
    when 'rapid.start' then array['rapid','usedPools','v2']
    when 'rapid.correct' then array['rapid','usedPools'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'rapid.finish' then array['rapid'] || array['plays','awarded','scoreA','scoreB','xpA','xpB','cntA','cntB','day','daily','sess','celeb','achA','achB','streak','champs','tourney','memMeta','v2']
    when 'rapid.close' then array['rapid','v2']
    when 'tourney.start' then array['tourney','v2']
    when 'tourney.cancel' then array['tourney','v2']
    else null end;
  if allowed is null then
    return jsonb_build_object('status','rejected','reason','unknown_type');
  end if;
  if jsonb_typeof(patch) <> 'object' or pg_column_size(patch) > 262144 then
    return jsonb_build_object('status','rejected','reason','bad_patch');
  end if;

  select * into row_rec from public.topics_dares_game where id = 'main' for update;
  if not found then
    return jsonb_build_object('status','rejected','reason','no_row');
  end if;

  select * into prior from public.tdg_intents where intent_id = p_intent_id;
  if found then
    return jsonb_build_object('status','duplicate',
      'version', prior.version_after,
      'slice', coalesce(prior.result->'slice', '{}'::jsonb));
  end if;

  old_s := public.tdg_prepare(row_rec.state::jsonb, true);
  if p_expected_version is not null and p_expected_version <> row_rec.version then
    return jsonb_build_object('status','conflict',
      'version', row_rec.version, 'state', old_s);
  end if;

  new_s := old_s;
  foreach k in array allowed loop
    if patch ? k then new_s := jsonb_set(new_s, array[k], patch->k); end if;
  end loop;
  other_player := case when p_actor = 'a' then 'b' else 'a' end;
  cur := old_s->'current';

  -- Guards, family by family. A rejected intent writes nothing.
  if p_type = 'cards.draw' then
    kind := guard->>'kind';
    idx := nullif(guard->>'index','')::integer;
    if coalesce(cur,'null'::jsonb) <> 'null'::jsonb then
      return public.tdg_reject('card_open', old_s, row_rec.version); end if;
    if (old_s->>'turn') <> p_actor or (guard->>'drawer') <> p_actor
       or (guard->>'forPlayer') <> other_player then
      return public.tdg_reject('not_your_turn', old_s, row_rec.version); end if;
    if kind not in ('topic','dare')
       or (new_s #>> '{current,kind}') <> kind
       or (new_s #>> '{current,drawer}') <> p_actor
       or (new_s #>> '{current,forPlayer}') <> other_player
       or public.tdg_jnum(new_s, '{current,seq}') <> public.tdg_jnum(old_s, '{cardSeq}') + 1
       or public.tdg_jnum(new_s, '{cardSeq}') <> public.tdg_jnum(old_s, '{cardSeq}') + 1 then
      return public.tdg_reject('bad_card', old_s, row_rec.version); end if;
    if idx is null then
      if coalesce((guard->>'aiApproved')::boolean, false) is not true
         or not public.tdg_ai_guard(new_s #>> '{current,text}') then
        return public.tdg_reject('ai_not_approved', old_s, row_rec.version); end if;
    else
      if (kind = 'topic' and idx not between 0 and 339)
         or (kind = 'dare' and idx not between 0 and 99) then
        return public.tdg_reject('bad_index', old_s, row_rec.version); end if;
      if exists (select 1 from public.tdg_solo_seen
                  where kind = kind and card_index = idx) then
        return public.tdg_reject('solo_seen', old_s, row_rec.version); end if;
      if kind = 'topic' then
        if coalesce((guard->>'closeness')::boolean, false)
             is distinct from public.tdg_is_closeness(idx) then
          return public.tdg_reject('bad_tag', old_s, row_rec.version); end if;
        if public.tdg_is_closeness(idx)
           and not (public.tdg_jnum(old_s, '{v2,dealing,cardsTonight}') >= 3
                    and public.tdg_jnum(old_s, '{v2,dealing,sinceCloseness}', 4) >= 4) then
          return public.tdg_reject('spacing', old_s, row_rec.version); end if;
        if not (coalesce(new_s->'usedTopics','[]'::jsonb) @> to_jsonb(idx)) then
          return public.tdg_reject('used_missing', old_s, row_rec.version); end if;
      else
        if not (coalesce(new_s->'usedDares','[]'::jsonb) @> to_jsonb(idx)) then
          return public.tdg_reject('used_missing', old_s, row_rec.version); end if;
      end if;
    end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');
    new_s := public.tdg_deal_note(new_s, kind, idx,
               kind = 'topic' and public.tdg_is_closeness(idx));
    new_s := jsonb_set(new_s, '{scoreA}', old_s->'scoreA');
    new_s := jsonb_set(new_s, '{scoreB}', old_s->'scoreB');
    new_s := jsonb_set(new_s, '{xpA}', old_s->'xpA');
    new_s := jsonb_set(new_s, '{xpB}', old_s->'xpB');
    new_s := jsonb_set(new_s, '{plays}', coalesce(old_s->'plays','[]'::jsonb));
    new_s := jsonb_set(new_s, '{awarded}', coalesce(old_s->'awarded','{}'::jsonb));

  elsif p_type = 'cards.complete' then
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_jnum(guard, '{seq}')
       or (cur->>'kind') <> (guard->>'kind') then
      return public.tdg_reject('stale_card', old_s, row_rec.version); end if;
    if (cur->>'forPlayer') <> p_actor then
      return public.tdg_reject('answerer_only', old_s, row_rec.version); end if;
    if coalesce(new_s->'current','null'::jsonb) <> 'null'::jsonb
       or (new_s->>'turn') <> p_actor then
      return public.tdg_reject('bad_complete', old_s, row_rec.version); end if;
    -- Authoritative scoring and play entry, built from the old card.
    patch_daily_done := coalesce((new_s #>> '{v2,night,challenge,done}')::boolean, false)
      and not coalesce((old_s #>> '{v2,night,challenge,done}')::boolean, false);
    new_s := jsonb_set(new_s, '{scoreA}', old_s->'scoreA');
    new_s := jsonb_set(new_s, '{scoreB}', old_s->'scoreB');
    new_s := jsonb_set(new_s, '{xpA}', old_s->'xpA');
    new_s := jsonb_set(new_s, '{xpB}', old_s->'xpB');
    new_s := jsonb_set(new_s, '{awarded}', coalesce(old_s->'awarded','{}'::jsonb));
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');
    new_s := public.tdg_award(new_s, 'card:' || (cur->>'seq'),
               cur->>'kind', p_actor,
               case when cur->>'kind' = 'dare' then 3 else 2 end,
               case when cur->>'kind' = 'dare' then 3 else 2 end);
    if patch_daily_done then
      new_s := jsonb_set(new_s, '{v2,night,challenge,done}', 'true'::jsonb);
      new_s := jsonb_set(new_s, '{xpA}', to_jsonb(public.tdg_jnum(new_s, '{xpA}') + 15));
      new_s := jsonb_set(new_s, '{xpB}', to_jsonb(public.tdg_jnum(new_s, '{xpB}') + 15));
      new_s := jsonb_set(new_s, '{v2,xp}', jsonb_build_object(
        'a', public.tdg_jnum(new_s, '{xpA}'), 'b', public.tdg_jnum(new_s, '{xpB}')));
    end if;
    entry := jsonb_build_object(
      'id', now_ms::bigint, 'kind', cur->>'kind', 'text', cur->>'text',
      'askerKey', cur->>'drawer', 'answererKey', p_actor,
      'rating', null, 'points', case when cur->>'kind' = 'dare' then 3 else 2 end,
      'answerText', left(coalesce(guard->>'answerText',''), 240),
      'createdAt', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'));
    new_s := jsonb_set(new_s, '{plays}', (
      select coalesce(jsonb_agg(e order by ord), '[]'::jsonb) from (
        select e, ord from (
          select entry as e, 0 as ord
          union all
          select e, row_number() over () from jsonb_array_elements(coalesce(old_s->'plays','[]'::jsonb)) e
        ) all_e order by ord limit 100
      ) capped(e, ord)));

  elsif p_type = 'cards.pass' then
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_jnum(guard, '{seq}') then
      return public.tdg_reject('stale_card', old_s, row_rec.version); end if;
    if (cur->>'forPlayer') <> p_actor then
      return public.tdg_reject('answerer_only', old_s, row_rec.version); end if;
    if coalesce(new_s->'current','null'::jsonb) <> 'null'::jsonb then
      return public.tdg_reject('bad_pass', old_s, row_rec.version); end if;
    -- The pass leaves no trace: everything else stays exactly as it was.
    new_s := jsonb_set(old_s, '{current}', 'null'::jsonb);

  elsif p_type in ('cards.swap','cards.dare_change') then
    idx := nullif(guard->>'index','')::integer;
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_jnum(guard, '{seq}') then
      return public.tdg_reject('stale_card', old_s, row_rec.version); end if;
    if (cur->>'forPlayer') <> p_actor then
      return public.tdg_reject('answerer_only', old_s, row_rec.version); end if;
    if p_type = 'cards.swap'
       and ((cur->>'kind') <> 'topic'
            or (public.tdg_jnum(cur, '{seq}')::integer % 4) <> 2
            or coalesce((cur->>'swapped')::boolean, false)) then
      return public.tdg_reject('swap_not_offered', old_s, row_rec.version); end if;
    if p_type = 'cards.dare_change' and (cur->>'kind') <> 'dare' then
      return public.tdg_reject('not_a_dare', old_s, row_rec.version); end if;
    if idx is null or idx not between 0 and 99
       or (new_s #>> '{current,kind}') <> 'dare'
       or public.tdg_jnum(new_s, '{current,seq}') <> public.tdg_jnum(cur, '{seq}')
       or (new_s #>> '{current,drawer}') <> (cur->>'drawer')
       or (new_s #>> '{current,forPlayer}') <> p_actor
       or not (coalesce(new_s->'usedDares','[]'::jsonb) @> to_jsonb(idx)) then
      return public.tdg_reject('bad_dare', old_s, row_rec.version); end if;
    if exists (select 1 from public.tdg_solo_seen
                where kind = 'dare' and card_index = idx) then
      return public.tdg_reject('solo_seen', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');
    if not (coalesce(new_s #> '{v2,dealing,tonightDares}','[]'::jsonb) @> to_jsonb(idx)) then
      new_s := jsonb_set(new_s, '{v2,dealing,tonightDares}',
        coalesce(new_s #> '{v2,dealing,tonightDares}','[]'::jsonb) || to_jsonb(idx));
    end if;

  elsif p_type = 'cards.replace_ai' then
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'kind') <> 'topic'
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_jnum(guard, '{seq}') then
      return public.tdg_reject('stale_card', old_s, row_rec.version); end if;
    if (cur->>'forPlayer') <> p_actor then
      return public.tdg_reject('answerer_only', old_s, row_rec.version); end if;
    if coalesce((guard->>'aiApproved')::boolean, false) is not true
       or not public.tdg_ai_guard(new_s #>> '{current,text}')
       or public.tdg_jnum(new_s, '{current,seq}') <> public.tdg_jnum(cur, '{seq}')
       or (new_s #>> '{current,drawer}') <> (cur->>'drawer')
       or (new_s #>> '{current,forPlayer}') <> p_actor then
      return public.tdg_reject('ai_not_approved', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'compat.start' then
    if coalesce(old_s->'compat','null'::jsonb) <> 'null'::jsonb
       and coalesce((old_s #>> '{compat,done}')::boolean, false) is not true then
      return public.tdg_reject('compat_open', old_s, row_rec.version); end if;
    if coalesce(new_s #>> '{compat,rid}','') = ''
       or (new_s #>> '{compat,rid}') = coalesce(old_s #>> '{compat,rid}','')
       or jsonb_typeof(new_s #> '{compat,qs}') <> 'array'
       or jsonb_array_length(new_s #> '{compat,qs}') <> 7
       or (select count(distinct e) from jsonb_array_elements_text(new_s #> '{compat,qs}') e) <> 7
       or exists (select 1 from jsonb_array_elements_text(new_s #> '{compat,qs}') e
                   where e !~ '^[0-9]+$' or e::integer not between 0 and 39)
       or coalesce((new_s #>> '{compat,done}')::boolean, false) then
      return public.tdg_reject('bad_compat', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'compat.answer' then
    if coalesce(old_s->'compat','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{compat,rid}') <> (guard->>'rid')
       or coalesce((old_s #>> '{compat,done}')::boolean, false) then
      return public.tdg_reject('stale_compat', old_s, row_rec.version); end if;
    if (new_s #>> '{compat,rid}') <> (guard->>'rid')
       or (new_s #> '{compat,qs}') is distinct from (old_s #> '{compat,qs}') then
      return public.tdg_reject('bad_compat', old_s, row_rec.version); end if;
    -- Only the actor's own answer slot may change.
    if p_actor = 'a' then
      if (new_s #> '{compat,ansB}') is distinct from (old_s #> '{compat,ansB}') then
        return public.tdg_reject('other_slot', old_s, row_rec.version); end if;
    else
      if (new_s #> '{compat,ansA}') is distinct from (old_s #> '{compat,ansA}') then
        return public.tdg_reject('other_slot', old_s, row_rec.version); end if;
    end if;
    if exists (select 1 from jsonb_array_elements(
                 coalesce(new_s #> '{compat,ansA}','[]'::jsonb)
                 || coalesce(new_s #> '{compat,ansB}','[]'::jsonb)) e
                where e <> 'null'::jsonb and e not in ('"a"'::jsonb, '"b"'::jsonb)) then
      return public.tdg_reject('bad_answer', old_s, row_rec.version); end if;
    nq := jsonb_array_length(old_s #> '{compat,qs}');
    complete :=
      (select bool_and(e <> 'null'::jsonb)
         from jsonb_array_elements(coalesce(new_s #> '{compat,ansA}','[]'::jsonb)) e)
      and (select bool_and(e <> 'null'::jsonb)
         from jsonb_array_elements(coalesce(new_s #> '{compat,ansB}','[]'::jsonb)) e)
      and jsonb_array_length(coalesce(new_s #> '{compat,ansA}','[]'::jsonb)) >= nq
      and jsonb_array_length(coalesce(new_s #> '{compat,ansB}','[]'::jsonb)) >= nq;
    if complete then
      select count(*) into matches
        from generate_series(0, nq - 1) i
       where (new_s #> array['compat','ansA',i::text])
           = (new_s #> array['compat','ansB',i::text]);
      new_s := jsonb_set(new_s, '{compat,done}', 'true'::jsonb);
      new_s := jsonb_set(new_s, '{compat,matches}', to_jsonb(matches));
      new_s := jsonb_set(new_s, '{scoreA}', old_s->'scoreA');
      new_s := jsonb_set(new_s, '{scoreB}', old_s->'scoreB');
      new_s := jsonb_set(new_s, '{xpA}', old_s->'xpA');
      new_s := jsonb_set(new_s, '{xpB}', old_s->'xpB');
      new_s := jsonb_set(new_s, '{awarded}', coalesce(old_s->'awarded','{}'::jsonb));
      new_s := jsonb_set(new_s, '{v2}', old_s->'v2');
      patch_daily_done := coalesce((patch #>> '{v2,night,challenge,done}')::boolean, false)
        and not coalesce((old_s #>> '{v2,night,challenge,done}')::boolean, false);
      -- Points come from finishing together, never from agreeing.
      new_s := public.tdg_award(new_s, 'compat:' || (guard->>'rid'),
                 'compat', p_actor, nq * 2, nq);
      if patch_daily_done then
        new_s := jsonb_set(new_s, '{v2,night,challenge,done}', 'true'::jsonb);
        new_s := jsonb_set(new_s, '{xpA}', to_jsonb(public.tdg_jnum(new_s, '{xpA}') + 15));
        new_s := jsonb_set(new_s, '{xpB}', to_jsonb(public.tdg_jnum(new_s, '{xpB}') + 15));
        new_s := jsonb_set(new_s, '{v2,xp}', jsonb_build_object(
          'a', public.tdg_jnum(new_s, '{xpA}'), 'b', public.tdg_jnum(new_s, '{xpB}')));
      end if;
      entry := jsonb_build_object(
        'id', now_ms::bigint, 'kind', 'compat', 'text', 'اختبار التوافق خلص سوا',
        'askerKey', 'b', 'answererKey', 'a', 'rating', null, 'points', nq * 2,
        'createdAt', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'));
      new_s := jsonb_set(new_s, '{plays}', (
        select coalesce(jsonb_agg(e order by ord), '[]'::jsonb) from (
          select e, ord from (
            select entry as e, 0 as ord
            union all
            select e, row_number() over () from jsonb_array_elements(coalesce(old_s->'plays','[]'::jsonb)) e
          ) all_e order by ord limit 100
        ) capped(e, ord)));
    else
      new_s := jsonb_set(new_s, '{compat,done}', 'false'::jsonb);
      new_s := jsonb_set(new_s, '{scoreA}', old_s->'scoreA');
      new_s := jsonb_set(new_s, '{scoreB}', old_s->'scoreB');
      new_s := jsonb_set(new_s, '{xpA}', old_s->'xpA');
      new_s := jsonb_set(new_s, '{xpB}', old_s->'xpB');
      new_s := jsonb_set(new_s, '{plays}', coalesce(old_s->'plays','[]'::jsonb));
      new_s := jsonb_set(new_s, '{awarded}', coalesce(old_s->'awarded','{}'::jsonb));
      new_s := jsonb_set(new_s, '{v2}', old_s->'v2');
    end if;

  elsif p_type = 'compat.close' then
    if coalesce(new_s->'compat','null'::jsonb) <> 'null'::jsonb then
      return public.tdg_reject('bad_close', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'invite.propose' then
    if (new_s #>> '{room,invitedBy}') <> p_actor
       or (new_s #>> '{room,status}') <> 'invited'
       or coalesce(char_length(new_s #>> '{room,gameId}'), 0) not between 1 and 40
       or public.tdg_jnum(new_s, '{room,startedAt}') < now_ms - 120000
       or public.tdg_jnum(new_s, '{room,startedAt}') > now_ms + 120000 then
      return public.tdg_reject('bad_invite', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'invite.accept' then
    if (old_s #>> '{room,status}') <> 'invited'
       or (old_s #>> '{room,gameId}') <> (guard->>'gameId')
       or (old_s #>> '{room,invitedBy}') <> (guard->>'invitedBy')
       or (old_s #>> '{room,invitedBy}') = p_actor
       or public.tdg_jnum(old_s, '{room,startedAt}') <> public.tdg_jnum(guard, '{startedAt}') then
      return public.tdg_reject('stale_invite', old_s, row_rec.version); end if;
    if (new_s #>> '{room,status}') <> 'playing'
       or (new_s #>> '{room,gameId}') <> (guard->>'gameId')
       or (new_s #>> '{room,invitedBy}') <> (guard->>'invitedBy')
       or public.tdg_jnum(new_s, '{room,startedAt}') <> public.tdg_jnum(old_s, '{room,startedAt}') then
      return public.tdg_reject('bad_accept', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type in ('invite.cancel','invite.close','invite.expire') then
    if coalesce(new_s->'room','null'::jsonb) <> 'null'::jsonb then
      return public.tdg_reject('bad_close', old_s, row_rec.version); end if;
    if p_type = 'invite.cancel'
       and ((old_s #>> '{room,status}') <> 'invited'
            or (old_s #>> '{room,invitedBy}') <> p_actor) then
      return public.tdg_reject('not_your_invite', old_s, row_rec.version); end if;
    if p_type = 'invite.expire'
       and ((old_s #>> '{room,status}') <> 'invited'
            or (old_s #>> '{room,gameId}') <> (guard->>'gameId')
            or public.tdg_jnum(old_s, '{room,startedAt}') <> public.tdg_jnum(guard, '{startedAt}')
            or now_ms - public.tdg_jnum(old_s, '{room,startedAt}') <= 15 * 60 * 1000) then
      return public.tdg_reject('not_expired', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'rose.send' then
    last_rose := case when p_actor = 'a'
                   then public.tdg_jnum(old_s, '{roses,lastA}')
                   else public.tdg_jnum(old_s, '{roses,lastB}') end;
    if coalesce(old_s #> '{roses,pending}','null'::jsonb) <> 'null'::jsonb then
      return public.tdg_reject('rose_pending', old_s, row_rec.version); end if;
    if (new_s #>> '{roses,pending,from}') <> p_actor
       or coalesce(char_length(btrim(new_s #>> '{roses,pending,text}')), 0) not between 1 and 140
       or now_ms - last_rose < 60 * 60 * 1000 - 60000 then
      return public.tdg_reject('rose_cooldown', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{roses,log}', coalesce(old_s #> '{roses,log}','[]'::jsonb));
    new_s := jsonb_set(new_s, '{roses,lastA}',
      case when p_actor = 'a' then to_jsonb(now_ms::bigint)
           else coalesce(old_s #> '{roses,lastA}','0'::jsonb) end);
    new_s := jsonb_set(new_s, '{roses,lastB}',
      case when p_actor = 'b' then to_jsonb(now_ms::bigint)
           else coalesce(old_s #> '{roses,lastB}','0'::jsonb) end);
    new_s := jsonb_set(new_s, '{roses,pending,at}', to_jsonb(now_ms::bigint));
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'rose.collect' then
    if coalesce(old_s #> '{roses,pending}','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{roses,pending,from}') = p_actor
       or (old_s #>> '{roses,pending,from}') <> (guard->>'from') then
      return public.tdg_reject('no_rose', old_s, row_rec.version); end if;
    entry := jsonb_build_object(
      'from', old_s #>> '{roses,pending,from}', 'to', p_actor,
      'text', old_s #>> '{roses,pending,text}',
      'at', public.tdg_jnum(old_s, '{roses,pending,at}'));
    new_s := jsonb_set(new_s, '{roses,pending}', 'null'::jsonb);
    new_s := jsonb_set(new_s, '{roses,log}', (
      select coalesce(jsonb_agg(e order by ord), '[]'::jsonb) from (
        select e, ord from (
          select entry as e, 0 as ord
          union all
          select e, row_number() over () from jsonb_array_elements(coalesce(old_s #> '{roses,log}','[]'::jsonb)) e
        ) all_e order by ord limit 20
      ) capped(e, ord)));
    new_s := jsonb_set(new_s, '{roses,lastA}', coalesce(old_s #> '{roses,lastA}','0'::jsonb));
    new_s := jsonb_set(new_s, '{roses,lastB}', coalesce(old_s #> '{roses,lastB}','0'::jsonb));
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');
    new_s := jsonb_set(new_s, '{v2,rosesLifetime}',
               to_jsonb(public.tdg_jnum(old_s, '{v2,rosesLifetime}') + 1));

  elsif p_type = 'memory.save' then
    entry := guard->'entry';
    if jsonb_typeof(entry) <> 'object'
       or (entry->>'owner') <> p_actor
       or coalesce(char_length(entry->>'cardId'), 0) not between 1 and 80
       or coalesce(char_length(entry->>'q'), 0) not between 1 and 500
       or coalesce(char_length(entry->>'line'), 0) > 240 then
      return public.tdg_reject('bad_memory', old_s, row_rec.version); end if;
    if exists (select 1 from jsonb_array_elements(coalesce(old_s->'memories','[]'::jsonb)) m
                where m->>'owner' = p_actor and m->>'cardId' = entry->>'cardId') then
      return public.tdg_reject('already_kept', old_s, row_rec.version); end if;
    mem_list := coalesce(old_s->'memories', '[]'::jsonb);
    if jsonb_array_length(mem_list) >= 50 then
      if coalesce(guard->>'replaceId','') = '' then
        return public.tdg_reject('needs_replace', old_s, row_rec.version); end if;
      if not exists (select 1 from jsonb_array_elements(mem_list) m
                      where m->>'id' = guard->>'replaceId' and m->>'owner' = p_actor) then
        return public.tdg_reject('replace_not_yours', old_s, row_rec.version); end if;
      select coalesce(jsonb_agg(m order by ord), '[]'::jsonb) into mem_list
        from (select m, row_number() over () as ord
                from jsonb_array_elements(mem_list) m
               where m->>'id' <> guard->>'replaceId') kept(m, ord);
    end if;
    new_s := jsonb_set(new_s, '{memories}', jsonb_build_array(entry) || mem_list);
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'memory.edit' then
    if not exists (select 1 from jsonb_array_elements(coalesce(old_s->'memories','[]'::jsonb)) m
                    where m->>'id' = guard->>'id' and m->>'owner' = p_actor) then
      return public.tdg_reject('not_yours', old_s, row_rec.version); end if;
    if coalesce(char_length(guard->>'line'), 0) > 240 then
      return public.tdg_reject('bad_memory', old_s, row_rec.version); end if;
    select coalesce(jsonb_agg(
             case when m->>'id' = guard->>'id'
                  then jsonb_set(m, '{line}', to_jsonb(coalesce(guard->>'line','')))
                  else m end order by ord), '[]'::jsonb)
      into mem_list
      from (select m, row_number() over () as ord
              from jsonb_array_elements(coalesce(old_s->'memories','[]'::jsonb)) m) all_m(m, ord);
    new_s := jsonb_set(new_s, '{memories}', mem_list);
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  elsif p_type = 'memory.remove' then
    if not exists (select 1 from jsonb_array_elements(coalesce(old_s->'memories','[]'::jsonb)) m
                    where m->>'id' = guard->>'id' and m->>'owner' = p_actor) then
      return public.tdg_reject('not_yours', old_s, row_rec.version); end if;
    select coalesce(jsonb_agg(m order by ord), '[]'::jsonb) into mem_list
      from (select m, row_number() over () as ord
              from jsonb_array_elements(coalesce(old_s->'memories','[]'::jsonb)) m
             where m->>'id' <> guard->>'id') kept(m, ord);
    new_s := jsonb_set(new_s, '{memories}', mem_list);
    new_s := jsonb_set(new_s, '{v2}', old_s->'v2');

  -- ==============================================================
  -- Round 1b families. Every branch validates the entitled actor
  -- and the exact round it acts on, builds the next sub-state here
  -- from the stored state plus the guard (the patched sub-state is
  -- never trusted), and either finishes through tdg_finish_award
  -- or strips meta back to the stored state. A rejected intent
  -- writes nothing.
  -- ==============================================================

  elsif p_type = 'mini.draw' then
    kind := guard->>'game';
    idx := nullif(guard->>'index','')::integer;
    if coalesce(old_s->'currentMini','null'::jsonb) <> 'null'::jsonb then
      return public.tdg_reject('mini_open', old_s, row_rec.version); end if;
    if kind not in ('who','would','complete','guess','letter','deep','ifwe')
       or (guard->>'drawer') <> p_actor
       or (guard->>'forPlayer') <> other_player
       or public.tdg_gnum(guard, 'seq') <> public.tdg_jnum(old_s, '{cardSeq}') + 1
       or not public.tdg_text_ok(guard->>'text', 400)
       or not public.tdg_pool_ok(patch #> array['usedMini', kind], idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_mini', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{currentMini}', jsonb_build_object(
      'game', kind, 'text', guard->>'text', 'idx', idx,
      'drawer', p_actor, 'forPlayer', other_player,
      'seq', public.tdg_jnum(old_s, '{cardSeq}') + 1,
      'votes', case when kind = 'who'
                    then jsonb_build_object('a', null, 'b', null) else 'null'::jsonb end,
      'done', false));
    new_s := jsonb_set(new_s, '{usedMini}',
      coalesce(old_s->'usedMini', '{}'::jsonb)
      || jsonb_build_object(kind, patch #> array['usedMini', kind]));
    new_s := jsonb_set(new_s, '{cardSeq}',
      to_jsonb(public.tdg_jnum(old_s, '{cardSeq}') + 1));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type in ('mini.resolve','mini.skip') then
    cur := old_s->'currentMini';
    kind := cur->>'game';
    idx := nullif(guard->>'nextIndex','')::integer;
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_gnum(guard, 'seq')
       or kind = 'who' or kind is null then
      return public.tdg_reject('stale_mini', old_s, row_rec.version); end if;
    if (cur->>'drawer') <> p_actor then
      return public.tdg_reject('drawer_only', old_s, row_rec.version); end if;
    if public.tdg_gnum(guard, 'nextSeq') <> public.tdg_jnum(old_s, '{cardSeq}') + 1
       or not public.tdg_text_ok(guard->>'nextText', 400)
       or not public.tdg_pool_ok(patch #> array['usedMini', kind], idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_mini_next', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{currentMini}', jsonb_build_object(
      'game', kind, 'text', guard->>'nextText', 'idx', idx,
      'drawer', cur->>'forPlayer', 'forPlayer', p_actor,
      'seq', public.tdg_jnum(old_s, '{cardSeq}') + 1,
      'votes', 'null'::jsonb, 'done', false));
    new_s := jsonb_set(new_s, '{usedMini}',
      coalesce(old_s->'usedMini', '{}'::jsonb)
      || jsonb_build_object(kind, patch #> array['usedMini', kind]));
    new_s := jsonb_set(new_s, '{cardSeq}',
      to_jsonb(public.tdg_jnum(old_s, '{cardSeq}') + 1));
    if p_type = 'mini.skip' then
      -- The skip is free and unrecorded, like the card pass.
      new_s := public.tdg_reset_meta(new_s, old_s);
    else
      pts := public.tdg_gnum(guard, 'points');
      if kind = 'guess' then
        if pts is null or pts not in (0, 3) or coalesce(guard->'rating','null'::jsonb) <> 'null'::jsonb then
          return public.tdg_reject('bad_points', old_s, row_rec.version); end if;
      else
        if pts is null or pts <> public.tdg_gnum(guard, 'rating')
           or pts not between 1 and 5 or pts <> trunc(pts) then
          return public.tdg_reject('bad_points', old_s, row_rec.version); end if;
      end if;
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'mini:' || (cur->>'seq'), kind, cur->>'forPlayer', pts, pts + 2,
        public.tdg_play_entry(kind, cur->>'text', p_actor, cur->>'forPlayer',
          case when kind = 'guess' then null else pts end, pts, now_ms));
    end if;

  elsif p_type = 'mini.who_vote' then
    cur := old_s->'currentMini';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'game') <> 'who'
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_gnum(guard, 'seq')
       or coalesce((cur->>'done')::boolean, false)
       or (guard->>'pick') not in ('a','b')
       or coalesce(cur #>> array['votes', p_actor], '') <> '' then
      return public.tdg_reject('stale_who', old_s, row_rec.version); end if;
    sub := jsonb_set(cur, '{votes}',
      (case when jsonb_typeof(cur->'votes') = 'object' then cur->'votes' else '{}'::jsonb end)
      || jsonb_build_object(p_actor, guard->>'pick'));
    if coalesce(sub #>> '{votes,a}', '') <> '' and coalesce(sub #>> '{votes,b}', '') <> '' then
      flag_b := (sub #>> '{votes,a}') = (sub #>> '{votes,b}');
      sub := jsonb_set(sub, '{done}', 'true'::jsonb);
      sub := jsonb_set(sub, '{agree}', to_jsonb(flag_b));
      new_s := jsonb_set(new_s, '{currentMini}', sub);
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'who:' || (cur->>'seq'), 'who', cur->>'drawer',
        case when flag_b then 2 else 0 end,
        case when flag_b then 6 else 2 end,
        public.tdg_play_entry('who',
          (cur->>'text') || case when flag_b
            then ' — اتفقتوا: أكتر واحد هو ' || public.tdg_name(old_s, sub #>> '{votes,a}')
            else ' — اختلفتوا في مين أكتر' end,
          public.tdg_other(cur->>'drawer'), cur->>'drawer', null,
          case when flag_b then 2 else 0 end, now_ms));
    else
      new_s := jsonb_set(new_s, '{currentMini}', sub);
      new_s := public.tdg_reset_meta(new_s, old_s);
    end if;

  elsif p_type = 'mini.who_next' then
    cur := old_s->'currentMini';
    idx := nullif(guard->>'nextIndex','')::integer;
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'game') <> 'who'
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_gnum(guard, 'seq')
       or not coalesce((cur->>'done')::boolean, false)
       or public.tdg_gnum(guard, 'nextSeq') <> public.tdg_jnum(old_s, '{cardSeq}') + 1
       or not public.tdg_text_ok(guard->>'nextText', 400)
       or not public.tdg_pool_ok(patch #> '{usedMini,who}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('stale_who', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{currentMini}', jsonb_build_object(
      'game', 'who', 'text', guard->>'nextText', 'idx', idx,
      'drawer', cur->>'forPlayer', 'forPlayer', cur->>'drawer',
      'seq', public.tdg_jnum(old_s, '{cardSeq}') + 1,
      'votes', jsonb_build_object('a', null, 'b', null), 'done', false));
    new_s := jsonb_set(new_s, '{usedMini}',
      coalesce(old_s->'usedMini', '{}'::jsonb)
      || jsonb_build_object('who', patch #> '{usedMini,who}'));
    new_s := jsonb_set(new_s, '{cardSeq}',
      to_jsonb(public.tdg_jnum(old_s, '{cardSeq}') + 1));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'mini.close' then
    cur := old_s->'currentMini';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or public.tdg_jnum(cur, '{seq}') <> public.tdg_gnum(guard, 'seq') then
      return public.tdg_reject('stale_mini', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{currentMini}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'tf.draw' then
    idx := nullif(guard->>'index','')::integer;
    if (coalesce(old_s->'tf','null'::jsonb) <> 'null'::jsonb
        and not coalesce((old_s #>> '{tf,done}')::boolean, false))
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'drawer') <> p_actor
       or not public.tdg_text_ok(guard->>'text', 400)
       or not public.tdg_pool_ok(patch #> '{usedPools,tf}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_tf', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{tf}', jsonb_build_object(
      'rid', guard->>'rid', 'text', guard->>'text',
      'drawer', p_actor, 'forPlayer', other_player,
      'guess', null, 'truth', null));
    new_s := jsonb_set(new_s, '{usedPools}',
      coalesce(old_s->'usedPools', '{}'::jsonb)
      || jsonb_build_object('tf', patch #> '{usedPools,tf}'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'tf.guess' then
    cur := old_s->'tf';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce(cur->>'guess','') <> ''
       or (guard->>'value') not in ('t','f') then
      return public.tdg_reject('stale_tf', old_s, row_rec.version); end if;
    if (cur->>'forPlayer') <> p_actor then
      return public.tdg_reject('guesser_only', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{tf}', jsonb_set(cur, '{guess}', to_jsonb(guard->>'value')));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'tf.truth' then
    cur := old_s->'tf';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce(cur->>'guess','') = ''
       or coalesce((cur->>'done')::boolean, false)
       or (guard->>'truth') not in ('t','f') then
      return public.tdg_reject('stale_tf', old_s, row_rec.version); end if;
    if (cur->>'drawer') <> p_actor then
      return public.tdg_reject('owner_only', old_s, row_rec.version); end if;
    pts := case when (cur->>'guess') = (guard->>'truth') then 3 else 0 end;
    sub := jsonb_set(cur, '{truth}', to_jsonb(guard->>'truth'));
    sub := jsonb_set(sub, '{done}', 'true'::jsonb);
    sub := jsonb_set(sub, '{pts}', to_jsonb(pts));
    new_s := jsonb_set(new_s, '{tf}', sub);
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'tf:' || (cur->>'rid'), 'tf', cur->>'forPlayer', pts, pts + 2,
      public.tdg_play_entry('tf',
        (cur->>'text') || ' — الحقيقة: ' || case when (guard->>'truth') = 't' then 'صح' else 'غلط' end,
        p_actor, cur->>'forPlayer', null, pts, now_ms));

  elsif p_type = 'tf.close' then
    if coalesce(old_s->'tf','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{tf,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_tf', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{tf}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'rank.start' then
    idx := nullif(guard->>'index','')::integer;
    if (coalesce(old_s->'rank','null'::jsonb) <> 'null'::jsonb
        and coalesce(old_s #> '{rank,result}', 'null'::jsonb) = 'null'::jsonb)
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'owner') <> p_actor
       or not public.tdg_text_ok(guard->>'title', 200)
       or jsonb_typeof(guard->'items') <> 'array'
       or jsonb_array_length(guard->'items') <> 4
       or exists (select 1 from jsonb_array_elements_text(guard->'items') e
                   where not public.tdg_text_ok(e, 80))
       or not public.tdg_pool_ok(patch #> '{usedPools,rank}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_rank', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{rank}', jsonb_build_object(
      'rid', guard->>'rid', 'title', guard->>'title', 'items', guard->'items',
      'owner', p_actor, 'guesser', other_player,
      'ownerOrder', null, 'guessOrder', null));
    new_s := jsonb_set(new_s, '{usedPools}',
      coalesce(old_s->'usedPools', '{}'::jsonb)
      || jsonb_build_object('rank', patch #> '{usedPools,rank}'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'rank.owner' then
    cur := old_s->'rank';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce(cur->'ownerOrder','null'::jsonb) <> 'null'::jsonb
       or not public.tdg_perm4(guard->'order') then
      return public.tdg_reject('stale_rank', old_s, row_rec.version); end if;
    if (cur->>'owner') <> p_actor then
      return public.tdg_reject('owner_only', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{rank}', jsonb_set(cur, '{ownerOrder}', guard->'order'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'rank.guess' then
    cur := old_s->'rank';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce(cur->'ownerOrder','null'::jsonb) = 'null'::jsonb
       or coalesce(cur->'result','null'::jsonb) <> 'null'::jsonb
       or not public.tdg_perm4(guard->'order') then
      return public.tdg_reject('stale_rank', old_s, row_rec.version); end if;
    if (cur->>'guesser') <> p_actor then
      return public.tdg_reject('guesser_only', old_s, row_rec.version); end if;
    select count(*) into exact_n from generate_series(0, 3) i
     where (guard #> array['order', i::text]) = (cur #> array['ownerOrder', i::text]);
    pts := exact_n * 2;
    sub := jsonb_set(cur, '{result}', to_jsonb(exact_n));
    sub := jsonb_set(sub, '{guessOrder}', guard->'order');
    new_s := jsonb_set(new_s, '{rank}', sub);
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'rank:' || (cur->>'rid'), 'rank', cur->>'guesser', pts, pts + 2,
      public.tdg_play_entry('rank',
        (cur->>'title') || ' — ' || public.tdg_ar_num(exact_n) || ' من ٤ في مكانهم الصح',
        cur->>'owner', cur->>'guesser', null, pts, now_ms));

  elsif p_type = 'rank.close' then
    if coalesce(old_s->'rank','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{rank,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_rank', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{rank}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'story.start' then
    idx := nullif(guard->>'index','')::integer;
    if (coalesce(old_s->'story','null'::jsonb) <> 'null'::jsonb
        and not coalesce((old_s #>> '{story,done}')::boolean, false))
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'next') <> p_actor
       or not public.tdg_text_ok(guard->>'starter', 400)
       or not public.tdg_pool_ok(patch #> '{usedPools,story}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_story', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{story}', jsonb_build_object(
      'rid', guard->>'rid', 'starter', guard->>'starter',
      'lines', '[]'::jsonb, 'next', p_actor));
    new_s := jsonb_set(new_s, '{usedPools}',
      coalesce(old_s->'usedPools', '{}'::jsonb)
      || jsonb_build_object('story', patch #> '{usedPools,story}'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'story.line' then
    cur := old_s->'story';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce((cur->>'done')::boolean, false)
       or jsonb_typeof(cur->'lines') <> 'array'
       or jsonb_array_length(cur->'lines') <> coalesce(public.tdg_gnum(guard, 'n'), -1)
       or jsonb_array_length(cur->'lines') >= 80
       or not public.tdg_text_ok(guard->>'text', 220) then
      return public.tdg_reject('stale_story', old_s, row_rec.version); end if;
    if (cur->>'next') <> p_actor then
      return public.tdg_reject('author_only', old_s, row_rec.version); end if;
    sub := jsonb_set(cur, '{lines}',
      (cur->'lines') || jsonb_build_object('by', p_actor, 'text', left(guard->>'text', 220)));
    sub := jsonb_set(sub, '{next}', to_jsonb(other_player));
    new_s := jsonb_set(new_s, '{story}', sub);
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'story:' || (cur->>'rid') || ':' || (guard->>'n'), 'story', p_actor,
      1, 1, null);

  elsif p_type = 'story.end' then
    cur := old_s->'story';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce((cur->>'done')::boolean, false) then
      return public.tdg_reject('stale_story', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{story}', jsonb_set(cur, '{done}', 'true'::jsonb));
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'story-end:' || (cur->>'rid'), 'story', p_actor, 0, 2,
      public.tdg_play_entry('story', cur->>'starter', other_player, p_actor,
        null, 0, now_ms));

  elsif p_type = 'story.close' then
    if coalesce(old_s->'story','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{story,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_story', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{story}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'xo.start' then
    if (coalesce(old_s->'xo','null'::jsonb) <> 'null'::jsonb
        and coalesce(old_s #>> '{xo,winner}','') = ''
        and not coalesce((old_s #>> '{xo,draw}')::boolean, false))
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'xPlayer') <> (case
             when coalesce(old_s->'xo','null'::jsonb) = 'null'::jsonb then 'a'
             else public.tdg_other(old_s #>> '{xo,xPlayer}') end) then
      return public.tdg_reject('bad_xo', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{xo}', jsonb_build_object(
      'rid', guard->>'rid',
      'board', '[null,null,null,null,null,null,null,null,null]'::jsonb,
      'turn', guard->>'xPlayer', 'xPlayer', guard->>'xPlayer',
      'winner', null, 'line', null, 'draw', false));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'xo.move' then
    cur := old_s->'xo';
    cell_n := coalesce(public.tdg_gnum(guard, 'cell'), -1)::integer;
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce(cur->>'winner','') <> ''
       or coalesce((cur->>'draw')::boolean, false)
       or cell_n not between 0 and 8
       or jsonb_typeof(cur->'board') <> 'array'
       or (cur #> array['board', cell_n::text]) <> 'null'::jsonb
       or (select count(*) from jsonb_array_elements(cur->'board') e
            where e <> 'null'::jsonb) <> coalesce(public.tdg_gnum(guard, 'moves'), -1) then
      return public.tdg_reject('stale_xo', old_s, row_rec.version); end if;
    if (cur->>'turn') <> p_actor then
      return public.tdg_reject('not_your_turn', old_s, row_rec.version); end if;
    board := jsonb_set(cur->'board', array[cell_n::text],
      to_jsonb(case when p_actor = (cur->>'xPlayer') then 'X' else 'O' end));
    sub := jsonb_set(cur, '{board}', board);
    xo_res := public.tdg_xo_result(board);
    if xo_res <> 'null'::jsonb then
      winner_p := case when (xo_res->>'mark') = 'X' then cur->>'xPlayer'
                       else public.tdg_other(cur->>'xPlayer') end;
      sub := jsonb_set(sub, '{winner}', to_jsonb(winner_p));
      sub := jsonb_set(sub, '{line}', xo_res->'line');
      new_s := jsonb_set(new_s, '{xo}', sub);
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'xo:' || (cur->>'rid'), 'xo', winner_p, 5, 7,
        public.tdg_play_entry('xo',
          public.tdg_name(old_s, winner_p) || ' كسب جولة إكس أو',
          public.tdg_other(winner_p), winner_p, null, 5, now_ms));
    elsif not exists (select 1 from jsonb_array_elements(board) e where e = 'null'::jsonb) then
      sub := jsonb_set(sub, '{draw}', 'true'::jsonb);
      new_s := jsonb_set(new_s, '{xo}', sub);
      new_s := public.tdg_reset_meta(new_s, old_s);
    else
      sub := jsonb_set(sub, '{turn}', to_jsonb(other_player));
      new_s := jsonb_set(new_s, '{xo}', sub);
      new_s := public.tdg_reset_meta(new_s, old_s);
    end if;

  elsif p_type = 'xo.close' then
    if coalesce(old_s->'xo','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{xo,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_xo', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{xo}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'rps.start' then
    if coalesce(old_s->'rps','null'::jsonb) <> 'null'::jsonb
       or not public.tdg_rid_ok(guard->>'rid') then
      return public.tdg_reject('bad_rps', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{rps}', jsonb_build_object(
      'rid', guard->>'rid', 'pickA', null, 'pickB', null,
      'round', 1, 'last', null, 'winsA', 0, 'winsB', 0));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'rps.pick' then
    cur := old_s->'rps';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or public.tdg_jnum(cur, '{round}') <> public.tdg_gnum(guard, 'round')
       or (guard->>'pick') not in ('rock','paper','scissors')
       or coalesce(cur->>(case when p_actor = 'a' then 'pickA' else 'pickB' end), '') <> '' then
      return public.tdg_reject('stale_rps', old_s, row_rec.version); end if;
    sub := jsonb_set(cur,
      array[case when p_actor = 'a' then 'pickA' else 'pickB' end],
      to_jsonb(guard->>'pick'));
    if coalesce(sub->>'pickA','') <> '' and coalesce(sub->>'pickB','') <> '' then
      winner_p := public.tdg_rps_winner(sub->>'pickA', sub->>'pickB');
      sub := jsonb_set(sub, '{last}', jsonb_build_object(
        'a', sub->>'pickA', 'b', sub->>'pickB',
        'winner', winner_p, 'round', public.tdg_jnum(cur, '{round}')));
      if winner_p = 'a' then
        sub := jsonb_set(sub, '{winsA}', to_jsonb(public.tdg_jnum(cur, '{winsA}') + 1));
      elsif winner_p = 'b' then
        sub := jsonb_set(sub, '{winsB}', to_jsonb(public.tdg_jnum(cur, '{winsB}') + 1));
      end if;
      sub := jsonb_set(sub, '{pickA}', 'null'::jsonb);
      sub := jsonb_set(sub, '{pickB}', 'null'::jsonb);
      sub := jsonb_set(sub, '{round}', to_jsonb(public.tdg_jnum(cur, '{round}') + 1));
      new_s := jsonb_set(new_s, '{rps}', sub);
      if winner_p is not null then
        new_s := public.tdg_finish_award(new_s, old_s, patch,
          'rps:' || (cur->>'rid') || ':' || (cur->>'round'), 'rps', winner_p, 2, 4,
          public.tdg_play_entry('rps',
            'جولة ' || public.tdg_ar_num(public.tdg_jnum(cur, '{round}'))
              || ': ' || public.tdg_name(old_s, winner_p) || ' كسب',
            public.tdg_other(winner_p), winner_p, null, 2, now_ms));
      else
        new_s := public.tdg_reset_meta(new_s, old_s);
      end if;
    else
      new_s := jsonb_set(new_s, '{rps}', sub);
      new_s := public.tdg_reset_meta(new_s, old_s);
    end if;

  elsif p_type = 'rps.close' then
    if coalesce(old_s->'rps','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{rps,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_rps', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{rps}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'wheel.spin' then
    -- The result is generated here, under the spin id: both phones
    -- animate the same segment and a retry of this intent returns
    -- the same slice instead of spinning again.
    if (coalesce(old_s->'wheelSpin','null'::jsonb) <> 'null'::jsonb
        and now_ms - public.tdg_jnum(old_s, '{wheelSpin,at}') < 7000)
       or (guard->>'by') <> p_actor
       or public.tdg_gnum(guard, 'spinId') <> public.tdg_jnum(old_s, '{cardSeq}') + 1 then
      return public.tdg_reject('wheel_locked', old_s, row_rec.version); end if;
    seg_n := floor(random() * 8)::integer;
    new_s := jsonb_set(new_s, '{wheelSpin}', jsonb_build_object(
      'by', p_actor, 'at', now_ms::bigint,
      'spinId', public.tdg_jnum(old_s, '{cardSeq}') + 1, 'seg', seg_n));
    new_s := jsonb_set(new_s, '{cardSeq}',
      to_jsonb(public.tdg_jnum(old_s, '{cardSeq}') + 1));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'wheel.result' then
    cur := old_s->'wheelSpin';
    seg_n := coalesce(public.tdg_gnum(guard, 'seg'), -1)::integer;
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or public.tdg_jnum(cur, '{spinId}') <> public.tdg_gnum(guard, 'spinId')
       or (cur->>'by') <> p_actor
       or seg_n not between 0 and 7
       or (coalesce(cur->'seg','null'::jsonb) <> 'null'::jsonb
           and public.tdg_jnum(cur, '{seg}') <> seg_n) then
      return public.tdg_reject('stale_spin', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{wheelSpin}', 'null'::jsonb);
    pts := public.tdg_wheel_pts(seg_n);
    if pts > 0 then
      new_s := jsonb_set(new_s, '{wheelLast}', jsonb_build_object(
        'text', public.tdg_name(old_s, p_actor) || ' كسب ' || pts || ' نقط من العجلة',
        'kind', 'points', 'by', p_actor,
        'rot', coalesce(public.tdg_gnum(guard, 'rot'), 0)));
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'wheel:' || (guard->>'spinId'), 'wheel', p_actor, pts, pts + 2,
        public.tdg_play_entry('wheel', 'عجلة الحظ: +' || pts || ' نقط',
          other_player, p_actor, null, pts, now_ms));
    elsif seg_n in (1, 3) then
      -- سؤال / حكم segment: deals a card exactly as the client did,
      -- dare index bound 0..99 like every other dare deal.
      kind := case when seg_n = 1 then 'topic' else 'dare' end;
      idx := nullif(guard->>'index','')::integer;
      if not public.tdg_text_ok(guard->>'text', 400)
         or not public.tdg_pool_ok(
              patch #> array[case when kind = 'topic' then 'usedTopics' else 'usedDares' end],
              idx, case when kind = 'topic' then 340 else 100 end) then
        return public.tdg_reject('bad_wheel_deal', old_s, row_rec.version); end if;
      new_s := jsonb_set(new_s, '{current}', jsonb_build_object(
        'kind', kind, 'text', guard->>'text', 'idx', idx,
        'drawer', p_actor, 'forPlayer', other_player,
        'seq', public.tdg_jnum(old_s, '{cardSeq}') + 1));
      if kind = 'topic' then
        new_s := jsonb_set(new_s, '{usedTopics}', patch->'usedTopics');
      else
        new_s := jsonb_set(new_s, '{usedDares}', patch->'usedDares');
      end if;
      new_s := jsonb_set(new_s, '{cardSeq}',
        to_jsonb(public.tdg_jnum(old_s, '{cardSeq}') + 1));
      new_s := jsonb_set(new_s, '{wheelLast}', jsonb_build_object(
        'text', 'طلع ' || case when kind = 'topic' then 'سؤال' else 'حكم' end || '!',
        'kind', kind, 'by', p_actor,
        'rot', coalesce(public.tdg_gnum(guard, 'rot'), 0)));
      new_s := public.tdg_reset_meta(new_s, old_s);
    elsif seg_n = 5 then
      new_s := jsonb_set(new_s, '{wheelLast}', jsonb_build_object(
        'text', public.tdg_name(old_s, p_actor) || ': رسالة حلوة قصيرة للتاني في الشات. دلوقتي!',
        'kind', 'letter', 'by', p_actor,
        'rot', coalesce(public.tdg_gnum(guard, 'rot'), 0)));
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'wheel:' || (guard->>'spinId'), 'wheel', p_actor, 0, 2,
        public.tdg_play_entry('wheel', 'عجلة الحظ: رسالة حلوة',
          other_player, p_actor, null, 0, now_ms));
    else
      idx := nullif(guard->>'index','')::integer;
      if not public.tdg_text_ok(guard->>'text', 400)
         or not public.tdg_pool_ok(patch #> '{usedMini,deep}', idx,
                                   coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
        return public.tdg_reject('bad_wheel_deal', old_s, row_rec.version); end if;
      new_s := jsonb_set(new_s, '{currentMini}', jsonb_build_object(
        'game', 'deep', 'text', guard->>'text', 'idx', idx,
        'drawer', p_actor, 'forPlayer', other_player,
        'seq', public.tdg_jnum(old_s, '{cardSeq}') + 1,
        'votes', 'null'::jsonb, 'done', false));
      new_s := jsonb_set(new_s, '{usedMini}',
        coalesce(old_s->'usedMini', '{}'::jsonb)
        || jsonb_build_object('deep', patch #> '{usedMini,deep}'));
      new_s := jsonb_set(new_s, '{cardSeq}',
        to_jsonb(public.tdg_jnum(old_s, '{cardSeq}') + 1));
      new_s := jsonb_set(new_s, '{wheelLast}', jsonb_build_object(
        'text', 'طلع سؤال عميق! افتحوه من الزراير',
        'kind', 'deep', 'by', p_actor,
        'rot', coalesce(public.tdg_gnum(guard, 'rot'), 0)));
      new_s := public.tdg_reset_meta(new_s, old_s);
    end if;

  elsif p_type = 'mem.start' then
    if not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'rid') = coalesce(old_s #>> '{memory,rid}', '')
       or (guard->>'turn') <> p_actor
       or jsonb_typeof(guard->'cards') <> 'array'
       or jsonb_array_length(guard->'cards') <> 16
       or (select count(distinct e) from jsonb_array_elements_text(guard->'cards') e) <> 8
       or exists (select 1 from (
             select e, count(*) as c from jsonb_array_elements_text(guard->'cards') e
              group by e) grouped where c <> 2)
       or exists (select 1 from jsonb_array_elements_text(guard->'cards') e
                   where not public.tdg_text_ok(e, 4)) then
      return public.tdg_reject('bad_memory_board', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{memory}', jsonb_build_object(
      'rid', guard->>'rid',
      'cards', (select jsonb_agg(jsonb_build_object('s', e, 'm', false) order by ord)
                  from (select e, row_number() over () as ord
                          from jsonb_array_elements_text(guard->'cards') e) cards(e, ord)),
      'open', '[]'::jsonb, 'turn', p_actor, 'pairs', 0, 'resolveAt', null));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'mem.flip' then
    cur := old_s->'memory';
    cell_n := coalesce(public.tdg_gnum(guard, 'cell'), -1)::integer;
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or cell_n not between 0 and 15
       or jsonb_typeof(cur->'cards') <> 'array'
       or coalesce((cur #>> array['cards', cell_n::text, 'm'])::boolean, false)
       or jsonb_typeof(cur->'open') <> 'array'
       or (cur->'open') @> to_jsonb(cell_n)
       or jsonb_array_length(cur->'open') <> coalesce(public.tdg_gnum(guard, 'open'), -1)
       or jsonb_array_length(cur->'open') >= 2
       or coalesce(cur->'resolveAt','null'::jsonb) <> 'null'::jsonb then
      return public.tdg_reject('stale_memory', old_s, row_rec.version); end if;
    if (cur->>'turn') <> p_actor then
      return public.tdg_reject('not_your_turn', old_s, row_rec.version); end if;
    sub := jsonb_set(cur, '{open}', (cur->'open') || to_jsonb(cell_n));
    if jsonb_array_length(sub->'open') = 2 then
      sub := jsonb_set(sub, '{resolveAt}', to_jsonb((now_ms + 1400)::bigint));
    end if;
    new_s := jsonb_set(new_s, '{memory}', sub);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'mem.resolve' then
    cur := old_s->'memory';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or jsonb_typeof(cur->'open') <> 'array'
       or jsonb_array_length(cur->'open') <> 2
       or public.tdg_jnum(cur, '{open,0}') <> public.tdg_gnum(guard, 'a')
       or public.tdg_jnum(cur, '{open,1}') <> public.tdg_gnum(guard, 'b')
       or coalesce(cur->'resolveAt','null'::jsonb) = 'null'::jsonb
       or now_ms < public.tdg_jnum(cur, '{resolveAt}') - 2000 then
      return public.tdg_reject('stale_memory', old_s, row_rec.version); end if;
    cell_n := public.tdg_jnum(cur, '{open,0}')::integer;
    exact_n := public.tdg_jnum(cur, '{open,1}')::integer;
    sub := jsonb_set(cur, '{open}', '[]'::jsonb);
    sub := jsonb_set(sub, '{resolveAt}', 'null'::jsonb);
    if (cur #>> array['cards', cell_n::text, 's'])
       = (cur #>> array['cards', exact_n::text, 's']) then
      sub := jsonb_set(sub, array['cards', cell_n::text, 'm'], 'true'::jsonb);
      sub := jsonb_set(sub, array['cards', exact_n::text, 'm'], 'true'::jsonb);
      sub := jsonb_set(sub, '{pairs}', to_jsonb(public.tdg_jnum(cur, '{pairs}') + 1));
      new_s := jsonb_set(new_s, '{memory}', sub);
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'memory:' || (cur->>'rid') || ':' || (public.tdg_jnum(cur, '{pairs}') + 1)::bigint,
        'memory', cur->>'turn', 2, 4,
        public.tdg_play_entry('memory',
          'زوج متطابق ' || (cur #>> array['cards', cell_n::text, 's']),
          public.tdg_other(cur->>'turn'), cur->>'turn', null, 2, now_ms));
    else
      sub := jsonb_set(sub, '{turn}', to_jsonb(public.tdg_other(cur->>'turn')));
      new_s := jsonb_set(new_s, '{memory}', sub);
      new_s := public.tdg_reset_meta(new_s, old_s);
    end if;

  elsif p_type = 'mem.close' then
    if coalesce(old_s->'memory','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{memory,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_memory', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{memory}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'word.start' then
    idx := nullif(guard->>'index','')::integer;
    if (coalesce(old_s->'wordg','null'::jsonb) <> 'null'::jsonb
        and not coalesce((old_s #>> '{wordg,done}')::boolean, false))
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'owner') <> p_actor
       or not public.tdg_text_ok(guard->>'word', 30)
       or not public.tdg_pool_ok(patch #> '{usedPools,word}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_word', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{wordg}', jsonb_build_object(
      'rid', guard->>'rid', 'word', guard->>'word',
      'owner', p_actor, 'guesser', other_player,
      'guessed', '[]'::jsonb, 'wrong', 0, 'done', false, 'won', false));
    new_s := jsonb_set(new_s, '{usedPools}',
      coalesce(old_s->'usedPools', '{}'::jsonb)
      || jsonb_build_object('word', patch #> '{usedPools,word}'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'word.guess' then
    cur := old_s->'wordg';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce((cur->>'done')::boolean, false)
       or char_length(coalesce(guard->>'letter','')) <> 1
       or jsonb_typeof(cur->'guessed') <> 'array'
       or (cur->'guessed') @> to_jsonb(guard->>'letter') then
      return public.tdg_reject('stale_word', old_s, row_rec.version); end if;
    if (cur->>'guesser') <> p_actor then
      return public.tdg_reject('guesser_only', old_s, row_rec.version); end if;
    sub := jsonb_set(cur, '{guessed}', (cur->'guessed') || to_jsonb(guard->>'letter'));
    select count(*) into exact_n
      from jsonb_array_elements_text(sub->'guessed') e
     where position(e in (cur->>'word')) = 0;
    sub := jsonb_set(sub, '{wrong}', to_jsonb(exact_n));
    flag_b := not exists (
      select 1 from generate_series(1, char_length(cur->>'word')) i
       where not ((sub->'guessed') @> to_jsonb(substring(cur->>'word' from i for 1))));
    if flag_b then
      sub := jsonb_set(sub, '{done}', 'true'::jsonb);
      sub := jsonb_set(sub, '{won}', 'true'::jsonb);
      new_s := jsonb_set(new_s, '{wordg}', sub);
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'wordg:' || (cur->>'rid'), 'wordg', cur->>'guesser', 5, 7,
        public.tdg_play_entry('wordg', 'كلمة السر كانت: ' || (cur->>'word'),
          cur->>'owner', cur->>'guesser', null, 5, now_ms));
    elsif exact_n >= 6 then
      sub := jsonb_set(sub, '{done}', 'true'::jsonb);
      sub := jsonb_set(sub, '{won}', 'false'::jsonb);
      new_s := jsonb_set(new_s, '{wordg}', sub);
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'wordg:lose:' || (cur->>'rid'), 'wordg', cur->>'guesser', 0, 2,
        public.tdg_play_entry('wordg',
          'كلمة السر كانت: ' || (cur->>'word') || ' — ما اتخمّنتش',
          cur->>'owner', cur->>'guesser', null, 0, now_ms));
    else
      new_s := jsonb_set(new_s, '{wordg}', sub);
      new_s := public.tdg_reset_meta(new_s, old_s);
    end if;

  elsif p_type = 'word.close' then
    if coalesce(old_s->'wordg','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{wordg,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_word', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{wordg}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'treasure.start' then
    idx := nullif(guard->>'index','')::integer;
    if (coalesce(old_s->'treasure','null'::jsonb) <> 'null'::jsonb
        and coalesce(old_s #>> '{treasure,doneBy}','') = ''
        and not coalesce((old_s #>> '{treasure,expired}')::boolean, false))
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'by') <> p_actor
       or not public.tdg_text_ok(guard->>'text', 200)
       or coalesce(public.tdg_gnum(guard, 'dur'), 0) not between 30 and 600
       or not public.tdg_pool_ok(patch #> '{usedPools,treasure}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_treasure', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{treasure}', jsonb_build_object(
      'rid', guard->>'rid', 'text', guard->>'text', 'by', p_actor,
      'doneBy', null,
      'endsAt', (now_ms + public.tdg_gnum(guard, 'dur') * 1000)::bigint,
      'dur', public.tdg_gnum(guard, 'dur'), 'expired', false));
    new_s := jsonb_set(new_s, '{usedPools}',
      coalesce(old_s->'usedPools', '{}'::jsonb)
      || jsonb_build_object('treasure', patch #> '{usedPools,treasure}'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'treasure.claim' then
    cur := old_s->'treasure';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce(cur->>'doneBy','') <> ''
       or coalesce((cur->>'expired')::boolean, false)
       or now_ms > public.tdg_jnum(cur, '{endsAt}') + 1000 then
      return public.tdg_reject('stale_treasure', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{treasure}',
      jsonb_set(cur, '{doneBy}', to_jsonb(p_actor)));
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'treasure:' || (cur->>'rid'), 'treasure', p_actor, 3, 5,
      public.tdg_play_entry('treasure', cur->>'text', other_player, p_actor,
        null, 3, now_ms));

  elsif p_type = 'treasure.timeout' then
    cur := old_s->'treasure';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce(cur->>'doneBy','') <> ''
       or coalesce((cur->>'expired')::boolean, false)
       or now_ms < public.tdg_jnum(cur, '{endsAt}') - 2000 then
      return public.tdg_reject('stale_treasure', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{treasure}',
      jsonb_set(cur, '{expired}', 'true'::jsonb));
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'treasure:to:' || (cur->>'rid'), 'treasure', cur->>'by', 0, 2,
      public.tdg_play_entry('treasure', 'خلص الوقت — ' || (cur->>'text'),
        public.tdg_other(cur->>'by'), cur->>'by', null, 0, now_ms));

  elsif p_type = 'treasure.close' then
    if coalesce(old_s->'treasure','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{treasure,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_treasure', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{treasure}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'song.start' then
    idx := nullif(guard->>'index','')::integer;
    if not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'rid') = coalesce(old_s #>> '{song,rid}', '')
       or not public.tdg_text_ok(guard->>'word', 40)
       or not public.tdg_pool_ok(patch #> '{usedPools,song}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_song', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{song}', jsonb_build_object(
      'rid', guard->>'rid', 'word', guard->>'word',
      'doneA', false, 'doneB', false));
    new_s := jsonb_set(new_s, '{usedPools}',
      coalesce(old_s->'usedPools', '{}'::jsonb)
      || jsonb_build_object('song', patch #> '{usedPools,song}'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'song.done' then
    cur := old_s->'song';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce((cur->>(case when p_actor = 'a' then 'doneA' else 'doneB' end))::boolean, false) then
      return public.tdg_reject('stale_song', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{song}', jsonb_set(cur,
      array[case when p_actor = 'a' then 'doneA' else 'doneB' end], 'true'::jsonb));
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'song:' || (cur->>'rid') || ':' || p_actor, 'song', p_actor, 2, 4,
      public.tdg_play_entry('song', 'أغنية فيها كلمة «' || (cur->>'word') || '»',
        other_player, p_actor, null, 2, now_ms));

  elsif p_type = 'song.close' then
    if coalesce(old_s->'song','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{song,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_song', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{song}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'rapid.start' then
    idx := nullif(guard->>'index','')::integer;
    if (coalesce(old_s->'rapid','null'::jsonb) <> 'null'::jsonb
        and not coalesce((old_s #>> '{rapid,done}')::boolean, false))
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'drawer') <> p_actor
       or not public.tdg_text_ok(guard->>'q', 200)
       or coalesce(public.tdg_gnum(guard, 'dur'), 0) not between 30 and 600
       or coalesce(public.tdg_gnum(guard, 'target'), 0) <> 12
       or not public.tdg_pool_ok(patch #> '{usedPools,rapid}', idx,
                                 coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
      return public.tdg_reject('bad_rapid', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{rapid}', jsonb_build_object(
      'rid', guard->>'rid', 'drawer', p_actor, 'answerer', other_player,
      'idx', 0, 'q', guard->>'q', 'count', 0, 'target', 12,
      'endsAt', (now_ms + public.tdg_gnum(guard, 'dur') * 1000)::bigint,
      'dur', public.tdg_gnum(guard, 'dur'), 'done', false));
    new_s := jsonb_set(new_s, '{usedPools}',
      coalesce(old_s->'usedPools', '{}'::jsonb)
      || jsonb_build_object('rapid', patch #> '{usedPools,rapid}'));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'rapid.correct' then
    cur := old_s->'rapid';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce((cur->>'done')::boolean, false)
       or public.tdg_jnum(cur, '{count}') <> public.tdg_gnum(guard, 'count')
       or now_ms > public.tdg_jnum(cur, '{endsAt}') + 1000 then
      return public.tdg_reject('stale_rapid', old_s, row_rec.version); end if;
    if (cur->>'drawer') <> p_actor then
      return public.tdg_reject('asker_only', old_s, row_rec.version); end if;
    pts := public.tdg_jnum(cur, '{count}') + 1;
    sub := jsonb_set(cur, '{count}', to_jsonb(pts));
    if pts >= coalesce(public.tdg_jnum(cur, '{target}', 12), 12) then
      sub := jsonb_set(sub, '{done}', 'true'::jsonb);
      new_s := jsonb_set(new_s, '{rapid}', sub);
      new_s := public.tdg_finish_award(new_s, old_s, patch,
        'rapid:' || (cur->>'rid'), 'rapid', cur->>'answerer', pts, pts + 2,
        public.tdg_play_entry('rapid',
          public.tdg_name(old_s, cur->>'answerer') || ' جاوب '
            || public.tdg_ar_num(pts) || ' سؤال في '
            || public.tdg_fmt_dur(public.tdg_jnum(cur, '{dur}', 30)),
          p_actor, cur->>'answerer', null, pts, now_ms));
    else
      idx := nullif(guard->>'index','')::integer;
      if not public.tdg_text_ok(guard->>'q', 200)
         or not public.tdg_pool_ok(patch #> '{usedPools,rapid}', idx,
                                   coalesce(public.tdg_gnum(guard, 'bankSize'), 0)::integer) then
        return public.tdg_reject('bad_rapid_next', old_s, row_rec.version); end if;
      sub := jsonb_set(sub, '{q}', to_jsonb(guard->>'q'));
      sub := jsonb_set(sub, '{idx}', to_jsonb(public.tdg_jnum(cur, '{idx}') + 1));
      new_s := jsonb_set(new_s, '{rapid}', sub);
      new_s := jsonb_set(new_s, '{usedPools}',
        coalesce(old_s->'usedPools', '{}'::jsonb)
        || jsonb_build_object('rapid', patch #> '{usedPools,rapid}'));
      new_s := public.tdg_reset_meta(new_s, old_s);
    end if;

  elsif p_type = 'rapid.finish' then
    cur := old_s->'rapid';
    if coalesce(cur,'null'::jsonb) = 'null'::jsonb
       or (cur->>'rid') <> (guard->>'rid')
       or coalesce((cur->>'done')::boolean, false)
       or (now_ms < public.tdg_jnum(cur, '{endsAt}') - 2000
           and (cur->>'drawer') <> p_actor) then
      return public.tdg_reject('stale_rapid', old_s, row_rec.version); end if;
    pts := public.tdg_jnum(cur, '{count}');
    new_s := jsonb_set(new_s, '{rapid}', jsonb_set(cur, '{done}', 'true'::jsonb));
    new_s := public.tdg_finish_award(new_s, old_s, patch,
      'rapid:' || (cur->>'rid'), 'rapid', cur->>'answerer', pts, pts + 2,
      public.tdg_play_entry('rapid',
        public.tdg_name(old_s, cur->>'answerer') || ' جاوب '
          || public.tdg_ar_num(pts) || ' سؤال في '
          || public.tdg_fmt_dur(public.tdg_jnum(cur, '{dur}', 30)),
        cur->>'drawer', cur->>'answerer', null, pts, now_ms));

  elsif p_type = 'rapid.close' then
    if coalesce(old_s->'rapid','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{rapid,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_rapid', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{rapid}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'tourney.start' then
    if (coalesce(old_s->'tourney','null'::jsonb) <> 'null'::jsonb
        and not coalesce((old_s #>> '{tourney,done}')::boolean, false))
       or not public.tdg_rid_ok(guard->>'rid')
       or (guard->>'game') not in ('chess','xo','rps','memory') then
      return public.tdg_reject('bad_tourney', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{tourney}', jsonb_build_object(
      'game', guard->>'game', 'rid', guard->>'rid',
      'wa', 0, 'wb', 0, 'rounds', 0, 'done', false, 'champ', null));
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type = 'tourney.cancel' then
    if coalesce(old_s->'tourney','null'::jsonb) = 'null'::jsonb
       or (old_s #>> '{tourney,rid}') <> (guard->>'rid') then
      return public.tdg_reject('stale_tourney', old_s, row_rec.version); end if;
    new_s := jsonb_set(new_s, '{tourney}', 'null'::jsonb);
    new_s := public.tdg_reset_meta(new_s, old_s);

  elsif p_type in ('solo_seen.sync','system.migrate') then
    new_s := old_s;
  end if;

  -- Private solo-seen rows ride along with accept / sync only.
  if p_type in ('invite.accept','solo_seen.sync')
     and jsonb_typeof(solo_seen) = 'array' then
    insert into public.tdg_solo_seen (player, kind, card_index)
    select p_actor, e->>'kind', (e->>'index')::integer
      from jsonb_array_elements(solo_seen) e
     where e->>'kind' in ('topic','dare')
       and (e->>'index') ~ '^[0-9]+$'
       and ((e->>'kind' = 'topic' and (e->>'index')::integer between 0 and 339)
         or (e->>'kind' = 'dare' and (e->>'index')::integer between 0 and 99))
    on conflict do nothing;
  end if;

  new_s := public.tdg_prepare(new_s, false);

  if new_s is distinct from old_s then
    update public.topics_dares_game set state = new_s where id = 'main'
    returning version into ver_after;
  else
    ver_after := row_rec.version;
  end if;

  select coalesce(jsonb_object_agg(key, new_s->key), '{}'::jsonb) into slice
    from jsonb_object_keys(new_s) key
   where (new_s->key) is distinct from (old_s->key);

  insert into public.tdg_intents (intent_id, actor, intent_type, version_after, result)
  values (p_intent_id, p_actor, p_type, ver_after,
          jsonb_build_object('slice', slice))
  on conflict (intent_id) do nothing;

  if random() < 0.01 then
    delete from public.tdg_intents where created_at < now() - interval '90 days';
  end if;

  return jsonb_build_object('status',
           case when new_s is distinct from old_s then 'applied' else 'noop' end,
           'version', ver_after, 'slice', slice);
end $$;

revoke all on function public.apply_intent(bigint, text, text, text, jsonb, integer) from public;
grant execute on function public.apply_intent(bigint, text, text, text, jsonb, integer)
  to anon, authenticated;

commit;

-- Verification (read-only): the couple's zeroed fresh state must
-- survive untouched; scores/XP/plays below are whatever they were
-- before this file ran, because this round migrates nothing.
select version,
       state::jsonb->>'scoreA' as score_a,
       state::jsonb->>'scoreB' as score_b,
       state::jsonb->>'xpA' as xp_a,
       state::jsonb->>'xpB' as xp_b,
       state::jsonb #>> '{v2,night,id}' as night_id,
       jsonb_array_length(coalesce(state::jsonb->'plays','[]'::jsonb)) as plays,
       jsonb_array_length(coalesce(state::jsonb #> '{v2,ledger}','[]'::jsonb)) as ledger_entries
  from public.topics_dares_game where id = 'main';
