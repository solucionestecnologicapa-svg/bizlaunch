-- =====================================================================
-- BizLaunch v12 · Auditoría de seguridad (las 14 pruebas)
--  · Límite de intentos por visitante (fuerza bruta, spam y adivinar códigos).
--  · El precio del plan y el cupón se calculan en el servidor al registrarse.
--  · Cupones de un solo uso por negocio y con tope opcional de usos.
--  · El administrador se reconoce por su ID de usuario, no solo por el correo.
--  · Se quitan permisos que la web nunca usa.
-- Se puede ejecutar más de una vez.
-- =====================================================================

-- ---------- 1. Límite de intentos (prueba 9) ----------
create table if not exists public.bl_limites (
  clave  text not null,
  huella text not null,
  creado timestamptz not null default now()
);
create index if not exists bl_limites_idx on public.bl_limites (clave, huella, creado);
alter table public.bl_limites enable row level security;
revoke all on public.bl_limites from anon, authenticated;

-- Cuenta un intento del visitante (por su IP) y lo frena si pasa del máximo.
create or replace function public.bl_limite(p_clave text, p_max int, p_ventana interval)
returns void language plpgsql security definer set search_path = public as $$
declare hdr json; ip text; h text; n int;
begin
  begin hdr := current_setting('request.headers', true)::json; exception when others then hdr := null; end;
  ip := trim(split_part(coalesce(hdr->>'cf-connecting-ip', hdr->>'x-real-ip', hdr->>'x-forwarded-for', ''), ',', 1));
  if ip = '' then return; end if;                -- llamadas internas (cron, triggers del sistema)
  h := md5(ip);
  select count(*) into n from public.bl_limites where clave = p_clave and huella = h and creado > now() - p_ventana;
  if n >= p_max then
    raise exception 'Demasiados intentos seguidos. Espera unos minutos e inténtalo de nuevo.' using errcode = 'P0001';
  end if;
  insert into public.bl_limites(clave, huella) values (p_clave, h);
  if random() < 0.02 then delete from public.bl_limites where creado < now() - interval '2 days'; end if;
end $$;
revoke execute on function public.bl_limite(text, int, interval) from public, anon, authenticated;

-- Funciones públicas que se pueden usar para adivinar o hacer spam
create or replace function public.validar_cupon(p_code text) returns integer
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public.bl_limite('cupon', 8, interval '15 minutes');
  return (select pct from public.cupones where code = upper(trim(p_code)) and activo
          and (max_usos is null or usos < max_usos));
end $$;

create or replace function public.email_registrado(p_email text) returns boolean
language plpgsql volatile security definer set search_path = public as $$
begin
  perform public.bl_limite('email', 15, interval '15 minutes');
  return exists(select 1 from public.negocios where lower(email) = lower(trim(p_email)));
end $$;

-- seguimiento: se envuelve la versión original para no repetir su lógica
do $$ begin
  if not exists (select 1 from pg_proc where proname = 'seguimiento_base') then
    alter function public.seguimiento(text) rename to seguimiento_base;
  end if;
end $$;
revoke execute on function public.seguimiento_base(text) from public, anon, authenticated;
create or replace function public.seguimiento(p_codigo text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.bl_limite('seguimiento', 40, interval '15 minutes');
  return public.seguimiento_base(p_codigo);
end $$;
grant execute on function public.seguimiento(text) to anon, authenticated;

-- Pedidos y reservas: además del tope por teléfono, un tope por visitante
do $$ begin
  if not exists (select 1 from pg_proc where proname = 'crear_pedido_base') then
    alter function public.crear_pedido(text, text, text, jsonb, text, text, text, text) rename to crear_pedido_base;
  end if;
  if not exists (select 1 from pg_proc where proname = 'crear_cita_base') then
    alter function public.crear_cita(text, text, text, text, date, text, integer, text) rename to crear_cita_base;
  end if;
end $$;
revoke execute on function public.crear_pedido_base(text, text, text, jsonb, text, text, text, text) from public, anon, authenticated;
revoke execute on function public.crear_cita_base(text, text, text, text, date, text, integer, text) from public, anon, authenticated;

create or replace function public.crear_pedido(p_id text, p_cliente text, p_telefono text, p_items jsonb, p_modo text,
  p_direccion text, p_ubicacion text, p_nota text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.bl_limite('pedido', 8, interval '30 minutes');
  return public.crear_pedido_base(p_id, p_cliente, p_telefono, p_items, p_modo, p_direccion, p_ubicacion, p_nota);
end $$;
grant execute on function public.crear_pedido(text, text, text, jsonb, text, text, text, text) to anon, authenticated;

create or replace function public.crear_cita(p_id text, p_cliente text, p_telefono text, p_servicio text, p_fecha date,
  p_hora text, p_personas integer, p_nota text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.bl_limite('cita', 8, interval '30 minutes');
  return public.crear_cita_base(p_id, p_cliente, p_telefono, p_servicio, p_fecha, p_hora, p_personas, p_nota);
end $$;
grant execute on function public.crear_cita(text, text, text, text, date, text, integer, text) to anon, authenticated;

-- Reseñas y registros de negocios llegan directo a la tabla: se frenan con un trigger
create or replace function public.bl_limite_resena() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then perform public.bl_limite('resena', 4, interval '1 hour'); end if;
  return new;
end $$;
drop trigger if exists bl_limite_resena on public.resenas;
create trigger bl_limite_resena before insert on public.resenas for each row execute function public.bl_limite_resena();

-- ---------- 2. Roles fijados en el servidor (prueba 8) ----------
-- Solo es administrador TU usuario (por su ID), con su correo verificado.
create or replace function public.is_admin() returns boolean
language sql stable set search_path = public as $$
  select coalesce(auth.uid() = '0f5ad84e-6194-4048-abea-948ac19fb126'::uuid, false)
     and coalesce(lower(auth.jwt() ->> 'email'), '') = 'bizlaunchbyroosevelt@gmail.com'
$$;

-- ---------- 3. Precio y cupón calculados en el servidor (pruebas 4 y 7) ----------
alter table public.cupones add column if not exists max_usos integer;   -- vacío = sin tope

create or replace function public.bl_precio_registro() returns trigger
language plpgsql security definer set search_path = public as $$
declare site jsonb; base numeric; promo jsonb; ppct int := 0; cpct int; v_code text; pct int;
begin
  if public.is_admin() then return new; end if;              -- el administrador puede poner precios especiales
  perform public.bl_limite('registro', 5, interval '1 hour');
  select value into site from public.ajustes where key = 'site';
  if new.plan = 'gratis' then
    new.plan_p := 0;
    new.payment := jsonb_build_object('method', 'gratis', 'label', 'Gratis');
    return new;
  end if;
  base := coalesce((site->'precios'->>new.plan)::numeric,
                   case new.plan when 'basico' then 50 when 'pro' then 90 when 'premium' then 130 end);
  promo := coalesce(site->'promo', '{}'::jsonb);
  if coalesce((promo->>'active')::boolean, false) and coalesce((promo->>'pct')::int, 0) > 0
     and (nullif(promo->>'starts_at', '') is null or now() >= (promo->>'starts_at')::timestamptz)
     and (case when nullif(promo->>'ends_at', '') is not null then now() <= (promo->>'ends_at')::timestamptz
               when nullif(promo->>'until', '') is not null then (now() at time zone 'America/Panama')::date <= (promo->>'until')::date
               else true end)
  then ppct := (promo->>'pct')::int; end if;
  v_code := upper(trim(coalesce(new.payment->>'coupon', '')));
  cpct := 0;
  if v_code <> '' then
    select c.pct into cpct from public.cupones c
     where c.code = v_code and c.activo and (c.max_usos is null or c.usos < c.max_usos);
    -- un mismo correo no puede canjear el mismo cupón dos veces
    if cpct is null or exists (select 1 from public.negocios n
                               where lower(n.email) = lower(new.email) and upper(coalesce(n.payment->>'coupon', '')) = v_code) then
      cpct := 0;
    end if;
  end if;
  if cpct <= ppct then v_code := ''; end if;
  pct := greatest(ppct, cpct);
  new.plan_n := case new.plan when 'basico' then 'Básico' when 'pro' then 'Pro' when 'premium' then 'Premium' end;
  new.plan_p := round(base * (1 - pct / 100.0));
  new.payment := coalesce(new.payment, '{}'::jsonb) || jsonb_build_object('base', base, 'pct', pct, 'coupon', v_code);
  return new;
end $$;
drop trigger if exists bl_precio_registro on public.negocios;
create trigger bl_precio_registro before insert on public.negocios for each row execute function public.bl_precio_registro();

-- El contador de usos respeta el tope
create or replace function public.contar_uso_cupon() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.payment ->> 'coupon', '') <> '' then
    update public.cupones set usos = usos + 1 where code = upper(new.payment ->> 'coupon');
  end if;
  return new;
end $$;

-- ---------- 4. Menos permisos (principio de mínimo privilegio) ----------
revoke truncate, trigger, references on all tables in schema public from anon, authenticated;
revoke execute on function public.bl_aviso_pedido() from public, anon, authenticated;
revoke execute on function public.bl_aviso_cita() from public, anon, authenticated;
revoke execute on function public.bl_limite_resena() from public, anon, authenticated;
revoke execute on function public.bl_precio_registro() from public, anon, authenticated;
revoke execute on function public.contar_uso_cupon() from public, anon, authenticated;
-- Columna antigua sin uso (siempre vacía): nunca se guardan contraseñas de los dueños
alter table public.negocios drop column if exists password;
