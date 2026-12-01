{#
  Janela de testes nas cargas incrementais.

  Os modelos incrementais reescrevem só as datas afetadas, mas os testes leem a
  tabela inteira: medido no pipeline_execution_log, numa carga incremental os
  testes processavam 832 MiB e os modelos 116 MiB. Os testes mais pesados passam
  a olhar só os últimos `test_window_days` dias (padrão 14, acima do
  lookback_days de 3, para cobrir chegadas atrasadas):

    - generic tests: config `where` com o marcador __test_window_start__,
      resolvido em tempo de execução pelo get_where_subquery abaixo;
    - singular tests: macro test_window_predicate(coluna) direto no SQL.

  A janela é desligada (teste na tabela inteira):
    - em `dbt build --full-refresh`;
    - com --vars '{test_window_days: null}' (usado no CI, que testa tudo).

  O marcador é resolvido aqui, e não com Jinja no YAML, porque o YAML é
  renderizado no parse e o parse parcial guardaria a decisão de uma execução
  para a outra.
#}

{% macro test_window_active() %}
  {{ return(not flags.FULL_REFRESH and var('test_window_days', none) is not none) }}
{% endmacro %}


{% macro test_window_start() %}
  {{ return("date_sub(current_date('" ~ var('local_timezone') ~ "'), interval "
            ~ (var('test_window_days') | int) ~ " day)") }}
{% endmacro %}


{% macro test_window_predicate(column) %}
  {%- if test_window_active() -%}
    {{ return(column ~ ' >= ' ~ test_window_start()) }}
  {%- else -%}
    {{ return('true') }}
  {%- endif -%}
{% endmacro %}


{# substitui o get_where_subquery padrão do dbt; sem o marcador, o comportamento é o mesmo #}
{% macro get_where_subquery(relation) -%}
  {%- set where = config.get('where') -%}
  {%- if where and '__test_window_start__' in where -%}
    {%- if not test_window_active() -%}
      {%- do return(relation) -%}
    {%- endif -%}
    {%- set where = where | replace('__test_window_start__', test_window_start()) -%}
  {%- endif -%}
  {%- if where -%}
    {%- set filtered -%}
      (select * from {{ relation }} where {{ where }}) dbt_subquery
    {%- endset -%}
    {%- do return(filtered) -%}
  {%- else -%}
    {%- do return(relation) -%}
  {%- endif -%}
{%- endmacro %}
