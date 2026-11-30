{{
    config(
        materialized='incremental',
        incremental_strategy='insert_overwrite',
        partition_by={'field': 'departure_date', 'data_type': 'date', 'granularity': 'day'},
        cluster_by=['route_id', 'competitor_id'],
        on_schema_change='append_new_columns'
    )
}}

-- Grão: uma saída = empresa x rota x classe x data e hora da saída.
-- Liga Tarifa (snapshot diário) e Periodo (intervalos) pela mesma saída, o
-- que permite filtrar o painel por horário, e resume a vida da saída: quando
-- foi vista pela primeira e pela última vez, faixa de preço e esgotamento.
--
-- Incremental por DATAS DE SAÍDA AFETADAS, como fct_fare_interval e
-- agg_fare_curve: uma captura nova de uma saída muda o resumo dela (última
-- captura, preço final, esgotamento), então as saídas daquela data são
-- recalculadas e a partição diária é substituída.

{%- set affected = get_affected_dates(ref('fct_fare_snapshot_daily'), 'departure_date', 'date(ingested_at)') %}

with daily as (

    select *
    from {{ ref('fct_fare_snapshot_daily') }}
    {%- if is_incremental() %}
    where {{ date_in_list('departure_date', affected) }}
    {%- endif %}

),

summary as (

    select
        departure_key,
        any_value(competitor_id)                                    as competitor_id,
        any_value(route_id)                                         as route_id,
        any_value(class_code)                                       as class_code,
        any_value(departure_at)                                     as departure_at,
        min(capture_date)                                           as first_capture_date,
        max(capture_date)                                           as last_capture_date,
        count(*)                                                    as days_captured,
        max(days_before_departure)                                  as max_days_before_departure,
        min(price)                                                  as min_price,
        max(price)                                                  as max_price,
        array_agg(price ignore nulls order by capture_date limit 1)[safe_offset(0)]      as first_price,
        array_agg(price ignore nulls order by capture_date desc limit 1)[safe_offset(0)] as last_price,
        logical_or(is_sold_out)                                     as was_sold_out,
        max(if(is_sold_out, days_before_departure, null))           as first_sold_out_days_before,
        max(ingested_at)                                            as ingested_at
    from daily
    group by departure_key

),

periods as (

    select departure_key, count(*) as fare_periods
    from {{ ref('fct_fare_interval') }}
    {%- if is_incremental() %}
    where {{ date_in_list('departure_date', affected) }}
    {%- endif %}
    group by departure_key

)

select
    s.departure_key,
    s.competitor_id,
    s.route_id,
    s.class_code,
    s.departure_at,
    date(s.departure_at)                                            as departure_date,
    time(s.departure_at)                                            as departure_time,
    format_datetime('%H:%M', s.departure_at)                        as departure_hour_label,
    s.first_capture_date,
    s.last_capture_date,
    s.days_captured,
    s.max_days_before_departure,
    s.min_price,
    s.max_price,
    s.first_price,
    s.last_price,
    s.was_sold_out,
    -- maior antecedência em que a saída apareceu esgotada (nula se nunca esgotou)
    s.first_sold_out_days_before,
    coalesce(p.fare_periods, 0)                                     as fare_periods,
    -- maior ingestão entre as capturas da saída: marca d'água do incremental
    s.ingested_at
from summary as s
left join periods as p using (departure_key)
