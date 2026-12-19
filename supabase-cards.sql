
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
