-- Montants reçus hors application, comptés dans la rentabilité d'un véhicule de l'agence
-- (docs/business-rules.md, « Rentabilité du parc », « Montants reçus hors application »).
--
-- * `vehicle_manual_revenues` : une ligne par montant reçu (location non enregistrée, sans contrat). Même permission que le prix
--   d'achat (module « fleet_finance » : voir, ajouter, modifier, supprimer). Journal d'activité sur chaque changement.
-- * Seuls les véhicules de l'agence sont concernés ; le montant est strictement positif ; la date de réception n'est pas dans le futur.
-- * `fleet_profitability()` ajoute ces montants aux encaissements de location du véhicule (colonnes `revenue` et `revenue_90`) et
--   les renvoie aussi à part (`manual_revenue`). Ils ne touchent ni les recettes du tableau de bord, ni l'analytique.

begin;

create table public.vehicle_manual_revenues (
  id uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references public.vehicles(id) on delete cascade,
  amount numeric(14, 2) not null check (amount > 0),
  received_on date not null default public.analytics_day(now()),
  note text check (char_length(note) <= 200),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index vehicle_manual_revenues_vehicle_idx on public.vehicle_manual_revenues (vehicle_id, received_on);

create or replace function public.vehicle_manual_revenue_checks()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if exists (select 1 from public.vehicles v where v.id = new.vehicle_id and v.owner_type = 'partner') then
    raise exception 'Un véhicule de partenaire n’a pas de rentabilité à suivre : l’agence ne l’a pas acheté.' using errcode = '23514';
  end if;
  if new.received_on > public.analytics_day(now()) then
    raise exception 'La date de réception ne peut pas être dans le futur.' using errcode = '23514';
  end if;
  return new;
end;
$$;
create trigger vehicle_manual_revenues_checks
before insert or update on public.vehicle_manual_revenues
for each row execute function public.vehicle_manual_revenue_checks();

alter table public.vehicle_manual_revenues enable row level security;
create policy vehicle_manual_revenues_select on public.vehicle_manual_revenues for select to authenticated using (public.has_permission('fleet_finance', 'view'));
create policy vehicle_manual_revenues_insert on public.vehicle_manual_revenues for insert to authenticated with check (public.has_permission('fleet_finance', 'create'));
create policy vehicle_manual_revenues_update on public.vehicle_manual_revenues for update to authenticated
  using (public.has_permission('fleet_finance', 'update')) with check (public.has_permission('fleet_finance', 'update'));
create policy vehicle_manual_revenues_delete on public.vehicle_manual_revenues for delete to authenticated using (public.has_permission('fleet_finance', 'delete'));

create trigger audit_vehicle_manual_revenues after insert or update or delete on public.vehicle_manual_revenues
for each row execute function public.write_activity_log();

drop function if exists public.fleet_profitability();
create function public.fleet_profitability()
returns table (
  vehicle_id uuid,
  label text,
  registration_number text,
  vehicle_status text,
  purchase_price numeric,
  purchase_date date,
  revenue numeric,
  maintenance_cost numeric,
  revenue_90 numeric,
  maintenance_90 numeric,
  manual_revenue numeric
)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  today date := public.analytics_day(now());
begin
  if auth.uid() is null or not public.has_permission('fleet_finance', 'view') then
    raise exception 'Accès refusé.' using errcode = '42501';
  end if;

  return query
  select v.id,
         concat_ws(' ', v.make, v.model),
         v.registration_number,
         v.status,
         p.purchase_price,
         p.purchase_date,
         (coalesce((select sum(a.amount) from public.analytics_payments a
                     where a.vehicle_id = v.id and (p.purchase_date is null or a.day >= p.purchase_date)), 0)
          + coalesce((select sum(m.amount) from public.vehicle_manual_revenues m
                       where m.vehicle_id = v.id and (p.purchase_date is null or m.received_on >= p.purchase_date)), 0))::numeric,
         coalesce((select sum(m.cost) from public.analytics_maintenance m
                    where m.vehicle_id = v.id and (p.purchase_date is null or m.day >= p.purchase_date)), 0)::numeric,
         (coalesce((select sum(a.amount) from public.analytics_payments a
                     where a.vehicle_id = v.id and a.day >= greatest(today - 89, coalesce(p.purchase_date, today - 89))), 0)
          + coalesce((select sum(m.amount) from public.vehicle_manual_revenues m
                       where m.vehicle_id = v.id and m.received_on >= greatest(today - 89, coalesce(p.purchase_date, today - 89))), 0))::numeric,
         coalesce((select sum(m.cost) from public.analytics_maintenance m
                    where m.vehicle_id = v.id and m.day >= greatest(today - 89, coalesce(p.purchase_date, today - 89))), 0)::numeric,
         coalesce((select sum(m.amount) from public.vehicle_manual_revenues m
                    where m.vehicle_id = v.id and (p.purchase_date is null or m.received_on >= p.purchase_date)), 0)::numeric
  from public.vehicles v
  left join public.vehicle_purchases p on p.vehicle_id = v.id
  where v.owner_type <> 'partner'
  order by v.make, v.model, v.registration_number;
end;
$$;
revoke all on function public.fleet_profitability() from public, anon;
grant execute on function public.fleet_profitability() to authenticated;

commit;
