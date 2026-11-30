{#
    Transforma um snapshot do dbt em dimensão histórica por data (SCD tipo 2).
    Grão: uma versão do cadastro por chave e por dia de vigência.

    Decisões (docs/adr/0004-historico-de-cadastros.md):
    - Datas, não timestamps: os fatos se juntam por data de captura, e o
      dbt_valid_from marca quando o dbt rodou, não quando o cadastro mudou.
    - A primeira versão de cada chave vale desde var('start_date'): o snapshot
      começou a rodar depois que as capturas já existiam, e sem isso nenhuma
      captura antiga encontraria versão vigente.
    - Se o cadastro mudar mais de uma vez no mesmo dia, vale a última versão.
    - Intervalo semiaberto [valid_from, valid_to), como em fct_fare_interval.
      valid_to nulo = versão vigente. Chave removida da origem (hard_deletes:
      invalidate) encerra na data da remoção.
#}
{% macro scd2_history(snapshot_relation, key_column, columns) %}

with versions as (

    select
        {{ key_column }},
        {% for col in columns %}{{ col }},
        {% endfor -%}
        dbt_valid_from,
        date(dbt_valid_from, '{{ var("local_timezone") }}')        as version_date,
        if(dbt_valid_to = timestamp('9999-12-31'),
           cast(null as date),
           date(dbt_valid_to, '{{ var("local_timezone") }}'))      as closed_date
    from {{ snapshot_relation }}

),

one_per_day as (

    select *
    from versions
    qualify row_number() over (
        partition by {{ key_column }}, version_date
        order by dbt_valid_from desc
    ) = 1

),

dated as (

    select
        *,
        row_number() over (partition by {{ key_column }} order by version_date)  as version_number,
        lead(version_date) over (partition by {{ key_column }} order by version_date) as next_version_date
    from one_per_day

)

select
    {{ dbt_utils.generate_surrogate_key([key_column, 'version_date']) }}     as version_key,
    {{ key_column }},
    {% for col in columns %}{{ col }},
    {% endfor -%}
    version_number,
    if(version_number = 1, date '{{ var("start_date") }}', version_date)     as valid_from,
    coalesce(next_version_date, closed_date)                                as valid_to,
    next_version_date is null and closed_date is null                       as is_current
from dated

{% endmacro %}
