-- ============================================================
-- 0002 | Activos (tracto/portacontenedor) + libro de lecturas
-- ============================================================
create type tipo_activo    as enum ('tracto','portacontenedor','otro');
create type tipo_medidor   as enum ('horometro','odometro');
create type fuente_lectura as enum ('manual','csv_logistica','csv_flota','telematica','otro');
create type clase_lectura  as enum ('normal','correccion','reemplazo');
create type estado_lectura as enum ('aplicada','historica','retenida','anulada');

-- ---------- 1. Renombrar el núcleo ----------
do $$ begin
  if exists (select 1 from information_schema.tables
             where table_schema='public' and table_name='camiones') then
    alter table public.camiones rename to activos;
    alter table public.movimientos rename column camion_id to activo_id;
  end if;
end $$;

alter table public.activos
  add column tipo_activo       tipo_activo  not null default 'tracto',
  add column medidor_principal tipo_medidor not null default 'horometro',
  add column horometro_base    numeric(10,1) not null default 0,
  add column odometro_base     numeric(10,1) not null default 0,
  add column horometro_fecha   timestamptz,
  add column odometro_fecha    timestamptz,
  add column horometro_fuente  fuente_lectura,
  add column odometro_fuente   fuente_lectura;

alter table public.activos alter column marca drop not null;
alter table public.activos alter column modelo drop not null;

-- Placa normalizada: llave de cruce con el CSV de logística (ABC-123 = abc123)
alter table public.activos add column placa_norm text
  generated always as (upper(regexp_replace(coalesce(placa,''),'[^A-Za-z0-9]','','g'))) stored;
create unique index uq_activos_placa_norm on public.activos(placa_norm) where placa is not null;

-- ---------- 2. Parámetros de verosimilitud (editables sin tocar código) ----------
create table public.parametros (
  clave text primary key, valor text not null, descripcion text
);
insert into public.parametros values
  ('salto_max_horometro_por_dia','24',  'Horas máximas verosímiles por día'),
  ('salto_max_km_por_dia','1500',       'Km máximos verosímiles por día');

alter table public.parametros enable row level security;
create policy parametros_leer on public.parametros for select to authenticated using (true);
create policy parametros_admin on public.parametros for all to authenticated
  using (public.es_admin()) with check (public.es_admin());

-- ---------- 3. Libro de lecturas (append-only, es la fuente de verdad) ----------
create table public.lecturas_medidor (
  id             uuid primary key default gen_random_uuid(),
  activo_id      uuid not null references public.activos(id) on delete restrict,
  medidor        tipo_medidor not null,
  valor          numeric(10,1) not null check (valor >= 0),
  base           numeric(10,1) not null default 0,
  valor_total    numeric(12,1) generated always as (valor + base) stored,
  fecha_lectura  timestamptz not null default now(),
  fuente         fuente_lectura not null default 'manual',
  clase          clase_lectura  not null default 'normal',
  estado         estado_lectura not null default 'historica',
  motivo         text,
  movimiento_id  uuid references public.movimientos(id) on delete set null,
  importacion_id uuid,                     -- reservado para el importador CSV (paso 6)
  registrado_por uuid default auth.uid() references public.perfiles(id),
  creado_en      timestamptz not null default now(),
  constraint chk_motivo check (clase = 'normal' or motivo is not null)
);
create index idx_lecturas_activo on public.lecturas_medidor(activo_id, medidor, fecha_lectura desc);
create index idx_lecturas_retenidas on public.lecturas_medidor(activo_id) where estado = 'retenida';

-- ---------- 4. Motor de decisión ----------
create or replace function public.fn_evaluar_lectura()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_actual numeric; v_fecha timestamptz; v_base numeric;
        v_dias numeric; v_salto numeric; v_limite numeric;
begin
  select case when new.medidor='horometro' then horometro_base else odometro_base end,
         case when new.medidor='horometro' then horometro else odometro end,
         case when new.medidor='horometro' then horometro_fecha else odometro_fecha end
    into v_base, v_actual, v_fecha
  from public.activos where id = new.activo_id for update;

  v_actual := coalesce(v_actual, 0);
  v_fecha  := coalesce(v_fecha, new.fecha_lectura - interval '1 day');

  if new.clase = 'normal' then
    new.base := v_base;                       -- la base la pone el sistema, no el usuario
  end if;

  if new.clase in ('correccion','reemplazo') then
    new.estado := 'aplicada';                 -- autorizado por admin, con motivo
  elsif new.valor_total < v_actual then
    if new.fuente = 'manual' and not public.es_admin() then
      raise exception 'Lectura % menor al vigente (%) del %. Verifique o solicite corrección al administrador.',
        new.valor_total, v_actual, new.medidor;
    end if;
    new.estado := 'retenida';
    new.motivo := coalesce(new.motivo||' | ','') ||
                  format('Valor %s menor al vigente %s (posible dato desactualizado)', new.valor_total, v_actual);
  else
    v_dias  := greatest(extract(epoch from (new.fecha_lectura - v_fecha))/86400.0, 0.5);
    v_salto := new.valor_total - v_actual;
    select valor::numeric into v_limite from public.parametros
     where clave = case when new.medidor='horometro' then 'salto_max_horometro_por_dia' else 'salto_max_km_por_dia' end;

    if v_salto > v_limite * v_dias then
      new.estado := 'retenida';
      new.motivo := coalesce(new.motivo||' | ','') ||
                    format('Salto de %s en %s días excede el límite de %s/día', round(v_salto,1), round(v_dias,1), v_limite);
    elsif new.valor_total = v_actual then
      new.estado := 'historica';
    else
      new.estado := 'aplicada';
    end if;
  end if;

  return new;
end $$;
create trigger trg_evaluar_lectura before insert on public.lecturas_medidor
  for each row execute function public.fn_evaluar_lectura();

-- ---------- 5. Aplicar al activo ----------
create or replace function public.fn_post_lectura()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.estado <> 'aplicada' then return new; end if;

  if new.medidor = 'horometro' then
    update public.activos set horometro = new.valor_total, horometro_fecha = new.fecha_lectura,
           horometro_fuente = new.fuente, horometro_base = new.base where id = new.activo_id;
  else
    update public.activos set odometro = new.valor_total, odometro_fecha = new.fecha_lectura,
           odometro_fuente = new.fuente, odometro_base = new.base where id = new.activo_id;
  end if;

  update public.lecturas_medidor set estado = 'historica'
   where activo_id = new.activo_id and medidor = new.medidor
     and estado = 'aplicada' and id <> new.id;

  return new;
end $$;
create trigger trg_post_lectura after insert on public.lecturas_medidor
  for each row execute function public.fn_post_lectura();

-- ---------- 6. Los movimientos alimentan el libro ----------
create or replace function public.fn_aplica_movimiento()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.anulado then return new; end if;

  if new.horometro is not null then
    insert into public.lecturas_medidor(activo_id,medidor,valor,fecha_lectura,fuente,movimiento_id,registrado_por)
    values (new.activo_id,'horometro',new.horometro,new.fecha,'manual',new.id,new.registrado_por);
  end if;
  if new.odometro is not null then
    insert into public.lecturas_medidor(activo_id,medidor,valor,fecha_lectura,fuente,movimiento_id,registrado_por)
    values (new.activo_id,'odometro',new.odometro,new.fecha,'manual',new.id,new.registrado_por);
  end if;
  if new.estado_nuevo is not null then
    update public.activos set estado = new.estado_nuevo where id = new.activo_id;
  end if;
  return new;
end $$;

-- ---------- 7. Corrección y anulación (solo admin) ----------
create or replace function public.fn_recalcular_medidor(p_activo uuid, p_medidor tipo_medidor)
returns void language plpgsql security definer set search_path = public as $$
declare v_total numeric; v_fecha timestamptz; v_fuente fuente_lectura; v_base numeric; v_id uuid;
begin
  if not public.es_admin() then raise exception 'Solo el administrador puede recalcular'; end if;

  select id, valor_total, fecha_lectura, fuente, base into v_id, v_total, v_fecha, v_fuente, v_base
  from public.lecturas_medidor
  where activo_id = p_activo and medidor = p_medidor and estado in ('aplicada','historica')
  order by valor_total desc, fecha_lectura desc limit 1;

  update public.lecturas_medidor set estado='historica'
   where activo_id=p_activo and medidor=p_medidor and estado='aplicada';
  if v_id is not null then
    update public.lecturas_medidor set estado='aplicada' where id = v_id;
  end if;

  if p_medidor='horometro' then
    update public.activos set horometro=coalesce(v_total,0), horometro_fecha=v_fecha,
           horometro_fuente=v_fuente, horometro_base=coalesce(v_base,0) where id=p_activo;
  else
    update public.activos set odometro=coalesce(v_total,0), odometro_fecha=v_fecha,
           odometro_fuente=v_fuente, odometro_base=coalesce(v_base,0) where id=p_activo;
  end if;
end $$;

create or replace function public.fn_anular_lectura(p_lectura uuid, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare v_act uuid; v_med tipo_medidor;
begin
  if not public.es_admin() then raise exception 'Solo el administrador puede anular'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Debe indicar el motivo'; end if;
  select activo_id, medidor into v_act, v_med from public.lecturas_medidor where id = p_lectura;
  update public.lecturas_medidor set estado='anulada', motivo=p_motivo where id = p_lectura;
  perform public.fn_recalcular_medidor(v_act, v_med);
end $$;

-- ---------- 8. Seguridad ----------
alter table public.lecturas_medidor enable row level security;
create policy lecturas_leer on public.lecturas_medidor for select to authenticated using (true);
create policy lecturas_crear on public.lecturas_medidor for insert to authenticated
  with check (public.mi_rol() in ('admin','planificador','supervisor','tecnico')
              and registrado_por = auth.uid()
              and (clase = 'normal' or public.es_admin()));
create policy lecturas_editar on public.lecturas_medidor for update to authenticated
  using (public.es_admin()) with check (public.es_admin());
-- Sin política de DELETE: el libro es append-only, nada se borra.

create trigger trg_aud_lecturas after insert or update or delete on public.lecturas_medidor
  for each row execute function public.fn_auditar();

-- ---------- 9. Cola de revisión ----------
create or replace view public.v_lecturas_retenidas as
select l.id, a.codigo_interno, a.placa, a.tipo_activo, l.medidor, l.valor_total,
       l.fecha_lectura, l.fuente, l.motivo,
       case when l.medidor='horometro' then a.horometro else a.odometro end as valor_vigente
from public.lecturas_medidor l join public.activos a on a.id = l.activo_id
where l.estado = 'retenida';
