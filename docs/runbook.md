# Runbook operacional

Como rodar, reprocessar e diagnosticar o pipeline de tarifas da concorrência.
Os comandos do dbt rodam a partir da pasta `dbt/`, com as variáveis abaixo.

```bash
cd dbt
export GCP_PROJECT=competitor-price-history DBT_DATASET=dev DBT_PROFILES_DIR=.
gcloud auth application-default login        # uma vez por máquina
```

## 1. Execução normal

### Carga diária (incremental)

```bash
# 1. dados brutos do dia (cada dia vai para a sua partição, com WRITE_TRUNCATE)
python ../ingestion/load_to_bigquery.py --project $GCP_PROJECT --data ../data \
  --start 2026-11-26 --end 2026-11-26

# 2. transformação e testes
dbt source freshness
dbt build
```

O `dbt build` roda seed, snapshots, modelos, contracts e testes, na ordem da
linhagem. Os incrementais reprocessam só as **datas afetadas**: datas de
captura (ou de saída) que receberam linhas ingeridas a partir de
`max(ingested_at) - lookback_days` (`dbt/macros/incremental_dates.sql`).

Resultado esperado: 0 erros e **3 alertas** (seção 4).

### Carga completa

```bash
dbt build --full-refresh
```

Recria todas as tabelas a partir do `raw`. Com 180 dias leva cerca de 1,5 min;
os cinco modelos principais processam cerca de 1 GiB, mais os testes. Use
quando mudar a lógica de um incremental,
o grão de uma tabela ou depois de uma correção retroativa de cadastro (seção 2).

### Conferir o que rodou

Cada execução grava uma linha por nó em
`<GCP_PROJECT>.dev_meta.pipeline_execution_log` (hook `on-run-end`, macro
`dbt/macros/log_pipeline_execution.sql`):

```sql
select node_name, resource_type, status, failures,
       round(bytes_processed / pow(1024, 2), 1) as mib_processados,
       execution_seconds, message
from `competitor-price-history.dev_meta.pipeline_execution_log`
where date(run_started_at) = current_date()
  and invocation_id = (
    select invocation_id
    from `competitor-price-history.dev_meta.pipeline_execution_log`
    where date(run_started_at) = current_date()
    order by run_started_at desc limit 1)
order by status != 'success' desc, bytes_processed desc;
```

Para não gravar (um teste local, por exemplo):
`dbt build --vars '{log_pipeline_executions: false}'`.

Limite: o registro é gravado no fim da execução (`on-run-end`). Se o processo
for interrompido (contêiner encerrado, máquina desligada, perda de conexão), a
execução não aparece na tabela. Na arquitetura agendada, isso fica com o Cloud
Logging e o alerta de falha do Workflow ([ADR 0005](adr/0005-arquitetura-operacional.md)).

## 2. Reprocessamento

| Situação | O que fazer |
|---|---|
| Capturas chegaram com até 3 dias de atraso | Nada: o `lookback_days` (3) já cobre. |
| Um dia de ingestão foi recarregado há mais de 3 dias | Recarregue a partição e aumente a janela: `dbt build --select fct_fare_capture+ --vars '{lookback_days: 10}'`. A janela conta a partir da maior data de ingestão já processada; use dias suficientes para alcançar o dia recarregado. Se o dia for mais antigo que a janela de testes (14 dias), rode também os testes completos (seção 3). |
| Mudou a lógica de um modelo incremental | `dbt build --select nome_do_modelo+ --full-refresh`. O `+` reconstrói também o que depende dele. |
| Correção retroativa de cadastro (rota, empresa) | `dbt build --select snap_routes+ snap_competitors+ --full-refresh`. O snapshot diário é incremental e só aplica a versão nova às datas antigas com `--full-refresh` ([ADR 0004](adr/0004-historico-de-cadastros.md)). |
| Um concorrente reenviou um período inteiro | Recarregue os dias com `load_to_bigquery.py --start ... --end ...` e rode o incremental com `lookback_days` cobrindo o período. Depois, rode os testes completos (seção 3). |
| Dúvida sobre o que um comando vai rodar | `dbt ls --select <seleção>` antes do `build`. |

A carga bruta é idempotente: rodar o `load_to_bigquery.py` de novo para o mesmo
dia substitui a partição em vez de duplicar.

## 3. Quando algo falha

### Contract (erro no build)

Mensagem: *"This model has an enforced contract that failed"*. Vale para
`fct_fare_capture` e `agg_fare_curve`.

- O contract é verificado **antes** de gravar: a tabela daquele modelo continua
  com a versão anterior e os modelos seguintes ficam como `skipped`.
- Os modelos anteriores na linhagem que já rodaram ficam atualizados. Por isso o
  painel só deve ser atualizado depois de um `build` sem erro (seção 3, "O que
  uma falha deixa para trás").
- A mensagem lista a coluna e o tipo esperado x o recebido.
- Causa mais comum: mudança na origem (coluna renomeada, tipo diferente). Confira
  o teste `raw_price_captures_has_expected_columns`, que falha junto se a
  coluna sumiu do `raw`.
- Correção: ajuste o cast no staging. Só altere o contract em `_marts.yml` se a
  mudança for intencional, porque o painel e a camada semântica dependem dele.

### Schema da fonte (`has_expected_columns`, erro)

A tabela `raw.price_captures` perdeu uma coluna que o staging usa. Confira com o
time de coleta antes de mexer no dbt: quase sempre é mudança no scraper.

### Volume por concorrente (`capture_volume_within_baseline`, alerta)

Um dos 7 últimos dias completos de algum concorrente ficou fora da faixa de 0,5
a 2 vezes a média dos 7 dias anteriores (dia sem dados conta como zero).

```sql
select competitor_id, _ingest_date, count(*) as capturas
from `competitor-price-history.raw.price_captures`
where _ingest_date >= date_sub(current_date(), interval 14 day)
group by 1, 2
order by 1, 2;
```

- **Queda ou zero:** scraper parado ou arquivo que não chegou. Recarregue o dia
  quando o arquivo chegar (seção 2).
- **Pico:** reenvio em massa. A deduplicação da `fct_fare_capture` (vale a versão
  ingerida por último) evita linhas repetidas nas fatos, mas confirme a origem.
- **Feriado ou rota nova:** variação real; registre e não faça nada.

O teste é alerta, não erro, de propósito: um concorrente fora do ar não deve
impedir a atualização dos outros.

### Atualização da fonte (`dbt source freshness`)

Alerta com 2 dias sem ingestão e erro com 4. Com os dados sintéticos, o alerta
aparece alguns dias depois da geração: gere e carregue novos dias com
`generate_data.py --end` e `load_to_bigquery.py --start/--end`.

### Outros testes com erro

Grão duplicado, sobreposição de períodos ou dimensão sem correspondência indicam
erro de lógica, não de dado. Para ver as linhas:

```bash
dbt test --select nome_do_teste --store-failures
```

As linhas ficam no dataset `dev_dbt_test__audit`.

### O que uma falha deixa para trás

Contracts e testes protegem coisas diferentes:

- **Contract:** valida a estrutura (nomes, tipos e not null) **antes** de gravar.
  Se falha, a tabela daquele modelo não muda.
- **Teste de dados:** roda **depois** que o modelo foi gravado. Se falha com
  severidade `error`, os modelos seguintes ficam como `skipped`, mas a tabela
  testada já está atualizada com o dado reprovado.

Um `build` com erro pode deixar a camada de marts parcialmente atualizada. O
painel do Power BI importa os dados, então só deve ser atualizado depois de um
`build` sem erro. Hoje a atualização é manual; na arquitetura agendada, ela vira
o último passo do Workflow e só roda se o `build` passou
([ADR 0005](adr/0005-arquitetura-operacional.md)).

### Verificação completa dos testes

Nas cargas incrementais, os testes de unicidade das fatos e o de variação
extrema olham só os últimos 14 dias, contados da data de hoje. Uma recarga ou um
reenvio com capturas mais antigas que isso reconstrói as partições antigas, mas
essas partições ficam fora da janela. Depois de um backfill ou de uma recarga
antiga, teste as tabelas inteiras sem reconstruir nada:

```bash
dbt test --vars '{test_window_days: null}'
```

A evolução seria usar nos testes as mesmas datas afetadas que o incremental
reprocessou, em vez de uma janela fixa a partir de hoje.

## 4. Os 3 alertas esperados

| Teste | Linhas | Por que é esperado |
|---|---|---|
| `captures_outside_our_routes` | 7.200 | O gerador inclui rotas fora da nossa malha, como um scraper real. A linha fica na fato com `route_id` nulo e sai das análises por rota. |
| `captures_with_unknown_service_class` | 6.480 | Um rótulo de classe que não está no seed `service_class_map`. Em produção, a correção é incluir o rótulo no seed. |
| `captures_after_departure_time` | 2.926 | Captura registrada depois do horário da partida (no fuso local). Fica na `fct_fare_capture` e sai do snapshot diário. |

Se o número de linhas mudar muito sem mudança no gerador, investigue: é o
primeiro sinal de uma grafia nova ou de um problema de fuso.

Outros alertas possíveis, que não aparecem com os dados padrão:
`capture_volume_within_baseline`, `assert_no_extreme_fare_jump` (variação acima
de 50% de um dia para o outro) e `sold_out_without_price`.

## 5. Custos

Travas que já existem:

- `maximum_bytes_billed` de 10 GB em todos os targets (`dbt/profiles.yml`): a
  consulta que passar disso falha antes de cobrar.
- `require_partition_filter` na tabela bruta.
- Carga por load job (gratuita).
- Alerta de orçamento no projeto do Google Cloud.

Bytes por modelo na última execução: consulta da seção 1. Para o projeto todo:

```sql
-- consultas dos últimos 7 dias, por usuário e dia
select date(creation_time) as dia, user_email,
       count(*) as consultas,
       round(sum(total_bytes_billed) / pow(1024, 3), 2) as gib_faturados
from `region-us`.INFORMATION_SCHEMA.JOBS_BY_PROJECT
where creation_time >= timestamp_sub(current_timestamp(), interval 7 day)
  and job_type = 'QUERY'
group by 1, 2
order by 1 desc;
```

O nível gratuito do BigQuery é de 1 TiB de consulta por mês. Medido no
`pipeline_execution_log`, antes da janela de testes, um
`dbt build --select fct_fare_capture+` incremental processava cerca de 950 MiB:
116 MiB nos modelos e 832 MiB nos testes, porque os testes liam as tabelas
inteiras. Os quatro maiores (unicidade da `fct_fare_capture` e do snapshot
diário e `assert_no_extreme_fare_jump`) somavam 458 MiB e agora olham só os
últimos `test_window_days` dias (14) nas cargas incrementais
(`dbt/macros/test_window.sql`). Com a janela, os testes caíram para 443 MiB
por execução incremental (-47%); o que sobra vem dos testes que ainda leem as
tabelas inteiras (relacionamentos, not null e expressões por linha), que podem
receber a mesma janela se o custo crescer. A carga completa (`--full-refresh`) e
o CI continuam testando as tabelas inteiras. O valor cobrado de
fato aparece em **Faturamento > Relatórios**, filtrando pelo projeto.

Referência de bytes por modelo (carga completa x incremental): seção
[Execução no BigQuery](../README.md#execução-no-bigquery) do README.

## 6. Execução em contêiner

```bash
docker build -t price-history-dbt .
docker run --rm \
  -e GCP_PROJECT=competitor-price-history -e DBT_DATASET=dev \
  -v "$HOME/.config/gcloud:/home/dbt/.config/gcloud:ro" \
  price-history-dbt build
```

O último argumento é o comando do dbt (`build`, `source freshness`,
`build --select fct_fare_capture+`...). A arquitetura de destino, com o
contêiner agendado no Google Cloud, está no
[ADR 0005](adr/0005-arquitetura-operacional.md).
