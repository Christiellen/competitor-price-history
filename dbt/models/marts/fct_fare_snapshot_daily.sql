{{
    config(
        materialized='incremental',
        incremental_strategy='insert_overwrite',
        partition_by={'field': 'capture_date', 'data_type': 'date', 'granularity': 'day'},
        cluster_by=['route_id', 'departure_date', 'competitor_id'],
        on_schema_change='append_new_columns'
    )
}}

-- Grão: concorrente x rota x saída x classe x dia de captura.
-- Guarda a última captura de cada dia (o scraper consulta as saídas próximas
-- mais de uma vez por dia). Só entram capturas da nossa malha, de classes
-- conhecidas e feitas antes do horário da saída.
-- competitor_channel é o canal da empresa VIGENTE NA DATA DA CAPTURA
-- (dim_competitor_history), não o canal atual.

{%- set affected = get_affected_dates(ref('fct_fare_capture'), 'capture_date', 'date(ingested_at)') %}

with captures as (

    select *
    from {{ ref('fct_fare_capture') }}
    where route_id is not null
      and class_code is not null
      -- captura depois da partida não descreve uma tarifa à venda
      and not is_captured_after_departure
    {%- if is_incremental() %}
      and {{ date_in_list('capture_date', affected) }}
    {%- endif %}

),

ranked as (

    select
        *,
        row_number() over day_window          as rn,
        count(*) over day_window_all           as captures_in_day,
        max(ingested_at) over day_window_all   as last_ingested_at
    from captures
    window
        day_window_all as (partition by competitor_id, route_id, departure_at, class_code, capture_date),
        day_window as (day_window_all order by captured_at desc, ingested_at desc)

)

select
    {{ departure_key('r.competitor_id', 'r.route_id', 'r.class_code', 'r.departure_at') }} as departure_key,
    r.competitor_id,
    r.route_id,
    r.class_code,
    r.departure_at,
    r.departure_date,
    r.departure_time,
    r.capture_date,
    r.days_before_departure,
    r.antecedence_band,
    r.antecedence_band_order,
    r.price,
    r.seats_available,
    r.is_sold_out,
    -- join por intervalo (point-in-time): a versão do cadastro vigente na data
    -- da captura, no mesmo padrão semiaberto [valid_from, valid_to)
    h.channel                       as competitor_channel,
    r.captured_at                   as last_captured_at,
    r.captures_in_day,
    r.last_ingested_at              as ingested_at
from ranked as r
left join {{ ref('dim_competitor_history') }} as h
    on h.competitor_id = r.competitor_id
   and r.capture_date >= h.valid_from
   and (h.valid_to is null or r.capture_date < h.valid_to)
where r.rn = 1
