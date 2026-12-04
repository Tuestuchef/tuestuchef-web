-- Presupuestos: combos sin detallar (tallas, colores y género por definir).
--
-- · En un presupuesto se puede cotizar un combo sin especificar sus piezas todavía (components vacío).
-- · Cuenta las piezas definidas en el combo (combo_slots × cantidad) para el descuento al mayor y
--   permite personalizar el combo directo (hasta esas piezas, cobradas o incluidas).
-- · Un combo detallado mantiene las piezas exactas de cada espacio y la personalización por pieza.
-- · Para convertir en pedido, primero se crea una nueva versión (-v2) donde se detallan las piezas
--   (con sus recargos reales). new_quote_version admite también presupuestos aceptados aún no
--   convertidos.

create or replace function public.quote_apply_base(p_quote_id uuid, p_payload jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_quote public.quotes;
  v_is_management boolean := public.has_role(array['owner', 'admin']::public.app_role[]);
  v_max_percent numeric;
  v_customer public.customers;
  v_currencies public.quote_currencies := coalesce(p_payload ->> 'currencies', 'usd')::public.quote_currencies;
  v_use_usd boolean;
  v_use_ves boolean;
  v_usd_method public.payment_methods;
  v_ves_method public.payment_methods;
  v_rate public.exchange_rates;
  v_ves_rate numeric;
  v_valid_until date;
  v_settings public.quote_settings;
  v_item jsonb;
  v_component jsonb;
  v_custom jsonb;
  v_variant public.product_variants;
  v_product public.products;
  v_qty numeric;
  v_line_discount numeric;
  v_usd_price numeric;
  v_ves_price numeric;
  v_position integer := 0;
  v_item_id uuid;
  v_pieces numeric := 0;
  v_usd_products numeric := 0;
  v_ves_products numeric := 0;
  v_usd_line_disc numeric := 0;
  v_ves_line_disc numeric := 0;
  v_type public.customization_types;
  -- Todas las piezas personalizadas por tipo (para el mínimo) y lo que devuelve cada una.
  v_all_totals jsonb := '{}';
  v_added jsonb;
  v_comp_custom jsonb;
  v_type_totals jsonb := '{}';
  v_custom_qty numeric;
  v_custom_total numeric := 0;
  v_percent numeric;
  v_volume_percent numeric;
  v_def record;
  v_given numeric;
  v_has_components boolean;
  v_combo_pieces numeric;
  v_discount_type public.discount_type := nullif(p_payload ->> 'discount_type', '')::public.discount_type;
  v_discount_value numeric := nullif(p_payload ->> 'discount_value', '')::numeric;
  v_discount_reason text := nullif(trim(p_payload ->> 'discount_reason'), '');
  v_usd jsonb;
  v_ves jsonb;
begin
  select * into v_quote from public.quotes where id = p_quote_id for update;
  if v_quote.status <> 'draft' then
    raise exception 'El presupuesto % ya no es un borrador: para cambiarlo crea una versión nueva.', v_quote.code;
  end if;
  select * into v_settings from public.quote_settings;
  select staff_max_discount_percent into v_max_percent from public.sales_settings;

  -- Cliente: el enlazado manda (con sus datos actuales); si no, basta con un nombre.
  if nullif(p_payload ->> 'customer_id', '') is not null then
    select * into v_customer from public.customers where id = (p_payload ->> 'customer_id')::uuid;
    if not found or not v_customer.is_active then
      raise exception 'El cliente no existe o está inactivo.';
    end if;
    if v_customer.blocked_at is not null then
      raise exception 'Cliente bloqueado: no puede recibir presupuestos. Motivo: %', coalesce(v_customer.blocked_reason, '—');
    end if;
    update public.quotes set
      customer_id = v_customer.id,
      customer_kind = v_customer.kind,
      customer_name = left(trim(concat_ws(' ', v_customer.first_name, v_customer.last_name)), 150),
      customer_legal_name = v_customer.legal_name,
      customer_tax_id = v_customer.tax_id,
      customer_phone = v_customer.phone,
      customer_email = v_customer.email,
      customer_address = v_customer.address,
      customer_contact_person = v_customer.contact_person
    where id = p_quote_id;
  else
    if coalesce(trim(p_payload #>> '{customer,name}'), '') = '' then
      raise exception 'Escribe el nombre del cliente.';
    end if;
    update public.quotes set
      customer_id = null,
      customer_kind = coalesce(nullif(p_payload #>> '{customer,kind}', ''), 'person')::public.customer_kind,
      customer_name = left(trim(p_payload #>> '{customer,name}'), 150),
      customer_legal_name = nullif(trim(p_payload #>> '{customer,legal_name}'), ''),
      customer_tax_id = nullif(trim(p_payload #>> '{customer,tax_id}'), ''),
      customer_phone = nullif(trim(p_payload #>> '{customer,phone}'), ''),
      customer_email = nullif(trim(p_payload #>> '{customer,email}'), ''),
      customer_address = nullif(trim(p_payload #>> '{customer,address}'), ''),
      customer_contact_person = nullif(trim(p_payload #>> '{customer,contact_person}'), '')
    where id = p_quote_id;
  end if;

  -- Listas de precios de las monedas que se muestran.
  v_use_usd := v_currencies in ('usd', 'both');
  v_use_ves := v_currencies in ('ves', 'both');
  if v_use_usd then
    select * into v_usd_method from public.payment_methods where id = nullif(p_payload ->> 'usd_price_method_id', '')::uuid;
    if v_usd_method.id is null or not v_usd_method.is_active or v_usd_method.rate_kind <> 'none' then
      raise exception 'Elige la lista de precios en USD (un método activo que cobra en divisas).';
    end if;
  end if;
  if v_use_ves then
    select * into v_ves_method from public.payment_methods where id = nullif(p_payload ->> 'ves_price_method_id', '')::uuid;
    if v_ves_method.id is null or not v_ves_method.is_active or v_ves_method.rate_kind = 'none' then
      raise exception 'Elige la lista de precios en Bs (un método activo que cobra en Bs).';
    end if;
    -- La tasa de hoy (la fecha del presupuesto se actualiza al guardar el borrador).
    v_rate := public.require_exchange_rate_for_date(public.caracas_today());
    -- Cliente que paga sus Bs a tasa euro (su acuerdo): el presupuesto en Bs también.
    v_ves_rate := case
      when v_ves_method.rate_kind = 'bcv_eur'
        or public.customer_ves_rate_kind(nullif(p_payload ->> 'customer_id', '')::uuid) = 'bcv_eur' then v_rate.bcv_eur
      else v_rate.bcv_usd
    end;
  else
    v_rate := public.exchange_rate_for_date(public.caracas_today());
  end if;

  v_valid_until := coalesce(nullif(p_payload ->> 'valid_until', '')::date, public.caracas_today() + v_settings.validity_days);
  if v_valid_until < public.caracas_today() then
    raise exception 'La fecha de vencimiento no puede ser pasada.';
  end if;

  if jsonb_typeof(p_payload -> 'items') is distinct from 'array' or jsonb_array_length(p_payload -> 'items') = 0 then
    raise exception 'Agrega al menos un producto.';
  end if;

  delete from public.quote_items where quote_id = p_quote_id;

  for v_item in select * from jsonb_array_elements(p_payload -> 'items') loop
    v_qty := (v_item ->> 'quantity')::numeric;
    if v_qty is null or v_qty <= 0 then
      raise exception 'Cantidad inválida.';
    end if;
    select * into v_variant from public.product_variants where id = (v_item ->> 'variant_id')::uuid;
    if not found then
      raise exception 'Uno de los productos ya no existe.';
    end if;
    select * into v_product from public.products where id = v_variant.product_id;
    if not v_product.is_active or not v_variant.is_active then
      raise exception '"%" (%) está inactivo.', v_product.name, v_variant.sku;
    end if;

    v_line_discount := coalesce(nullif(v_item ->> 'discount_percent', '')::numeric, 0);
    if v_line_discount < 0 or v_line_discount > 100 then
      raise exception 'Descuento inválido en "%".', v_product.name;
    end if;
    if v_line_discount > 0 and not v_is_management and v_line_discount > v_max_percent + 0.0001 then
      raise exception '%', format('El descuento máximo sin owner o admin es %s%% ("%s").', trim_scale(v_max_percent), v_product.name);
    end if;
    if v_line_discount > 0 and v_discount_reason is null then
      raise exception 'Indica el motivo del descuento.';
    end if;

    v_usd_price := 0;
    v_ves_price := 0;
    if v_use_usd then
      v_usd_price := public.variant_price_usd(v_variant.id, v_usd_method.id);
      if v_usd_price is null then
        raise exception '"%" no tiene precio para %. Owner o admin debe cargarlo.', v_product.name, v_usd_method.name;
      end if;
    end if;
    if v_use_ves then
      v_ves_price := public.variant_price_usd(v_variant.id, v_ves_method.id);
      if v_ves_price is null then
        raise exception '"%" no tiene precio para %. Owner o admin debe cargarlo.', v_product.name, v_ves_method.name;
      end if;
    end if;

    if v_product.kind = 'combo' and v_qty <> trunc(v_qty) then
      raise exception 'Los combos van por unidades enteras.';
    end if;

    insert into public.quote_items (
      quote_id, position, kind, variant_id, product_name, sku, gender, color_name, size_name, size_sort, quantity,
      discount_percent, usd_unit_price, ves_unit_price, usd_line_total, ves_line_total
    )
    select
      p_quote_id, v_position, case when v_product.kind = 'combo' then 'combo' else 'product' end::public.quote_item_kind,
      v_variant.id, v_product.name, v_variant.sku, v_variant.gender, c.name, s.name, s.sort_order, v_qty,
      v_line_discount, coalesce(v_usd_price, 0), coalesce(v_ves_price, 0),
      round(coalesce(v_usd_price, 0) * v_qty * (1 - v_line_discount / 100), 2),
      round(coalesce(v_ves_price, 0) * v_qty * (1 - v_line_discount / 100), 2)
    from (select 1) x
    left join public.colors c on c.id = v_variant.color_id
    left join public.sizes s on s.id = v_variant.size_id
    returning id into v_item_id;
    v_position := v_position + 1;

    v_usd_products := v_usd_products + round(coalesce(v_usd_price, 0) * v_qty, 2);
    v_ves_products := v_ves_products + round(coalesce(v_ves_price, 0) * v_qty, 2);
    v_usd_line_disc := v_usd_line_disc + round(coalesce(v_usd_price, 0) * v_qty, 2) - round(coalesce(v_usd_price, 0) * v_qty * (1 - v_line_discount / 100), 2);
    v_ves_line_disc := v_ves_line_disc + round(coalesce(v_ves_price, 0) * v_qty, 2) - round(coalesce(v_ves_price, 0) * v_qty * (1 - v_line_discount / 100), 2);

    if v_product.kind = 'combo' then
      v_has_components := jsonb_array_length(coalesce(v_item -> 'components', '[]')) > 0;
      if v_has_components then
        if jsonb_array_length(coalesce(v_item -> 'customizations', '[]')) > 0 then
          raise exception 'La personalización de un combo detallado va en cada una de sus piezas.';
        end if;
        for v_component in select * from jsonb_array_elements(coalesce(v_item -> 'components', '[]')) loop
          declare
            v_c_variant public.product_variants;
            v_c_product public.products;
            v_c_qty numeric := (v_component ->> 'quantity')::numeric;
            v_c_slot uuid;
            v_c_price numeric;
            v_c_item_id uuid;
          begin
            if v_c_qty is null or v_c_qty <= 0 then
              raise exception 'Cantidad inválida en un componente de "%".', v_product.name;
            end if;
            select * into v_c_variant from public.product_variants where id = (v_component ->> 'variant_id')::uuid;
            select * into v_c_product from public.products where id = v_c_variant.product_id;
            select o.component_id into v_c_slot from public.combo_component_options o
            where o.combo_product_id = v_product.id and o.product_id = v_c_product.id;
            if v_c_product.id is null or v_c_slot is null then
              raise exception 'Un componente no es parte del combo "%".', v_product.name;
            end if;
            if not v_c_product.is_active or not v_c_variant.is_active then
              raise exception '"%" (%) está inactivo.', v_c_product.name, v_c_variant.sku;
            end if;
            -- Recargo de la talla y el color de la pieza, encima del precio del combo (en cada lista), con
            -- el descuento de la línea del combo.
            v_c_price := public.variant_surcharge_usd(v_c_variant.id);
            insert into public.quote_items (
              quote_id, parent_item_id, position, kind, variant_id, product_name, sku, gender, color_name, size_name, size_sort, quantity,
              discount_percent, usd_unit_price, ves_unit_price, usd_line_total, ves_line_total
            )
            select p_quote_id, v_item_id, v_position, 'component', v_c_variant.id, v_c_product.name, v_c_variant.sku, v_c_variant.gender, c.name, s.name, s.sort_order, v_c_qty,
              v_line_discount,
              case when v_use_usd then v_c_price else 0 end,
              case when v_use_ves then v_c_price else 0 end,
              case when v_use_usd then round(v_c_price * v_c_qty * (1 - v_line_discount / 100), 2) else 0 end,
              case when v_use_ves then round(v_c_price * v_c_qty * (1 - v_line_discount / 100), 2) else 0 end
            from (select 1) x
            left join public.colors c on c.id = v_c_variant.color_id
            left join public.sizes s on s.id = v_c_variant.size_id
            returning id into v_c_item_id;
            v_position := v_position + 1;
            -- Personalización de la pieza (hasta sus piezas).
            for v_comp_custom in select * from jsonb_array_elements(coalesce(v_component -> 'customizations', '[]')) loop
              v_added := public.quote_customization_add(v_c_item_id, v_comp_custom, v_c_qty);
              v_all_totals := v_all_totals || jsonb_build_object(v_added ->> 'type_id',
                coalesce((v_all_totals ->> (v_added ->> 'type_id'))::numeric, 0) + (v_added ->> 'quantity')::numeric);
              if (v_added ->> 'charged')::boolean then
                v_type_totals := v_type_totals || jsonb_build_object(v_added ->> 'type_id',
                  coalesce((v_type_totals ->> (v_added ->> 'type_id'))::numeric, 0) + (v_added ->> 'quantity')::numeric);
              end if;
            end loop;
            v_pieces := v_pieces + v_c_qty;
            if v_use_usd then
              v_usd_products := v_usd_products + round(v_c_price * v_c_qty, 2);
              v_usd_line_disc := v_usd_line_disc + round(v_c_price * v_c_qty, 2) - round(v_c_price * v_c_qty * (1 - v_line_discount / 100), 2);
            end if;
            if v_use_ves then
              v_ves_products := v_ves_products + round(v_c_price * v_c_qty, 2);
              v_ves_line_disc := v_ves_line_disc + round(v_c_price * v_c_qty, 2) - round(v_c_price * v_c_qty * (1 - v_line_discount / 100), 2);
            end if;
          end;
        end loop;
        -- Cada combo lleva exactamente sus piezas.
        for v_def in select * from public.combo_slots(v_product.id) loop
          select coalesce(sum(qi.quantity), 0) into v_given
          from public.quote_items qi
          join public.product_variants pv on pv.id = qi.variant_id
          join public.combo_component_options o on o.product_id = pv.product_id and o.component_id = v_def.id
          where qi.parent_item_id = v_item_id;
          if v_given <> v_def.quantity * v_qty then
            raise exception 'El combo "%" lleva % de "%": elegiste %.', v_product.name, trim_scale(v_def.quantity * v_qty), v_def.name, trim_scale(v_given);
          end if;
        end loop;
      else
        -- Combo sin detallar: cuenta sus piezas para el descuento al mayor y permite personalizar la línea.
        select coalesce(sum(quantity), 0) into v_combo_pieces from public.combo_slots(v_product.id);
        if v_combo_pieces <= 0 then
          raise exception 'El combo "%" no tiene componentes configurados.', v_product.name;
        end if;
        v_pieces := v_pieces + v_combo_pieces * v_qty;
        for v_custom in select * from jsonb_array_elements(coalesce(v_item -> 'customizations', '[]')) loop
          v_added := public.quote_customization_add(v_item_id, v_custom, v_combo_pieces * v_qty);
          v_all_totals := v_all_totals || jsonb_build_object(v_added ->> 'type_id',
            coalesce((v_all_totals ->> (v_added ->> 'type_id'))::numeric, 0) + (v_added ->> 'quantity')::numeric);
          if (v_added ->> 'charged')::boolean then
            v_type_totals := v_type_totals || jsonb_build_object(v_added ->> 'type_id',
              coalesce((v_type_totals ->> (v_added ->> 'type_id'))::numeric, 0) + (v_added ->> 'quantity')::numeric);
          end if;
        end loop;
      end if;
    else
      v_pieces := v_pieces + v_qty;
      for v_custom in select * from jsonb_array_elements(coalesce(v_item -> 'customizations', '[]')) loop
        v_added := public.quote_customization_add(v_item_id, v_custom, v_qty);
        v_all_totals := v_all_totals || jsonb_build_object(v_added ->> 'type_id',
          coalesce((v_all_totals ->> (v_added ->> 'type_id'))::numeric, 0) + (v_added ->> 'quantity')::numeric);
        if (v_added ->> 'charged')::boolean then
          v_type_totals := v_type_totals || jsonb_build_object(v_added ->> 'type_id',
            coalesce((v_type_totals ->> (v_added ->> 'type_id'))::numeric, 0) + (v_added ->> 'quantity')::numeric);
        end if;
      end loop;
    end if;
  end loop;

  -- Personalización: mínimo por tipo y descuento al mayor por tipo (igual que en pedidos).
  -- El mínimo cuenta todas las piezas; el precio, solo las cobradas.
  for v_type in select * from public.customization_types where v_all_totals ? id::text loop
    v_custom_qty := (v_all_totals ->> v_type.id::text)::numeric;
    if v_custom_qty < v_type.min_quantity then
      raise exception '"%" es desde % piezas (van %).', v_type.name, v_type.min_quantity, trim_scale(v_custom_qty);
    end if;
  end loop;
  for v_type in select * from public.customization_types where v_type_totals ? id::text loop
    v_custom_qty := (v_type_totals ->> v_type.id::text)::numeric;
    v_percent := public.volume_discount_percent('customization', v_custom_qty);
    v_custom_total := v_custom_total + round(v_custom_qty * v_type.unit_price_usd * (1 - v_percent / 100), 2);
    update public.quote_item_customizations qc
    set discount_percent = v_percent, line_total_usd = round(qc.quantity * qc.unit_price_usd * (1 - v_percent / 100), 2)
    from public.quote_items qi
    where qi.id = qc.quote_item_id and qi.quote_id = p_quote_id and qc.customization_type_id = v_type.id and qc.charged;
  end loop;

  -- Totales de cada lista.
  v_volume_percent := public.volume_discount_percent('products', v_pieces);
  if v_discount_type is not null and coalesce(v_discount_value, 0) > 0 and v_discount_reason is null then
    raise exception 'Indica el motivo del descuento.';
  end if;

  select jsonb_build_object('subtotal', t.subtotal, 'volume', t.volume, 'discount', t.discount, 'vat', t.vat) into v_usd
  from public.quote_totals(v_use_usd, v_usd_products, v_usd_line_disc, v_custom_total, v_volume_percent,
                           v_discount_type, v_discount_value, (p_payload ->> 'vat_enabled')::boolean, v_settings.vat_percent,
                           v_is_management, v_max_percent) t;
  select jsonb_build_object('subtotal', t.subtotal, 'volume', t.volume, 'discount', t.discount, 'vat', t.vat) into v_ves
  from public.quote_totals(v_use_ves, v_ves_products, v_ves_line_disc, v_custom_total, v_volume_percent,
                           v_discount_type, v_discount_value, (p_payload ->> 'vat_enabled')::boolean, v_settings.vat_percent,
                           v_is_management, v_max_percent) t;

  update public.quotes set
    issued_on = public.caracas_today(),
    valid_until = v_valid_until,
    currencies = v_currencies,
    usd_price_method_id = case when v_use_usd then v_usd_method.id end,
    ves_price_method_id = case when v_use_ves then v_ves_method.id end,
    bcv_usd_rate = v_rate.bcv_usd,
    bcv_eur_rate = v_rate.bcv_eur,
    ves_rate = v_ves_rate,
    vat_enabled = coalesce((p_payload ->> 'vat_enabled')::boolean, false),
    vat_percent = v_settings.vat_percent,
    igtf_note_enabled = coalesce((p_payload ->> 'igtf_note_enabled')::boolean, false),
    igtf_note = v_settings.igtf_note,
    discount_type = case when coalesce(v_discount_value, 0) > 0 then v_discount_type end,
    discount_value = case when coalesce(v_discount_value, 0) > 0 then v_discount_value end,
    discount_reason = case when coalesce(v_discount_value, 0) > 0 or v_usd_line_disc + v_ves_line_disc > 0 then v_discount_reason end,
    discount_by = case when coalesce(v_discount_value, 0) > 0 or v_usd_line_disc + v_ves_line_disc > 0 then auth.uid() end,
    group_by_size = coalesce((p_payload ->> 'group_by_size')::boolean, false),
    terms = nullif(trim(p_payload ->> 'terms'), ''),
    header_image_path = nullif(p_payload ->> 'header_image_path', ''),
    pieces = v_pieces,
    volume_discount_percent = case when v_volume_percent > 0 then v_volume_percent else 0 end,
    customization_total_usd = v_custom_total,
    usd_subtotal = (v_usd ->> 'subtotal')::numeric,
    usd_volume_discount = (v_usd ->> 'volume')::numeric,
    usd_line_discounts = case when v_use_usd then v_usd_line_disc else 0 end,
    usd_discount = (v_usd ->> 'discount')::numeric,
    usd_vat = (v_usd ->> 'vat')::numeric,
    usd_total = (v_usd ->> 'subtotal')::numeric - (v_usd ->> 'volume')::numeric - (v_usd ->> 'discount')::numeric + (v_usd ->> 'vat')::numeric,
    ves_subtotal = (v_ves ->> 'subtotal')::numeric,
    ves_volume_discount = (v_ves ->> 'volume')::numeric,
    ves_line_discounts = case when v_use_ves then v_ves_line_disc else 0 end,
    ves_discount = (v_ves ->> 'discount')::numeric,
    ves_vat = (v_ves ->> 'vat')::numeric,
    ves_total = (v_ves ->> 'subtotal')::numeric - (v_ves ->> 'volume')::numeric - (v_ves ->> 'discount')::numeric + (v_ves ->> 'vat')::numeric,
    ves_total_bs = case when v_use_ves then round(
      ((v_ves ->> 'subtotal')::numeric - (v_ves ->> 'volume')::numeric - (v_ves ->> 'discount')::numeric + (v_ves ->> 'vat')::numeric) * v_ves_rate, 2
    ) else 0 end
  where id = p_quote_id;
end;
$$;

create or replace function public.convert_quote_to_order(
  p_quote_id uuid,
  p_customer_id uuid,
  p_currency text,
  p_stock_mode public.order_stock_mode,
  p_promised_date date default null,
  p_channel public.sale_channel default 'whatsapp',
  p_delivery_method public.delivery_method default 'pickup',
  p_notes text default null,
  p_details jsonb default '{}'
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_quote public.quotes;
  v_customer_id uuid;
  v_method uuid;
  v_items jsonb := '[]';
  v_item public.quote_items;
  v_sale_id uuid;
  v_sale public.sales;
  v_expected numeric;
begin
  if not public.has_role(array['owner', 'admin', 'staff']::public.app_role[]) then
    raise exception 'Sin permiso para registrar pedidos.' using errcode = '42501';
  end if;
  select * into v_quote from public.quotes where id = p_quote_id for update;
  if not found then
    raise exception 'El presupuesto no existe.';
  end if;
  if v_quote.order_sale_id is not null then
    select * into v_sale from public.sales where id = v_quote.order_sale_id;
    raise exception 'El presupuesto % ya se convirtió en el pedido NE-%.', v_quote.code, lpad(v_sale.number::text, 6, '0');
  end if;
  if v_quote.status <> 'accepted' or v_quote.superseded_by is not null then
    raise exception 'Solo un presupuesto aceptado se convierte en pedido (este está %).', v_quote.status;
  end if;
  if exists (
    select 1 from public.quote_items qi
    where qi.quote_id = p_quote_id
      and qi.kind = 'combo'
      and not exists (select 1 from public.quote_items c where c.parent_item_id = qi.id)
  ) then
    raise exception 'Este presupuesto tiene combos sin detallar: crea una nueva versión para elegir las tallas y colores de cada pieza antes de convertirlo en pedido.';
  end if;

  v_customer_id := coalesce(v_quote.customer_id, p_customer_id);
  if v_customer_id is null then
    raise exception 'Elige o crea el cliente: un pedido necesita cliente.';
  end if;
  if v_quote.customer_id is not null and p_customer_id is not null and p_customer_id <> v_quote.customer_id then
    raise exception 'El presupuesto es de otro cliente.';
  end if;

  if p_currency not in ('usd', 'ves') then
    raise exception 'Elige la moneda: USD o Bs.';
  end if;
  if (p_currency = 'usd' and v_quote.currencies = 'ves') or (p_currency = 'ves' and v_quote.currencies = 'usd') then
    raise exception 'El presupuesto no tiene precios en %.', case p_currency when 'usd' then 'USD' else 'Bs' end;
  end if;
  v_method := case p_currency when 'usd' then v_quote.usd_price_method_id else v_quote.ves_price_method_id end;

  for v_item in
    select * from public.quote_items where quote_id = p_quote_id and parent_item_id is null order by position
  loop
    v_items := v_items || jsonb_build_object(
      'quote_item_id', v_item.id,
      'variant_id', v_item.variant_id,
      'quantity', v_item.quantity,
      'components', (
        select coalesce(jsonb_agg(jsonb_build_object(
          'variant_id', c.variant_id, 'quantity', c.quantity,
          'price', case p_currency when 'usd' then c.usd_unit_price else c.ves_unit_price end,
          'line_total', case p_currency when 'usd' then c.usd_line_total else c.ves_line_total end,
          'customizations', public.quote_customizations_for_order(c.id, p_details)
        ) order by c.position), '[]')
        from public.quote_items c where c.parent_item_id = v_item.id
      ),
      'customizations', public.quote_customizations_for_order(v_item.id, p_details)
    );
  end loop;

  v_sale_id := public.create_order_engine(
    v_customer_id, v_method, p_channel, p_delivery_method, v_items, p_stock_mode, p_promised_date,
    '[]', 0, v_quote.discount_type, v_quote.discount_value, v_quote.discount_reason,
    coalesce(nullif(trim(p_notes), ''), 'Desde el presupuesto ' || v_quote.code), null,
    case when v_quote.vat_enabled then v_quote.vat_percent else 0 end,
    jsonb_build_object('id', p_quote_id, 'currency', p_currency)
  );

  -- El pedido cobra exactamente lo aceptado.
  select * into v_sale from public.sales where id = v_sale_id;
  v_expected := case p_currency when 'usd' then v_quote.usd_total else v_quote.ves_total end;
  if v_sale.total_usd <> v_expected then
    raise exception 'El total del pedido (%) no coincide con el del presupuesto (%). No se convirtió.', v_sale.total_usd, v_expected;
  end if;

  update public.quotes set order_sale_id = v_sale_id where id = p_quote_id;
  insert into public.quote_status_events (quote_id, status, note)
  values (p_quote_id, 'accepted', 'Convertido en el pedido NE-' || lpad(v_sale.number::text, 6, '0'));
  return v_sale_id;
end;
$$;

create or replace function public.new_quote_version(p_quote_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_quote public.quotes;
  v_id uuid;
  v_payload jsonb;
begin
  if not public.has_role(array['owner', 'admin', 'staff']::public.app_role[]) then
    raise exception 'Sin permiso.' using errcode = '42501';
  end if;
  select * into v_quote from public.quotes where id = p_quote_id for update;
  if not found then
    raise exception 'El presupuesto no existe.';
  end if;
  if v_quote.superseded_by is not null or exists (select 1 from public.quotes where number = v_quote.number and version > v_quote.version) then
    raise exception 'Ya hay una versión más nueva de %.', v_quote.code;
  end if;
  if v_quote.order_sale_id is not null then
    raise exception 'El presupuesto % ya se convirtió en pedido.', v_quote.code;
  end if;
  if v_quote.status not in ('sent', 'accepted', 'rejected', 'expired') then
    raise exception 'Se crea una versión de un presupuesto enviado, aceptado, rechazado o vencido (este está %).', v_quote.status;
  end if;

  v_id := public.quote_new_draft(v_quote.number, v_quote.version + 1, v_quote.id, null);
  v_payload := public.quote_payload(v_quote.id);
  perform public.quote_apply(v_id, v_payload);
  perform public.quote_apply_images(v_id, v_payload -> 'images');
  update public.quotes set superseded_by = v_id where id = v_quote.id;
  perform public.quote_set_status(v_quote.id, 'superseded', 'Reemplazado por la versión ' || (v_quote.version + 1));
  return v_id;
end;
$$;

revoke all on function public.quote_apply_base(uuid, jsonb) from public, anon, authenticated;
