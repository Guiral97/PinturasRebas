-- =====================================================================
--  20. Unificar productos duplicados y conciliar sus existencias
--  Ejecutar DESPUÉS de 19, completo, UNA vez, en el SQL Editor del
--  proyecto de la TIENDA (con la caja cerrada o sin ventas en curso).
--
--  Qué hace (según la revisión del catálogo publicado del 24/12/2026):
--   * Duplicados: pasa las existencias al producto que queda (con un
--     ajuste que sale de uno y entra en el otro) y desactiva el repetido.
--   * Productos repartidos: mueve las presentaciones a un solo producto
--     (conservan existencias, ventas, precio y código de barras).
--   * Junta marcas y categorías escritas de dos formas y corrige nombres.
--  No borra productos ni ventas. Si algún id no corresponde al nombre
--  esperado, se detiene y no cambia NADA. Repetirlo no duplica ajustes.
--  Al final muestra un informe con lo hecho y lo que hay que revisar.
--  No incluye los "probables" (aluminio, catalizador, vinilo total,
--  ratchet P334): primero hay que confirmarlos en la estantería.
-- =====================================================================

begin;

drop table if exists informe_unificacion;
create temp table informe_unificacion (
  n        int generated always as identity,
  accion   text,
  producto text,
  detalle  text
);

-- Se detiene si el id no es el producto que se cree
create or replace function pg_temp.comprobar(p_id bigint, p_patron text)
returns void language plpgsql as $$
declare v text;
begin
  select nombre into v from public.productos where id = p_id;
  if v is null or v !~* p_patron then
    raise exception 'El producto % es "%" y se esperaba "%". No se cambió nada (¿proyecto equivocado?).',
      p_id, coalesce(v, 'no existe'), p_patron;
  end if;
end $$;

create or replace function pg_temp.existencias(p_pres bigint)
returns numeric language sql as $$
  select coalesce((select stock from public.v_catalogo where id = p_pres), 0)
$$;

-- Une la presentación de un producto repetido con la del que queda
create or replace function pg_temp.unir(p_origen bigint, p_nombre_origen text, p_destino bigint, p_pres_destino text)
returns void language plpgsql as $$
declare
  o record; d record; po record; pd record;
  v_mov numeric; v_antes_o numeric; v_antes_d numeric;
  v_pres_entra bigint; v_cant_entra numeric; v_n int; v_extra text := '';
begin
  select * into po from public.productos where id = p_origen;
  if po.id is not null and not po.activo then return; end if;   -- ya se unificó
  perform pg_temp.comprobar(p_origen, p_nombre_origen);
  select * into pd from public.productos where id = p_destino;

  select count(*) into v_n from public.presentaciones where producto_id = p_origen and activo;
  -- Con varias presentaciones activas, se toma la que se llama igual que la de destino
  select * into o from public.presentaciones
   where producto_id = p_origen and activo and (v_n = 1 or lower(trim(nombre)) = lower(p_pres_destino));
  if o.id is null then
    raise exception 'No se identificó la presentación de "%" (%). No se cambió nada.', po.nombre, p_origen;
  end if;
  select * into d from public.presentaciones where producto_id = p_destino and lower(trim(nombre)) = lower(p_pres_destino) and activo;
  if d.id is null then
    raise exception '"%" no tiene la presentación "%". No se cambió nada.', pd.nombre, p_pres_destino;
  end if;

  v_antes_o := pg_temp.existencias(o.id);
  v_antes_d := pg_temp.existencias(d.id);
  select coalesce(sum(cantidad), 0) into v_mov
    from public.movimientos_inventario where presentacion_id = o.id;

  if v_mov <> 0 then
    insert into public.movimientos_inventario (presentacion_id, tipo, cantidad, nota)
    values (o.id, 'ajuste', -v_mov, format('Unificación de duplicados: pasa a "%s" %s', pd.nombre, d.nombre));
    -- Si el destino es una parte, la mercancía entra a la presentación completa
    if d.madre_id is null then
      v_pres_entra := d.id; v_cant_entra := v_mov;
    else
      v_pres_entra := d.madre_id; v_cant_entra := round(v_mov * d.fraccion, 2);
    end if;
    if v_cant_entra <> 0 then
      insert into public.movimientos_inventario (presentacion_id, tipo, cantidad, nota)
      values (v_pres_entra, 'ajuste', v_cant_entra, format('Unificación de duplicados: viene de "%s"', po.nombre));
    end if;
  end if;

  if o.codigo_barras is not null and d.codigo_barras is null then
    update public.presentaciones set codigo_barras = null where id = o.id;
    update public.presentaciones set codigo_barras = o.codigo_barras where id = d.id;
    v_extra := '. El código de barras pasó al que queda';
  elsif o.codigo_barras is not null then
    v_extra := format('. OJO: las etiquetas con el código %s ya no se leen; reetiquetar', o.codigo_barras);
  end if;

  update public.pedido_detalle set presentacion_id = d.id
   where presentacion_id = o.id
     and pedido_id in (select id from public.pedidos where estado in ('pendiente', 'confirmado'));
  if to_regclass('public.cotizacion_detalle') is not null then
    execute 'select count(*) from public.cotizacion_detalle where presentacion_id = $1' into v_n using o.id;
    if v_n > 0 then v_extra := v_extra || format('. Aparece en %s línea(s) de cotizaciones: revisarlas antes de convertirlas', v_n); end if;
  end if;
  if to_regclass('public.mezclas') is not null then
    execute 'select count(*) from public.mezclas where presentacion_id = $1 or catalizador_id = $1' into v_n using o.id;
    if v_n > 0 then v_extra := v_extra || '. Tenía una mezcla configurada: revisarla en Inventario > Mezclas'; end if;
  end if;

  update public.productos set imagen = po.imagen where id = p_destino and imagen is null;
  update public.presentaciones set activo = false where producto_id = p_origen and id = o.id;
  if not exists (select 1 from public.presentaciones where producto_id = p_origen and activo) then
    update public.productos set activo = false, publicado = false where id = p_origen;
  end if;

  insert into informe_unificacion (accion, producto, detalle) values (
    'CONTAR en estantería',
    pd.nombre || ' · ' || d.nombre,
    format('Unido "%s". Existencias: tenía %s, el repetido %s, quedan %s. Precio que queda %s; el repetido tenía %s%s',
      po.nombre, v_antes_d, v_antes_o, pg_temp.existencias(d.id), d.precio_venta, o.precio_venta, v_extra));
end $$;

-- Pasa la única presentación de un producto a otro, con su nombre nuevo
create or replace function pg_temp.mover(p_origen bigint, p_nombre_origen text, p_destino bigint, p_nombre_pres text)
returns void language plpgsql as $$
declare po record; pd record; v_pres bigint; v_n int;
begin
  select * into po from public.productos where id = p_origen;
  if po.id is not null and not po.activo then return; end if;
  perform pg_temp.comprobar(p_origen, p_nombre_origen);
  select * into pd from public.productos where id = p_destino;

  select count(*), min(id) into v_n, v_pres from public.presentaciones where producto_id = p_origen and activo;
  if v_n <> 1 or exists (select 1 from public.presentaciones
                          where producto_id = p_origen and (madre_id is not null)) then
    raise exception '"%" no tiene una sola presentación simple. No se cambió nada.', po.nombre;
  end if;

  update public.presentaciones set producto_id = p_destino, nombre = p_nombre_pres where id = v_pres;
  update public.productos set imagen = po.imagen where id = p_destino and imagen is null;
  update public.productos set activo = false, publicado = false where id = p_origen;
  if to_regclass('public.liquidos') is not null then
    execute 'update public.liquidos set producto_id = $1 where producto_id = $2
             and not exists (select 1 from public.liquidos where producto_id = $1)' using p_destino, p_origen;
  end if;

  insert into informe_unificacion (accion, producto, detalle) values (
    'Listo', pd.nombre || ' · ' || p_nombre_pres,
    format('Antes era el producto aparte "%s". Existencias: %s', po.nombre, pg_temp.existencias(v_pres)));
end $$;

-- Prepara el producto que recibe: nombre general y nombre de su presentación
create or replace function pg_temp.preparar(p_id bigint, p_patron text, p_nombre text, p_pres_actual text, p_pres_nueva text)
returns void language plpgsql as $$
begin
  if not exists (select 1 from public.productos where id = p_id and nombre = p_nombre) then
    perform pg_temp.comprobar(p_id, p_patron);
  end if;
  update public.productos set nombre = p_nombre where id = p_id;
  if p_pres_nueva is not null then
    update public.presentaciones set nombre = p_pres_nueva
     where producto_id = p_id and lower(nombre) = lower(p_pres_actual);
  end if;
end $$;

do $$
declare v_brocas bigint;
begin
  if (select count(*) from public.productos) = 0 then
    raise exception 'No hay productos: revisa que sea el proyecto de la tienda';
  end if;

  -- ---------- Duplicados ----------
  perform pg_temp.unir(31,  'RATCHET +XR24',       355, 'UNIDAD');
  perform pg_temp.preparar(306, '^BROCA HSS', 'BROCA HSS INCOLMA', null, null);
  perform pg_temp.unir(231, 'BROCA HSS INCOLMA',   306, '11/32"');
  perform pg_temp.unir(232, 'BROCA HSS INCOLMA',   306, '13/64"');
  perform pg_temp.unir(233, 'BROCA HSS INCOLMA',   306, '17/64"');
  select id into v_brocas from public.categorias where nombre = 'BROCAS';
  update public.productos set categoria_id = coalesce(v_brocas, categoria_id) where id = 306;
  perform pg_temp.unir(207, 'TIPO 2 VINILO',       206, 'CUÑETE');
  perform pg_temp.unir(439, 'THINNER EXTRA POR',   209, '1/10 de GALON');
  perform pg_temp.unir(441, 'AJUSTADOR UNIVERSAL', 210, '1/10 de GALON');

  -- ---------- Un producto, varias presentaciones ----------
  perform pg_temp.preparar(204, 'TIPO 1', 'VINILO TIPO 1', 'CUÑETE', 'CUÑETE');
  perform pg_temp.mover(205, 'TIPO 1 BALDE', 204, 'BALDE');

  perform pg_temp.preparar(208, 'TIPO 2', 'VINILO TIPO 2', 'BALDE', 'BALDE');
  perform pg_temp.mover(206, 'TIPO 2', 208, 'CUÑETE');

  perform pg_temp.preparar(341, 'PREMIER +AMARILLO', 'PREMIER AMARILLO', 'GALON', 'GALON');
  perform pg_temp.mover(370, 'premier amarillo', 341, '1/4 de GALON');

  perform pg_temp.preparar(454, 'MASILLA P1500', 'MASILLA P1500', 'GALON', 'GALON');
  perform pg_temp.mover(453, 'MASILLA P1500', 454, '1/4 de GALON');

  perform pg_temp.preparar(59, 'DESENGRASANTE', 'DESENGRASANTE', 'Unidad', '1000 ml');
  perform pg_temp.mover(48,  'DESENGRASANTE', 59, '500 ml');
  perform pg_temp.mover(369, 'DESENGRASANTE', 59, '4000 ml');
  perform pg_temp.mover(60,  'DESENGRASANTE', 59, 'Cuñete 20000 ml');

  perform pg_temp.preparar(194, 'CAPRI BLANCO', 'CAPRI BLANCO', 'CUÑETE', 'CUÑETE 5 galones');
  perform pg_temp.mover(195, 'CAPRI BLANCO', 194, 'BALDE 2.5 galones');

  perform pg_temp.preparar(47, 'CONECTOR RESORTE', 'CONECTOR RESORTE CAPUCHON 596-05', 'Unidad', 'Unidad');
  perform pg_temp.mover(46, 'CAJA CONECTOR', 47, 'Caja');

  perform pg_temp.preparar(373, 'ImperMur', 'ImperMur', 'Unidad', '4 kg');
  perform pg_temp.mover(374, 'ImperMur', 373, '2 kg');

  perform pg_temp.preparar(221, 'CEMENTO PL285', 'CEMENTO PL285', 'UNIDAD', '375 ml');
  perform pg_temp.mover(222, 'CEMENTO PL285', 221, '750 ml');

  perform pg_temp.preparar(393, 'VENENO PARA CUCARACHAS', 'VENENO PARA CUCARACHAS', 'UNIDAD', '50 g');
  perform pg_temp.mover(394, 'VENENO PARA CUCARACHAS', 393, '90 g');
end $$;

-- ---------- Marcas y categorías escritas de dos formas ----------
do $$
declare r record; v_de bigint; v_a bigint;
begin
  for r in select * from (values ('orluz', 'ORLUZ'), ('Sapolin', 'SAPOLIN')) t(de, a) loop
    select id into v_de from public.marcas where nombre = r.de;
    select id into v_a  from public.marcas where nombre = r.a;
    if v_de is not null and v_a is not null then
      update public.productos set marca_id = v_a where marca_id = v_de;
      delete from public.marcas where id = v_de;
      insert into informe_unificacion (accion, producto, detalle) values ('Listo', 'Marca ' || r.a, 'Se unió "' || r.de || '"');
    end if;
  end loop;
  for r in select * from (values ('TORNILLO', 'Tornillos'), ('Cintas', 'Cinta y enmascarado')) t(de, a) loop
    select id into v_de from public.categorias where nombre = r.de;
    select id into v_a  from public.categorias where nombre = r.a;
    if v_de is not null and v_a is not null then
      update public.productos set categoria_id = v_a where categoria_id = v_de;
      delete from public.categorias where id = v_de;
      insert into informe_unificacion (accion, producto, detalle) values ('Listo', 'Categoría ' || r.a, 'Se unió "' || r.de || '"');
    end if;
  end loop;
end $$;

-- ---------- Nombres mal escritos ----------
update public.productos set nombre = replace(nombre, 'TORNILO ', 'TORNILLO ') where id = 76;
update public.productos set nombre = replace(nombre, 'HEXAFONAL', 'HEXAGONAL') where id = 119;
update public.productos set nombre = replace(nombre, 'HEXAGOL ', 'HEXAGONAL ') where id = 113;
update public.productos set nombre = replace(nombre, 'BRLLANTE', 'BRILLANTE') where id = 200;

-- ---------- Conciliación: nombres que aún se repiten (incluye los no publicados) ----------
insert into informe_unificacion (accion, producto, detalle)
select 'REVISAR posible repetido', min(p.nombre),
       'Productos ' || string_agg('#' || p.id || ' ' || p.nombre || ' (' || coalesce(m.nombre, 'sin marca') || ')', ' / ' order by p.id)
  from public.productos p
  left join public.marcas m on m.id = p.marca_id
 where p.activo
 group by regexp_replace(translate(lower(p.nombre), 'áéíóú', 'aeiou'), '[^a-z0-9ñ/]', '', 'g'),
          coalesce(lower(m.nombre), '')
having count(*) > 1;

-- ---------- Conciliación: existencias negativas ----------
insert into informe_unificacion (accion, producto, detalle)
select 'REVISAR existencias negativas', etiqueta, 'Existencias: ' || stock
  from public.v_catalogo
 where activo and stock < 0;

commit;

select accion, producto, detalle from informe_unificacion order by accion, n;
