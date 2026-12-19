-- Turn clock and missed-turn penalties. Run after supabase-powers.sql.
alter table public.screw_players
  add column if not exists turn_timeouts integer not null default 0;

create or replace function public.screw_set_turn_started_at()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.phase = 'playing'
     and (old.phase is distinct from new.phase
       or old.game_state->'current_seat' is distinct from new.game_state->'current_seat') then
    new.game_state := jsonb_set(
      coalesce(new.game_state, '{}'::jsonb),
      '{turn_started_at}',
      to_jsonb(extract(epoch from pg_catalog.clock_timestamp())::bigint),
      true
    );
  end if;
  return new;
end;
$$;

drop trigger if exists screw_rooms_turn_clock on public.screw_rooms;
create trigger screw_rooms_turn_clock
before update of phase, game_state on public.screw_rooms
for each row execute function public.screw_set_turn_started_at();

-- Start existing live games' clocks at migration time.
update public.screw_rooms
set game_state = jsonb_set(
  coalesce(game_state, '{}'::jsonb),
  '{turn_started_at}',
  to_jsonb(extract(epoch from pg_catalog.clock_timestamp())::bigint),
  true
)
where phase = 'playing' and not (coalesce(game_state, '{}'::jsonb) ? 'turn_started_at');

create or replace function public.screw_room_info(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_players jsonb;
  v_my_seat integer;
  v_game jsonb;
begin
  select * into v_room from public.screw_rooms where code = upper(trim(p_code));
  if not found or not exists (
    select 1 from public.screw_players where room_code = v_room.code and user_id = v_user
  ) then return null; end if;

  select seat into v_my_seat from public.screw_players
    where room_code = v_room.code and user_id = v_user;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.user_id,
    'name', p.display_name,
    'seat', p.seat,
    'is_me', p.user_id = v_user,
    'hand_size', coalesce(cardinality(p.hand), 4),
    'hand', case when (p.user_id = v_user or v_room.phase = 'finished') and p.hand is not null
      then (select jsonb_agg(case when i = any(p.known_cards) or v_room.phase = 'finished'
        then p.hand[i] else null end order by i)
        from generate_series(1, cardinality(p.hand)) i)
      else null end,
    'score', case when v_room.phase = 'finished'
      then (select sum(case when c in (11, 12) then 10 else c end) from unnest(p.hand) c)
      else null end
  ) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
  into v_players from public.screw_players p where p.room_code = v_room.code;

  v_game := v_room.game_state;
  return jsonb_build_object(
    'phase', v_room.phase,
    'is_host', v_room.host_id = v_user,
    'players', v_players,
    'current_seat', v_game->'current_seat',
    'current_name', (select display_name from public.screw_players
      where room_code = v_room.code and seat = (v_game->>'current_seat')::integer),
    'my_turn', v_room.phase = 'playing'
      and (v_game->>'current_seat')::integer = v_my_seat,
    'discard_top', v_game->'discard'->>(jsonb_array_length(v_game->'discard') - 1),
    'deck_count', jsonb_array_length(v_game->'deck'),
    'pending_card', case when v_game->>'pending_user' = v_user::text
      then v_game->'pending_card' else null end,
    'q_peek_active', v_game->'q_peek'->>'user' = v_user::text,
    'q_revealed', case when v_game->'q_peek'->>'user' = v_user::text
      then v_game->'q_peek'->'value' else null end,
    'last_round', coalesce((v_game->>'last_turns')::integer, 0) > 0,
    'turn_started_at', v_game->>'turn_started_at',
    'winner', (select display_name from public.screw_players
      where room_code = v_room.code and v_room.phase = 'finished'
      order by (select sum(case when c in (11, 12) then 10 else c end)
        from unnest(hand) c), seat limit 1)
  );
end;
$$;

create or replace function public.screw_timeout(p_code text, p_expected_seat integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_player public.screw_players%rowtype;
  v_state jsonb;
  v_deck integer[];
  v_discard integer[];
  v_penalty integer;
  v_timeouts integer;
  v_count integer;
  v_next integer;
  v_remaining integer;
  v_started numeric;
begin
  select * into v_room from public.screw_rooms
    where code = upper(trim(p_code)) for update;
  if not found or v_room.phase <> 'playing' then
    raise exception 'Game is not in progress';
  end if;
  if not exists(select 1 from public.screw_players
    where room_code = v_room.code and user_id = v_user) then
    raise exception 'Player is not in this room';
  end if;
  if p_expected_seat is distinct from (v_room.game_state->>'current_seat')::integer then
    raise exception 'Turn already advanced';
  end if;
  v_started := nullif(v_room.game_state->>'turn_started_at', '')::numeric;
  if v_started is null or extract(epoch from pg_catalog.clock_timestamp()) < v_started + 60 then
    raise exception 'Turn still active';
  end if;

  select * into v_player from public.screw_players
    where room_code = v_room.code and seat = p_expected_seat for update;
  if not found then raise exception 'Current player not found'; end if;
  v_timeouts := v_player.turn_timeouts + 1;
  v_state := v_room.game_state;
  v_deck := array(select jsonb_array_elements_text(v_state->'deck')::integer);
  v_discard := array(select jsonb_array_elements_text(v_state->'discard')::integer);

  -- A card already drawn but not played is abandoned onto the discard pile.
  if v_state->>'pending_user' = v_player.user_id::text
     and v_state->>'pending_card' is not null then
    v_discard := array_append(v_discard, (v_state->>'pending_card')::integer);
  end if;
  v_state := jsonb_set(v_state, '{pending_card}', 'null'::jsonb, true);
  v_state := jsonb_set(v_state, '{pending_user}', 'null'::jsonb, true);
  v_state := v_state - 'q_peek';

  -- After a player's second missed turn, and on later misses, force a penalty draw.
  if v_timeouts >= 2 then
    if coalesce(array_length(v_deck, 1), 0) = 0 then
      if coalesce(array_length(v_discard, 1), 0) < 2 then
        raise exception 'No penalty card is available';
      end if;
      v_penalty := v_discard[array_length(v_discard, 1)];
      v_deck := v_discard[1:(array_length(v_discard, 1) - 1)];
      v_discard := array[v_penalty];
      v_deck := array(select x from unnest(v_deck) x order by random());
    end if;
    v_penalty := v_deck[array_length(v_deck, 1)];
    v_deck := v_deck[1:(array_length(v_deck, 1) - 1)];
    v_player.hand := array_append(v_player.hand, v_penalty);
    v_player.known_cards := array_append(v_player.known_cards, cardinality(v_player.hand));
    v_state := jsonb_set(v_state, '{deck}', coalesce(to_jsonb(v_deck), '[]'::jsonb));
  end if;

  update public.screw_players set
    turn_timeouts = v_timeouts,
    hand = v_player.hand,
    known_cards = v_player.known_cards
    where room_code = v_room.code and user_id = v_player.user_id;

  v_state := jsonb_set(v_state, '{discard}', coalesce(to_jsonb(v_discard), '[]'::jsonb));
  select count(*) into v_count from public.screw_players where room_code = v_room.code;
  v_next := (p_expected_seat + 1) % v_count;
  v_state := jsonb_set(v_state, '{current_seat}', to_jsonb(v_next));
  if coalesce((v_state->>'last_turns')::integer, 0) > 0 then
    v_remaining := (v_state->>'last_turns')::integer - 1;
    v_state := jsonb_set(v_state, '{last_turns}', to_jsonb(v_remaining));
    if v_remaining <= 0 then
      update public.screw_rooms set phase = 'finished', game_state = v_state
        where code = v_room.code;
    else
      update public.screw_rooms set game_state = v_state where code = v_room.code;
    end if;
  else
    update public.screw_rooms set game_state = v_state where code = v_room.code;
  end if;

  return jsonb_build_object(
    'timeouts', v_timeouts,
    'penalty_card', case when v_timeouts >= 2 then v_penalty else null end,
    'room', public.screw_room_info(v_room.code)
  );
end;
$$;

revoke all on function public.screw_timeout(text, integer) from public;
grant execute on function public.screw_timeout(text, integer) to authenticated;
