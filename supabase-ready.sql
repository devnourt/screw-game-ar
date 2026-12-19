-- Ready-to-start migration. Run after supabase-timer.sql.
-- Every player presses Start; when all players are ready the game begins and
-- the button morphs into the Screw (سكرو) button in the browser.
alter table public.screw_players add column if not exists ready boolean not null default false;

-- Allow the game to start either by the host or, normally, when everyone is ready.
create or replace function public.screw_start_game(p_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_count integer;
  v_ready integer;
  v_deck integer[];
  v_discard integer;
  v_row record;
begin
  select * into v_room from public.screw_rooms where code = upper(trim(p_code)) for update;
  if not found then raise exception 'Room not found'; end if;
  if v_room.phase <> 'waiting' then raise exception 'Game already started'; end if;
  select count(*), count(*) filter (where ready) into v_count, v_ready
    from public.screw_players where room_code = v_room.code;
  if v_room.host_id <> v_user and not (v_count >= 2 and v_ready = v_count) then
    raise exception 'Only the host can start this game';
  end if;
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
          known_cards = array[1, 2],
          ready = false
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
      'last_turns', 0,
      'turn_started_at', extract(epoch from now())::bigint
    )
    where code = v_room.code;
  return public.screw_room_info(v_room.code);
end;
$$;

-- Latest room info, now including readiness state for the waiting screen.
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

  select seat into v_my_seat from public.screw_players
    where room_code = v_room.code and user_id = v_user;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.user_id,
    'name', p.display_name,
    'seat', p.seat,
    'is_me', p.user_id = v_user,
    'ready', p.ready,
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
    'player_count', (select count(*) from public.screw_players where room_code = v_room.code),
    'ready_count', (select count(*) from public.screw_players where room_code = v_room.code and ready),
    'my_ready', coalesce((select ready from public.screw_players where room_code = v_room.code and user_id = v_user), false),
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

-- Marks the caller ready and starts the game as soon as everyone is ready.
create or replace function public.screw_ready(p_code text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_room public.screw_rooms%rowtype;
  v_user uuid := auth.uid();
  v_count integer;
  v_ready integer;
begin
  select * into v_room from public.screw_rooms where code = upper(trim(p_code)) for update;
  if not found or not exists (
    select 1 from public.screw_players where room_code = v_room.code and user_id = v_user
  ) then raise exception 'Room not found'; end if;
  if v_room.phase <> 'waiting' then return public.screw_room_info(v_room.code); end if;

  update public.screw_players set ready = true
    where room_code = v_room.code and user_id = v_user;

  select count(*), count(*) filter (where ready) into v_count, v_ready
    from public.screw_players where room_code = v_room.code;
  if v_count >= 2 and v_ready = v_count then
    perform public.screw_start_game(v_room.code);
  end if;
  return public.screw_room_info(v_room.code);
end;
$$;

revoke all on function public.screw_ready(text) from public;
grant execute on function public.screw_ready(text) to authenticated;
