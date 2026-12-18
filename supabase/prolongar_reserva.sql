-- =====================================================================
-- Prolongar reserva em andamento (dez/2026)
-- Só o que mudou no schema.sql: a validate_booking passa a aceitar mudar o
-- FIM de uma reunião que já começou (o início continua travado). Não altera
-- reservas existentes. Pode rodar mais de uma vez. Rode depois de
-- agenda_de_quem.sql.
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
  running  boolean := false;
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

  -- Reunião em andamento: o início não muda, mas o fim pode (prolongar ou
  -- encerrar antes). Valem as demais regras: horário de funcionamento e,
  -- pela bookings_no_overlap, a sala precisa estar livre no trecho a mais.
  if tg_op = 'UPDATE' then
    running := old.starts_at <= now() and old.ends_at > now() and new.starts_at = old.starts_at;
  end if;

  if running then
    if new.ends_at <= now() then
      raise exception 'O novo fim precisa ser depois do horário atual.';
    end if;
  elsif tg_op = 'UPDATE' and old.starts_at <= now() then
    raise exception 'A reunião já começou: dá para mudar só o horário de fim.';
  elsif new.starts_at <= now() then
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
