{{
    config(
        materialized='incremental',
        incremental_strategy='insert_overwrite',
        partition_by={'field': 'departure_date', 'data_type': 'date', 'granularity': 'day'},
        cluster_by=['route_id', 'competitor_id'],
        on_schema_change='append_new_columns'
    )
}}

-- Grão: um período de mesma tarifa (ou de esgotamento) de uma saída.
-- Responde "quando e de quanto o concorrente mudou a tarifa desta saída"
-- lendo uma fração das linhas da fato diária.
--
-- Incremental por DATAS DE SAÍDA AFETADAS: uma captura nova (ou atrasada) de
-- uma saída pode estender o último período ou abrir um novo, então os
-- períodos daquela saída são recalculados do zero. Todos os períodos de uma
-- saída ficam na partição da data dela, e a partição é DIÁRIA: o
-- insert_overwrite substitui só as datas de saída recalculadas (com partição
-- mensal, ele apagaria as outras saídas do mês).

{%- set affected = get_affected_dates(ref('fct_fare_snapshot_daily'), 'departure_date', 'date(ingested_at)') %}

with periods as (

    select
        competitor_id,
        route_id,
        class_code,
        departure_at,
        fare_period,
        any_value(price)                    as price,
        any_value(is_sold_out)              as is_sold_out,
        min(capture_date)                   as valid_from,
        max(capture_date)                   as last_seen_date,
        max(days_before_departure)          as days_before_departure_start,
        min(days_before_departure)          as days_before_departure_end,
        count(*)                            as days_captured,
        max(ingested_at)                    as ingested_at
    from {{ ref('int_fare_changes') }}
    {%- if is_incremental() %}
    where {{ date_in_list('departure_date', affected) }}
    {%- endif %}
    group by competitor_id, route_id, class_code, departure_at, fare_period

)

select
    {{ dbt_utils.generate_surrogate_key(['competitor_id', 'route_id', 'class_code', 'departure_at', 'valid_from']) }}
                                                             as fare_interval_key,
    {{ departure_key() }}                                    as departure_key,
    competitor_id,
    route_id,
    class_code,
    departure_at,
    date(departure_at)                                       as departure_date,
    price,
    is_sold_out,
    valid_from,
    last_seen_date,
    -- intervalo semiaberto [valid_from, valid_to): valid_to é o início do
    -- período seguinte e não pertence a este; o último fica em aberto (nulo).
    -- Ver docs/adr/0003-intervalos-semiabertos.md
    lead(valid_from) over w                                  as valid_to,
    lead(valid_from) over w is null                          as is_last_period,
    days_before_departure_start,
    days_before_departure_end,
    lag(price) over w                                        as previous_price,
    safe_divide(price - lag(price) over w, lag(price) over w) as pct_change_from_previous,
    days_captured,
    -- maior ingestão entre as capturas do período: marca d'água do incremental
    ingested_at
from periods
window w as (partition by competitor_id, route_id, class_code, departure_at order by valid_from)
