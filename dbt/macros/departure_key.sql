{#
    Chave inteira de uma saída: empresa, rota, classe e data e hora da saída.

    INT64 (FARM_FINGERPRINT), e não o hash em texto do generate_surrogate_key:
    no Power BI, chave inteira comprime muito melhor e deixa o DISTINCTCOUNT e
    os relacionamentos mais baratos. A mesma expressão é usada em todos os
    modelos que apontam para dim_departure.
#}
{% macro departure_key(competitor_id='competitor_id', route_id='route_id', class_code='class_code', departure_at='departure_at') %}
    farm_fingerprint(concat(
        cast({{ competitor_id }} as string), '|',
        cast({{ route_id }} as string), '|',
        {{ class_code }}, '|',
        format_datetime('%Y-%m-%d %H:%M', {{ departure_at }})
    ))
{% endmacro %}
