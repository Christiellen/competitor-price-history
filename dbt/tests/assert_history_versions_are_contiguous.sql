-- Nas dimensões históricas, as versões de uma chave se encadeiam sem buraco
-- nem sobreposição (o valid_to de uma é o valid_from da seguinte), e cada
-- chave tem no máximo uma versão vigente.
with versions as (

    select 'dim_competitor_history' as model, cast(competitor_id as string) as key_value,
           valid_from, valid_to, is_current
    from {{ ref('dim_competitor_history') }}
    union all
    select 'dim_route_history', cast(route_id as string), valid_from, valid_to, is_current
    from {{ ref('dim_route_history') }}

),

checked as (

    select
        *,
        lead(valid_from) over (partition by model, key_value order by valid_from) as next_valid_from,
        countif(is_current) over (partition by model, key_value)                as current_versions
    from versions

)

select *
from checked
where current_versions > 1
   or (valid_to is not null and valid_to <= valid_from)
   or (next_valid_from is not null and (valid_to is null or valid_to != next_valid_from))
