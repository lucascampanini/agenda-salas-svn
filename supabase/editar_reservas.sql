-- =====================================================================
-- Edição de reservas de sala (dez/2026)
-- Aplica no banco que já existe só o que mudou no schema.sql e no
-- especialistas.sql.
-- ATENÇÃO: não rode de novo depois do agenda_de_quem.sql (ele substitui
-- partes deste script; rodar este por último desfaz a edição pelo admin).
-- =====================================================================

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

  -- Edição: dono e data de criação não mudam. Se o horário não mudou (só o
  -- assunto ou a sala), não revalida o horário: dá para renomear uma reunião
  -- em andamento. A troca de sala continua barrada pela bookings_no_overlap.
  if tg_op = 'UPDATE' then
    new.user_id    := old.user_id;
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

drop trigger if exists bookings_validate on public.bookings;
create trigger bookings_validate
  before insert or update on public.bookings
  for each row execute function public.validate_booking();

-- edita só as próprias e só até a reunião terminar (assunto, sala, data e horário)
drop policy if exists bookings_update_own on public.bookings;
create policy bookings_update_own on public.bookings
  for update to authenticated
  using (user_id = (select auth.uid()) and (select public.is_active_user()) and ends_at > now())
  with check (user_id = (select auth.uid()) and (select public.is_active_user()));

-- A sala de um horário com especialista pode ser trocada ou renomeada, mas o
-- horário não: ele precisa bater com o do especialista.
create or replace function public.lock_specialist_room_time()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (new.starts_at, new.ends_at) is distinct from (old.starts_at, old.ends_at)
     and exists (select 1 from public.specialist_bookings where room_booking_id = old.id) then
    raise exception 'Esta sala foi reservada junto com um especialista. Para mudar o horário, cancele e agende de novo na aba Especialistas.';
  end if;
  return new;
end;
$$;

drop trigger if exists bookings_lock_specialist_time on public.bookings;
create trigger bookings_lock_specialist_time
  before update on public.bookings
  for each row execute function public.lock_specialist_room_time();
