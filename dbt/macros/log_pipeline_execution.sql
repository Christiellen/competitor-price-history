{#
  Registro de execuções do pipeline (pipeline_execution_log).

  Roda no on-run-end (dbt_project.yml) e grava uma linha por nó executado
  (modelo, snapshot, seed ou teste): status, linhas, bytes processados e
  faturados, duração, job do BigQuery e a mensagem de erro, se houver.

  - Tabela: <projeto>.<dataset do target>_meta.pipeline_execution_log,
    particionada pela data da execução. No CI o dataset é ci_<n>_meta e é
    apagado junto com os outros datasets temporários.
  - O run_results.json traz o mesmo conteúdo, mas some a cada execução; a
    tabela guarda o histórico e permite perguntar quanto cada modelo custa por
    dia ou desde quando um teste vem alertando.
  - Custo: uma consulta de criação (só na primeira vez) e um INSERT pequeno por
    execução.
  - Desligar: --vars '{log_pipeline_executions: false}'.
#}

{% macro pipeline_log_relation() %}
  {{ return('`' ~ target.project ~ '`.`' ~ target.schema ~ '_meta`.`pipeline_execution_log`') }}
{% endmacro %}


{% macro sql_string(value) %}
  {%- if value is none -%}
    {{ return('null') }}
  {%- endif -%}
  {%- set text = (value | string)[:1000] -%}
  {%- set text = text | replace('\\', '\\\\') | replace("'", "\\'") | replace('\n', ' ') | replace('\r', ' ') -%}
  {{ return("'" ~ text ~ "'") }}
{% endmacro %}


{% macro sql_int(value) %}
  {%- if value is none or (value | string) == '' -%}
    {{ return('null') }}
  {%- endif -%}
  {{ return((value | int) | string) }}
{% endmacro %}


{% macro log_pipeline_execution(results) %}
  {%- if not execute or not var('log_pipeline_executions', true) or not results -%}
    {{ return('') }}
  {%- endif -%}

  {%- set relation = pipeline_log_relation() -%}

  {%- set ddl -%}
    create schema if not exists `{{ target.project }}`.`{{ target.schema }}_meta`
      {%- if target.location %} options (location = '{{ target.location }}'){% endif %};

    create table if not exists {{ relation }} (
      invocation_id string not null,
      run_started_at timestamp not null,
      dbt_command string,
      target_name string,
      node_id string not null,
      resource_type string,
      node_name string,
      status string not null,
      failures int64,
      rows_affected int64,
      bytes_processed int64,
      bytes_billed int64,
      slot_ms int64,
      execution_seconds float64,
      bigquery_job_id string,
      message string,
      logged_at timestamp not null
    )
    partition by date(run_started_at)
    cluster by resource_type, status
    options (description = 'Uma linha por nó executado pelo dbt (on-run-end). Ver dbt/macros/log_pipeline_execution.sql.');
  {%- endset -%}
  {%- do run_query(ddl) -%}

  {%- set rows = [] -%}
  {%- for res in results -%}
    {%- set response = res.adapter_response or {} -%}
    {%- set row -%}
      (
        {{ sql_string(invocation_id) }},
        timestamp {{ sql_string(run_started_at.strftime('%Y-%m-%d %H:%M:%S') ~ ' UTC') }},
        {{ sql_string(flags.WHICH) }},
        {{ sql_string(target.name) }},
        {{ sql_string(res.node.unique_id) }},
        {{ sql_string(res.node.resource_type) }},
        {{ sql_string(res.node.name) }},
        {{ sql_string(res.status) }},
        {{ sql_int(res.failures) }},
        {{ sql_int(response.get('rows_affected')) }},
        {{ sql_int(response.get('bytes_processed')) }},
        {{ sql_int(response.get('bytes_billed')) }},
        {{ sql_int(response.get('slot_ms')) }},
        {{ res.execution_time | round(3) }},
        {{ sql_string(response.get('job_id')) }},
        {{ sql_string(res.message) }},
        current_timestamp()
      )
    {%- endset -%}
    {%- do rows.append(row) -%}
  {%- endfor -%}

  {%- set insert -%}
    insert into {{ relation }} (
      invocation_id, run_started_at, dbt_command, target_name, node_id,
      resource_type, node_name, status, failures, rows_affected,
      bytes_processed, bytes_billed, slot_ms, execution_seconds,
      bigquery_job_id, message, logged_at
    )
    values
    {{ rows | join(',\n') }}
  {%- endset -%}
  {%- do run_query(insert) -%}
  {{ log('pipeline_execution_log: ' ~ rows | length ~ ' linhas gravadas em ' ~ relation, info=true) }}
  {{ return('') }}
{% endmacro %}
