-- Screw game engine migration. Run after supabase-schema.sql.
alter table public.screw_players add column if not exists seat integer;
alter table public.screw_players add column if not exists hand integer[];
alter table public.screw_players add column if not exists known_cards integer[] not null default '{}';
alter table public.screw_rooms add column if not exists game_state jsonb not null default '{}'::jsonb;

create or replace function public.screw_start_game(p_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_count integer;
  v_deck integer[];
  v_discard integer;
  v_row record;
begin
  select * into v_room from public.screw_rooms where code = upper(trim(p_code)) for update;
  if not found or v_room.host_id <> v_user then raise exception 'Only the host can start this game'; end if;
  if v_room.phase <> 'waiting' then raise exception 'Game already started'; end if;
  select count(*) into v_count from public.screw_players where room_code = v_room.code;
  if v_count < 2 then raise exception 'At least 2 players are needed'; end if;
  if v_count > 6 then raise exception 'A room supports up to 6 players'; end if;
  v_deck := array(select n from unnest(array[0,1,2,3,4,5,6,7,8,9,10,11,12,20,25]) n cross join generate_series(1, 4) c order by random());
  for v_row in
    select user_id, row_number() over(order by joined_at, user_id) - 1 as seat
    from public.screw_players where room_code = v_room.code order by joined_at, user_id
  loop
    update public.screw_players
      set seat = v_row.seat,
          hand = v_deck[(v_row.seat * 4 + 1):(v_row.seat * 4 + 4)],
          known_cards = array[1, 2]
      where room_code = v_room.code and user_id = v_row.user_id;
  end loop;
  v_discard := v_deck[(v_count * 4) + 1];
  update public.screw_rooms set
    phase = 'playing',
    game_state = jsonb_build_object(
      'deck', to_jsonb(v_deck[((v_count * 4) + 2):array_length(v_deck, 1)]),
      'discard', jsonb_build_array(v_discard),
      'current_seat', 0,
      'pending_card', null,
      'pending_user', null,
      'called_by', null,
      'last_turns', 0
    )
    where code = v_room.code;
  return public.screw_room_info(v_room.code);
end;
$$;

create or replace function public.screw_room_info(p_code text)
returns jsonb language plpgsql security definer set search_path = ''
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
  select seat into v_my_seat from public.screw_players where room_code = v_room.code and user_id = v_user;
  select coalesce(jsonb_agg(jsonb_build_object(
    'name', p.display_name,
    'seat', p.seat,
    'is_me', p.user_id = v_user,
    'hand', case when p.user_id = v_user and p.hand is not null
      then (select jsonb_agg(case when i = any(p.known_cards) or v_room.phase = 'finished'
        then p.hand[i] else null end order by i) from generate_series(1, 4) i)
      else null end,
    'score', case when v_room.phase = 'finished' then (select sum(case when c in (11, 12) then 10 else c end) from unnest(p.hand) c) else null end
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
    'my_turn', v_room.phase = 'playing' and (v_game->>'current_seat')::integer = v_my_seat,
    'discard_top', (v_game->'discard'->>(jsonb_array_length(v_game->'discard') - 1)),
    'pending_card', case when v_game->>'pending_user' = v_user::text then v_game->'pending_card' else null end,
    'last_round', coalesce((v_game->>'last_turns')::integer, 0) > 0,
    'winner', (select display_name from public.screw_players
      where room_code = v_room.code and v_room.phase = 'finished'
      order by (select sum(case when c in (11, 12) then 10 else c end) from unnest(hand) c), seat limit 1)
  );
end;
$$;

create or replace function public.screw_draw(p_code text)
returns integer language plpgsql security definer set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_seat integer;
  v_deck integer[];
  v_discard integer[];
  v_card integer;
begin
  select * into v_room from public.screw_rooms where code = upper(trim(p_code)) for update;
  if not found or v_room.phase <> 'playing' then raise exception 'Game is not in progress'; end if;
  select seat into v_seat from public.screw_players where room_code = v_room.code and user_id = v_user;
  if v_seat is null or v_seat <> (v_room.game_state->>'current_seat')::integer then raise exception 'Not your turn'; end if;
  if v_room.game_state->>'pending_card' is not null then raise exception 'Finish your current draw first'; end if;
  v_deck := array(select jsonb_array_elements_text(v_room.game_state->'deck')::integer);
  v_discard := array(select jsonb_array_elements_text(v_room.game_state->'discard')::integer);
  if coalesce(array_length(v_deck, 1), 0) = 0 then
    if coalesce(array_length(v_discard, 1), 0) < 2 then raise exception 'No cards left to draw'; end if;
    v_card := v_discard[array_length(v_discard, 1)];
    v_deck := v_discard[1:(array_length(v_discard, 1) - 1)];
    v_discard := array[v_card];
    v_deck := array(select x from unnest(v_deck) x order by random());
  end if;
  v_card := v_deck[array_length(v_deck, 1)];
  v_deck := v_deck[1:(array_length(v_deck, 1) - 1)];
  update public.screw_rooms set game_state = jsonb_set(
    jsonb_set(jsonb_set(game_state, '{deck}', coalesce(to_jsonb(v_deck), '[]'::jsonb)), '{pending_card}', to_jsonb(v_card)),
    '{pending_user}', to_jsonb(v_user::text)
  ) where code = v_room.code;
  return v_card;
end;
$$;

create or replace function public.screw_play(p_code text, p_index integer)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_me public.screw_players%rowtype;
  v_card integer;
  v_old integer;
  v_next integer;
  v_count integer;
  v_state jsonb;
  v_remaining integer;
begin
  select * into v_room from public.screw_rooms where code = upper(trim(p_code)) for update;
  if not found or v_room.phase <> 'playing' then raise exception 'Game is not in progress'; end if;
  if v_room.game_state->>'pending_user' is distinct from v_user::text then raise exception 'Draw a card first'; end if;
  select * into v_me from public.screw_players where room_code = v_room.code and user_id = v_user for update;
  if p_index < 0 or p_index > coalesce(cardinality(v_me.hand), 0) then raise exception 'Choose a card slot'; end if;
  v_card := (v_room.game_state->>'pending_card')::integer;
  if p_index > 0 then
    v_old := v_me.hand[p_index];
    v_me.hand[p_index] := v_card;
    update public.screw_players set hand = v_me.hand,
      known_cards = array_remove(known_cards, p_index)
      where room_code = v_room.code and user_id = v_user;
  end if;
  v_next := ((v_me.seat + 1) % (select count(*) from public.screw_players where room_code = v_room.code));
  v_count := (select count(*) from public.screw_players where room_code = v_room.code);
  v_state := v_room.game_state;
  if p_index = 0 then
    v_old := v_card;
  end if;
  if v_old is not null then
    v_state := jsonb_set(v_state, '{discard}', coalesce(v_state->'discard', '[]'::jsonb) || to_jsonb(v_old));
  end if;
  v_state := jsonb_set(v_state, '{pending_card}', 'null'::jsonb);
  v_state := jsonb_set(v_state, '{pending_user}', 'null'::jsonb);
  v_state := jsonb_set(v_state, '{current_seat}', to_jsonb(v_next));
  if coalesce((v_state->>'last_turns')::integer, 0) > 0 then
    v_remaining := (v_state->>'last_turns')::integer - 1;
    v_state := jsonb_set(v_state, '{last_turns}', to_jsonb(v_remaining));
    if v_remaining <= 0 then
      update public.screw_rooms set phase = 'finished', game_state = v_state where code = v_room.code;
      return public.screw_room_info(v_room.code);
    end if;
  end if;
  update public.screw_rooms set game_state = v_state where code = v_room.code;
  return public.screw_room_info(v_room.code);
end;
$$;

create or replace function public.screw_call(p_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_seat integer;
  v_count integer;
  v_state jsonb;
begin
  select * into v_room from public.screw_rooms where code = upper(trim(p_code)) for update;
  if not found or v_room.phase <> 'playing' then raise exception 'Game is not in progress'; end if;
  select seat into v_seat from public.screw_players where room_code = v_room.code and user_id = v_user;
  if v_seat is null or v_seat <> (v_room.game_state->>'current_seat')::integer then raise exception 'Not your turn'; end if;
  if v_room.game_state->>'pending_card' is not null then raise exception 'Finish your current draw first'; end if;
  if v_room.game_state->>'called_by' is not null then raise exception 'Screw was already called'; end if;
  select count(*) into v_count from public.screw_players where room_code = v_room.code;
  v_state := jsonb_set(v_room.game_state, '{called_by}', to_jsonb(v_user::text));
  v_state := jsonb_set(v_state, '{last_turns}', to_jsonb(v_count - 1));
  v_state := jsonb_set(v_state, '{current_seat}', to_jsonb((v_seat + 1) % v_count));
  update public.screw_rooms set game_state = v_state where code = v_room.code;
  return public.screw_room_info(v_room.code);
end;
$$;

revoke all on function public.screw_start_game(text) from public;
revoke all on function public.screw_draw(text) from public;
revoke all on function public.screw_play(text, integer) from public;
revoke all on function public.screw_call(text) from public;
grant execute on function public.screw_start_game(text) to authenticated;
grant execute on function public.screw_draw(text) to authenticated;
grant execute on function public.screw_play(text, integer) to authenticated;
grant execute on function public.screw_call(text) to authenticated;
