{#
    Volume: compara a quantidade de linhas de cada dia recente com a média dos
    dias anteriores. Falha quando a razão sai da faixa [min_ratio, max_ratio].

    Pega o que contract e testes de grão não pegam: o scraper de um concorrente
    que parou (volume cai) ou um reenvio em massa (volume dobra).

    - Calendário contínuo: dias sem nenhuma linha entram com zero, então um dia
      que sumiu inteiro reprova o teste, em vez de simplesmente não aparecer.
    - group_by: avalia cada grupo separadamente (ex.: competitor_id). Assim um
      único concorrente parado reprova o teste, mesmo que o total do dia mal mude.
    - check_days: quantos dias recentes são avaliados (não só o último).
    - O dia de referência é o maior valor de date_column na própria tabela, e não
      current_date(), para o teste funcionar igual em dados históricos e no CI.
      Se a carga inteira parar, quem acusa é o source freshness.
    - ignore_latest_day: use quando o último dia ainda está em carga (parcial).
#}
{% test volume_vs_baseline(model, date_column, lookback_days=7, check_days=1, min_ratio=0.5, max_ratio=2.0, ignore_latest_day=false, group_by=none) %}

{%- set grp = "cast(" ~ group_by ~ " as string)" if group_by else "'todos'" %}

with bounds as (

    select
        {% if ignore_latest_day %}
        date_sub(max({{ date_column }}), interval 1 day)
        {% else %}
        max({{ date_column }})
        {% endif %}                                                   as reference_day
    from {{ model }}

),

calendar as (

    select day
    from bounds,
        unnest(generate_date_array(
            date_sub(reference_day, interval {{ lookback_days + check_days - 1 }} day),
            reference_day
        )) as day

),

counts as (

    select
        {{ grp }}                                                     as grp,
        m.{{ date_column }}                                           as day,
        count(*)                                                      as row_count
    from {{ model }} as m
    cross join bounds as b
    where m.{{ date_column }} between date_sub(b.reference_day, interval {{ lookback_days + check_days - 1 }} day)
                                  and b.reference_day
    group by 1, 2

),

group_values as (

    select distinct grp from counts

),

grid as (

    select
        g.grp,
        c.day,
        coalesce(n.row_count, 0)                                      as row_count
    from group_values as g
    cross join calendar as c
    left join counts as n
        on n.grp = g.grp and n.day = c.day

),

compared as (

    select
        grp,
        day,
        row_count,
        avg(row_count) over baseline                                  as baseline_avg,
        count(*) over baseline                                        as baseline_days
    from grid
    window baseline as (
        partition by grp order by day
        rows between {{ lookback_days }} preceding and 1 preceding
    )

)

select
    grp                                                               as group_value,
    day,
    row_count,
    round(baseline_avg, 1)                                            as baseline_avg,
    round(safe_divide(row_count, baseline_avg), 3)                    as ratio
from compared
cross join bounds as b
where day > date_sub(b.reference_day, interval {{ check_days }} day)
  -- sem histórico suficiente (ou grupo sem volume na base) não há o que comparar
  and baseline_days >= 3
  and baseline_avg > 0
  and (
      safe_divide(row_count, baseline_avg) < {{ min_ratio }}
      or safe_divide(row_count, baseline_avg) > {{ max_ratio }}
  )

{% endtest %}
