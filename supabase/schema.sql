-- =====================================================================
-- Agenda de Salas — SVN Investimentos (Campo Grande/MS)
-- Script completo: tabelas, constraint anti-sobreposição, validações,
-- RLS, trigger de perfis, Realtime e seed das 4 salas.
--
-- Como usar: Supabase > SQL Editor > New query > colar tudo > Run.
-- O script pode ser executado mais de uma vez sem duplicar dados.
-- =====================================================================

create extension if not exists btree_gist;

-- ---------------------------------------------------------------------
-- 1. Configurações de funcionamento (linha única)
--    Para mudar o horário, veja o README ("Alterar horários").
-- ---------------------------------------------------------------------
create table if not exists public.settings (
  id           boolean primary key default true check (id),
  timezone     text    not null default 'America/Campo_Grande',
  open_time    time    not null default '08:00',
  close_time   time    not null default '18:00',
  slot_minutes integer not null default 30 check (slot_minutes in (10, 15, 20, 30, 60)),
  constraint settings_open_before_close check (open_time < close_time),
  constraint settings_slots_fit check (
    (extract(epoch from (close_time - open_time))::integer / 60) % slot_minutes = 0
  )
);

insert into public.settings (id) values (true) on conflict (id) do nothing;

-- Precisão dos horários de reserva, em minutos (1 = qualquer minuto: 09:07 às 09:43).
-- slot_minutes acima só define o desenho da grade (linhas de 30 em 30).
alter table public.settings
  add column if not exists booking_step_minutes integer not null default 1
  check (booking_step_minutes in (1, 5, 10, 15, 30, 60));

-- ---------------------------------------------------------------------
-- 2. Perfis (1:1 com auth.users)
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  full_name  text        not null,
  email      text        not null,
  is_admin   boolean     not null default false,
  active     boolean     not null default true,
  created_at timestamptz not null default now()
);

-- Cadastro pelo link de convite: a pessoa fica pendente (sem acesso) até um admin aprovar.
alter table public.profiles add column if not exists pending boolean not null default false;

-- ---------------------------------------------------------------------
-- 2b. Link de convite (linha única). code nulo = convites desligados.
--     Só administradores leem/alteram; a Edge Function valida o código.
-- ---------------------------------------------------------------------
create table if not exists public.invite (
  id         boolean primary key default true check (id),
  code       text check (code is null or char_length(code) >= 16),
  updated_at timestamptz not null default now()
);

insert into public.invite (id) values (true) on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 3. Salas
-- ---------------------------------------------------------------------
create table if not exists public.rooms (
  id         uuid primary key default gen_random_uuid(),
  name       text        not null check (char_length(btrim(name)) between 1 and 60),
  position   integer     not null default 0,
  created_at timestamptz not null default now()
);

create unique index if not exists rooms_name_unique on public.rooms (lower(btrim(name)));

-- ---------------------------------------------------------------------
-- 4. Reservas
--    A data da reserva é a data local de starts_at (America/Campo_Grande).
-- ---------------------------------------------------------------------
create table if not exists public.bookings (
  id         uuid primary key default gen_random_uuid(),
  room_id    uuid        not null references public.rooms (id) on delete cascade,
  user_id    uuid        not null default auth.uid() references public.profiles (id) on delete cascade,
  starts_at  timestamptz not null,
  ends_at    timestamptz not null,
  subject    text        not null check (char_length(btrim(subject)) between 1 and 120),
  created_at timestamptz not null default now(),
  constraint bookings_time_order check (ends_at > starts_at),
  -- REGRA CENTRAL: nenhuma sobreposição de horário na mesma sala.
  -- '[)' = início incluso, fim excluso: 09:00–10:00 e 10:00–11:00 não conflitam.
  constraint bookings_no_overlap exclude using gist (
    room_id with =,
    tstzrange(starts_at, ends_at, '[)') with &&
  )
);

create index if not exists bookings_starts_at_idx on public.bookings (starts_at);
create index if not exists bookings_user_starts_idx on public.bookings (user_id, starts_at);

-- ---------------------------------------------------------------------
-- 5. Validação de regras de negócio no banco
--    (dias úteis, horário de funcionamento, precisão de minutos, nada no passado)
-- ---------------------------------------------------------------------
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

drop trigger if exists bookings_validate on public.bookings;
create trigger bookings_validate
  before insert or update on public.bookings
  for each row execute function public.validate_booking();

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

-- ---------------------------------------------------------------------
-- 6. Perfil criado automaticamente quando um usuário é criado
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- Toda conta nova nasce SEM acesso (pendente). Quem libera:
  --   * a Edge Function, quando um admin cria o usuário pelo painel;
  --   * um admin aprovando um cadastro feito pelo link de convite;
  --   * o SQL do README, para o primeiro administrador.
  insert into public.profiles (id, full_name, email, is_admin, pending, active)
  values (
    new.id,
    coalesce(nullif(btrim(new.raw_user_meta_data ->> 'full_name'), ''), split_part(new.email, '@', 1)),
    new.email,
    false,
    true,
    false
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Perfis para usuários que já existiam antes deste script
insert into public.profiles (id, full_name, email)
select u.id,
       coalesce(nullif(btrim(u.raw_user_meta_data ->> 'full_name'), ''), split_part(u.email, '@', 1)),
       u.email
from auth.users u
on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 7. Funções auxiliares de permissão (usadas nas políticas RLS)
-- ---------------------------------------------------------------------
create or replace function public.is_active_user()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.profiles where id = auth.uid() and active);
$$;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.profiles where id = auth.uid() and active and is_admin);
$$;

revoke execute on function public.is_active_user() from public, anon;
revoke execute on function public.is_admin()       from public, anon;
grant  execute on function public.is_active_user() to authenticated;
grant  execute on function public.is_admin()       to authenticated;

-- ---------------------------------------------------------------------
-- 8. Row Level Security
--    Visitantes não logados (anon) não enxergam nada.
--    Perfis só são alterados pela função serverless (service role).
-- ---------------------------------------------------------------------
alter table public.settings enable row level security;
alter table public.profiles enable row level security;
alter table public.rooms    enable row level security;
alter table public.bookings enable row level security;
alter table public.invite   enable row level security;

revoke all on public.settings, public.profiles, public.rooms, public.bookings, public.invite from anon;

-- invite: só admin vê e troca o código do convite
drop policy if exists invite_select_admin on public.invite;
create policy invite_select_admin on public.invite
  for select to authenticated using ((select public.is_admin()));

drop policy if exists invite_update_admin on public.invite;
create policy invite_update_admin on public.invite
  for update to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

-- settings: leitura para logados; ninguém altera pelo app
drop policy if exists settings_select on public.settings;
create policy settings_select on public.settings
  for select to authenticated using (true);

-- profiles: usuários ativos veem todos os nomes (a agenda mostra quem reservou)
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated using ((select public.is_active_user()));

-- cada pessoa sempre enxerga o próprio perfil (para o site mostrar "aguardando aprovação")
drop policy if exists profiles_select_self on public.profiles;
create policy profiles_select_self on public.profiles
  for select to authenticated using (id = (select auth.uid()));

-- rooms: todos os ativos veem; só admin cria, renomeia e exclui
drop policy if exists rooms_select on public.rooms;
create policy rooms_select on public.rooms
  for select to authenticated using ((select public.is_active_user()));

drop policy if exists rooms_insert_admin on public.rooms;
create policy rooms_insert_admin on public.rooms
  for insert to authenticated with check ((select public.is_admin()));

drop policy if exists rooms_update_admin on public.rooms;
create policy rooms_update_admin on public.rooms
  for update to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

drop policy if exists rooms_delete_admin on public.rooms;
create policy rooms_delete_admin on public.rooms
  for delete to authenticated using ((select public.is_admin()));

-- bookings: todos os ativos veem a agenda completa
drop policy if exists bookings_select on public.bookings;
create policy bookings_select on public.bookings
  for select to authenticated using ((select public.is_active_user()));

-- cria em nome próprio; admin cria também para um colega (login ativo: set_booking_owner)
drop policy if exists bookings_insert_own on public.bookings;
drop policy if exists bookings_insert_own_or_admin on public.bookings;
create policy bookings_insert_own_or_admin on public.bookings
  for insert to authenticated
  with check (
    (user_id = (select auth.uid()) and (select public.is_active_user()))
    or (select public.is_admin())
  );

-- cancela as próprias; admin cancela qualquer uma
drop policy if exists bookings_delete_own_or_admin on public.bookings;
create policy bookings_delete_own_or_admin on public.bookings
  for delete to authenticated
  using (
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

-- ---------------------------------------------------------------------
-- 9. Realtime (a agenda atualiza sozinha para todos)
-- ---------------------------------------------------------------------
do $$
declare
  t text;
begin
  foreach t in array array['bookings', 'rooms', 'profiles'] loop
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t
    ) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end;
$$;

-- ---------------------------------------------------------------------
-- 10. Seed: 4 salas iniciais
-- ---------------------------------------------------------------------
insert into public.rooms (name, position)
select v.name, v.position
from (values ('Sala 1', 1), ('Sala 2', 2), ('Sala 3', 3), ('Sala 4', 4)) as v (name, position)
where not exists (select 1 from public.rooms);
