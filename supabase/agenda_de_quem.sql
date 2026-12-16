-- =====================================================================
-- De quem é a agenda (dez/2026): admin agenda para um colega
-- Só o que mudou no schema.sql e no especialistas.sql. Pode rodar mais de
-- uma vez. Não altera reservas existentes. Rode depois de editar_reservas.sql.
-- =====================================================================

-- De quem é a agenda (user_id) e quem agendou (created_by). Admin pode agendar
-- para um colega com login ativo; os demais só para si (ver políticas RLS).
-- created_by fica SEM foreign key de propósito: uma segunda ligação com profiles
-- deixaria ambíguo o "profiles(full_name)" das consultas do site.
-- null = reserva anterior a dez/2026 (quem agendou é o próprio dono).
alter table public.bookings add column if not exists created_by uuid;

create or replace function public.set_booking_owner()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    new.created_by := coalesce(auth.uid(), new.created_by);
    if new.user_id = auth.uid() then
      return new;
    end if;
  else
    new.created_by := old.created_by;
    if new.user_id = old.user_id then
      return new;
    end if;
    if auth.uid() is not null and not public.is_admin() then
      raise exception 'Só um administrador pode mudar de quem é a agenda.';
    end if;
  end if;
  if not exists (select 1 from public.profiles where id = new.user_id and active) then
    raise exception 'Escolha uma pessoa com login ativo para a agenda.';
  end if;
  return new;
end;
$$;

drop trigger if exists bookings_owner on public.bookings;
create trigger bookings_owner
  before insert or update on public.bookings
  for each row execute function public.set_booking_owner();

create or replace function public.validate_booking()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  s        public.settings;
  local_s  timestamp;
  local_e  timestamp;
  step_sec integer;
begin
  select * into s from public.settings where id;

  -- Edição: a data de criação não muda (o dono é conferido em set_booking_owner). Se o horário não mudou (só o
  -- assunto ou a sala), não revalida o horário: dá para renomear uma reunião
  -- em andamento. A troca de sala continua barrada pela bookings_no_overlap.
  if tg_op = 'UPDATE' then
    new.created_at := old.created_at;
    if new.starts_at = old.starts_at and new.ends_at = old.ends_at then
      new.subject := btrim(new.subject);
      return new;
    end if;
  end if;

  local_s  := new.starts_at at time zone s.timezone;
  local_e  := new.ends_at   at time zone s.timezone;
  step_sec := s.booking_step_minutes * 60;

  if new.starts_at <= now() then
    raise exception 'Não é possível reservar um horário que já passou.';
  end if;

  if extract(isodow from local_s) > 5 then
    raise exception 'As reservas só podem ser feitas de segunda a sexta.';
  end if;

  if local_s::date <> local_e::date
     or local_s::time < s.open_time
     or local_e::time > s.close_time then
    raise exception 'Horário fora do funcionamento (das % às %).',
      to_char(s.open_time, 'HH24:MI'), to_char(s.close_time, 'HH24:MI');
  end if;

  if extract(epoch from (local_s::time - s.open_time))::numeric % step_sec <> 0
     or extract(epoch from (local_e::time - s.open_time))::numeric % step_sec <> 0 then
    if s.booking_step_minutes = 1 then
      raise exception 'Use horários em minutos cheios (sem segundos).';
    end if;
    raise exception 'Início e fim devem ser múltiplos de % minutos.', s.booking_step_minutes;
  end if;

  new.subject := btrim(new.subject);
  return new;
end;
$$;

-- cria em nome próprio; admin cria também para um colega (login ativo: set_booking_owner)
drop policy if exists bookings_insert_own on public.bookings;
drop policy if exists bookings_insert_own_or_admin on public.bookings;
create policy bookings_insert_own_or_admin on public.bookings
  for insert to authenticated
  with check (
    (user_id = (select auth.uid()) and (select public.is_active_user()))
    or (select public.is_admin())
  );

-- edita as próprias (admin edita qualquer uma), só até a reunião terminar
drop policy if exists bookings_update_own on public.bookings;
drop policy if exists bookings_update_own_or_admin on public.bookings;
create policy bookings_update_own_or_admin on public.bookings
  for update to authenticated
  using (
    ends_at > now()
    and ((user_id = (select auth.uid()) and (select public.is_active_user())) or (select public.is_admin()))
  )
  with check (
    (user_id = (select auth.uid()) and (select public.is_active_user()))
    or (select public.is_admin())
  );

-- Quem agendou (null = antes de dez/2026). Sem foreign key, pelo mesmo motivo de bookings.created_by.
alter table public.specialist_bookings add column if not exists created_by uuid;

-- Admin trocou de quem é a sala: o horário com o especialista acompanha.
create or replace function public.sync_specialist_owner()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.specialist_bookings set user_id = new.user_id where room_booking_id = new.id;
  return null;
end;
$$;

drop trigger if exists bookings_sync_specialist_owner on public.bookings;
create trigger bookings_sync_specialist_owner
  after update of user_id on public.bookings
  for each row when (new.user_id is distinct from old.user_id)
  execute function public.sync_specialist_owner();

-- a versão antiga (sem p_user_id) precisa sair: as duas juntas deixariam a chamada ambígua
drop function if exists public.book_specialist(uuid, timestamptz, timestamptz, text, text, uuid, text, text[]);
create or replace function public.book_specialist(
  p_visit_id       uuid,
  p_starts_at      timestamptz,
  p_ends_at        timestamptz,
  p_subject        text,
  p_location       text,
  p_room_id        uuid    default null,
  p_external_place text    default '',
  p_guest_emails   text[]  default '{}',
  p_user_id        uuid default null -- de quem é a agenda (só admin escolhe outra pessoa)
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid     uuid := auth.uid();
  owner   uuid := coalesce(p_user_id, auth.uid());
  v       public.specialist_visits;
  emails  text[];
  bad     text;
  msg     text;
  room_bk uuid;
  new_id  uuid;
begin
  if uid is null or not public.is_active_user() then
    raise exception 'Você não tem permissão para fazer isso.' using errcode = '42501';
  end if;

  if owner <> uid then
    if not public.is_admin() then
      raise exception 'Só um administrador pode agendar para outra pessoa.' using errcode = '42501';
    end if;
    if not exists (select 1 from public.profiles where id = owner and active) then
      raise exception 'Escolha uma pessoa com login ativo para a agenda.';
    end if;
  end if;

  -- trava a visita: dois agendamentos simultâneos na mesma visita entram em fila
  select * into v from public.specialist_visits where id = p_visit_id for update;
  if not found then
    raise exception 'Essa agenda de especialista não existe mais.';
  end if;

  msg := public.specialist_window_error(v, p_starts_at, p_ends_at);
  if msg is not null then
    raise exception '%', msg;
  end if;
  if p_starts_at <= now() then
    raise exception 'Não é possível agendar um horário que já passou.';
  end if;
  if btrim(coalesce(p_subject, '')) = '' then
    raise exception 'Informe o assunto da reunião.';
  end if;

  if exists (
    select 1 from public.specialist_bookings b
    where b.visit_id = p_visit_id
      and tstzrange(b.starts_at, b.ends_at, '[)') && tstzrange(p_starts_at, p_ends_at, '[)')
  ) then
    raise exception 'O especialista já tem outro atendimento nesse horário. Escolha outro horário.';
  end if;

  select coalesce(array_agg(distinct lower(btrim(e))), '{}') into emails
  from unnest(coalesce(p_guest_emails, '{}')) as e
  where btrim(e) <> '';

  select e into bad from unnest(emails) as e where e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' limit 1;
  if bad is not null then
    raise exception 'E-mail inválido: %', bad;
  end if;
  if cardinality(emails) > 10 then
    raise exception 'Informe no máximo 10 e-mails extras.';
  end if;

  if p_location = 'office' then
    if p_room_id is null then
      raise exception 'Escolha a sala da reunião.';
    end if;
    begin
      -- passa pelas mesmas regras da agenda de salas (validate_booking e anti-sobreposição)
      insert into public.bookings (room_id, user_id, starts_at, ends_at, subject)
      values (
        p_room_id, owner, p_starts_at, p_ends_at,
        left('Especialista ' || v.specialist_name || ': ' || btrim(p_subject), 120)
      )
      returning id into room_bk;
    exception when exclusion_violation then
      raise exception 'A sala escolhida já está reservada nesse horário. Escolha outra sala.';
    end;
  elsif p_location <> 'external' then
    raise exception 'Informe se a reunião é no escritório ou fora.';
  end if;

  insert into public.specialist_bookings
    (visit_id, user_id, starts_at, ends_at, subject, location, room_booking_id, external_place, guest_emails, created_by)
  values (
    p_visit_id, owner, p_starts_at, p_ends_at, btrim(p_subject), p_location, room_bk,
    case when p_location = 'external' then left(btrim(coalesce(p_external_place, '')), 160) else '' end,
    emails,
    uid
  )
  returning id into new_id;

  return new_id;
end;
$$;

revoke execute on function public.book_specialist(uuid, timestamptz, timestamptz, text, text, uuid, text, text[], uuid) from public, anon;
grant  execute on function public.book_specialist(uuid, timestamptz, timestamptz, text, text, uuid, text, text[], uuid) to authenticated;

notify pgrst, 'reload schema';
