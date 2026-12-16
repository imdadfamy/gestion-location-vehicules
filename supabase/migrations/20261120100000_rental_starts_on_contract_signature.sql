-- Une location est « en cours » dès la signature du contrat (docs/business-rules.md, « Départ de la location : dès la signature du contrat »).
--
-- * `evaluate_rental_status` : contrat signé ⇒ location « en cours » ; l'inspection de départ n'est plus une condition.
-- * `enforce_inspection_integrity` : l'inspection de départ reste possible tant que la location n'est ni terminée ni annulée
--   (elle était refusée dès que la location n'était plus « en attente », donc dès la signature).
-- * `client_create_inspection` : même assouplissement côté compte client, et l'inspection de retour n'exige plus celle de départ.
-- Les locations déjà signées mais restées « en attente » ne sont pas modifiées par cette migration.

begin;

CREATE OR REPLACE FUNCTION public.evaluate_rental_status(target_rental_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  rental_status text;
  rental_return_date timestamptz;
begin
  select status, return_date into rental_status, rental_return_date
  from public.rentals where id = target_rental_id;

  if rental_status is null or rental_status in ('completed', 'cancelled') then
    return;
  end if;

  if exists (
    select 1 from public.vehicle_inspections
    where rental_id = target_rental_id and inspection_type = 'return'
  ) then
    if coalesce(array_length(public.rental_closure_blockers_internal(target_rental_id), 1), 0) = 0 then
      perform public.set_automatic_rental_status(target_rental_id, 'completed');
    else
      -- Véhicule rentré, clôture en attente : jamais « en retard ».
      perform public.set_automatic_rental_status(target_rental_id, 'active');
    end if;
  elsif rental_status = 'active' and rental_return_date < now() then
    perform public.set_automatic_rental_status(target_rental_id, 'overdue');
  elsif exists (
    select 1 from public.contracts
    where rental_id = target_rental_id and status = 'signed'
  ) then
    -- Contrat signé : la location est partie. L'inspection de départ n'est plus une condition.
    perform public.set_automatic_rental_status(target_rental_id, 'active');
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION public.enforce_inspection_integrity()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  rental_vehicle_id uuid;
  rental_status text;
begin
  select vehicle_id, status into rental_vehicle_id, rental_status
  from public.rentals where id = new.rental_id for key share;

  if rental_vehicle_id is null then
    raise exception 'Rental does not exist' using errcode = '23503';
  end if;
  if new.vehicle_id <> rental_vehicle_id then
    raise exception 'An inspection vehicle must match its rental vehicle' using errcode = '23514';
  end if;
  if new.mileage < 0 then
    raise exception 'Inspection mileage cannot be negative' using errcode = '23514';
  end if;
  if new.inspection_type = 'departure' and rental_status not in ('pending', 'active', 'overdue') then
    raise exception 'A departure inspection requires a rental that is not finished or cancelled' using errcode = '23514';
  end if;
  if new.inspection_type = 'return' and rental_status not in ('active', 'overdue') then
    raise exception 'A return inspection requires an active or overdue rental' using errcode = '23514';
  end if;

  new.created_by := coalesce(auth.uid(), new.created_by);
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.client_create_inspection(target_rental_id uuid, target_inspection_type text, target_mileage integer, target_fuel_level text DEFAULT NULL::text, target_observations text DEFAULT NULL::text, target_damages jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  rental_row public.rentals%rowtype;
  inspection_id uuid;
begin
  if auth.uid() is null or not public.is_client_account() then
    raise exception 'Client account required' using errcode = '42501';
  end if;
  if target_inspection_type not in ('departure', 'return') then
    raise exception 'Inspection type is invalid' using errcode = '23514';
  end if;
  if target_mileage is null or target_mileage < 0 then
    raise exception 'Inspection mileage cannot be negative' using errcode = '23514';
  end if;

  select r.* into rental_row
  from public.rentals r
  join public.clients c on c.id = r.client_id
  where r.id = target_rental_id
    and c.profile_id = auth.uid()
    and exists (select 1 from public.contracts ct where ct.rental_id = r.id and ct.status = 'signed')
  for update of r;
  if rental_row.id is null then
    raise exception 'No signed contract authorizes this inspection' using errcode = '42501';
  end if;
  if exists (select 1 from public.vehicle_inspections where rental_id = rental_row.id and inspection_type = target_inspection_type) then
    raise exception 'This inspection has already been recorded' using errcode = '23505';
  end if;
  if target_inspection_type = 'departure' and rental_row.status not in ('pending', 'active', 'overdue') then
    raise exception 'The departure inspection is no longer available for this rental' using errcode = '23514';
  end if;
  if target_inspection_type = 'return' then
    if rental_row.status not in ('active', 'overdue') then
      raise exception 'The return inspection is not yet available for this rental' using errcode = '23514';
    end if;
  end if;

  insert into public.vehicle_inspections (
    rental_id, vehicle_id, inspection_type, inspection_date, mileage,
    fuel_level, observations, damages, created_by
  ) values (
    rental_row.id, rental_row.vehicle_id, target_inspection_type, now(), target_mileage,
    nullif(trim(target_fuel_level), ''), nullif(trim(target_observations), ''),
    coalesce(target_damages, '[]'::jsonb), auth.uid()
  ) returning id into inspection_id;

  return jsonb_build_object('id', inspection_id, 'rental_id', rental_row.id, 'inspection_type', target_inspection_type);
end;
$function$;

commit;
