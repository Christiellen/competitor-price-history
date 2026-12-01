# Tarifas da Concorrência - dbt + BigQuery + Power BI

Pipeline analítico para uma viação que monitora as tarifas dos concorrentes:
leva as capturas de preço para o BigQuery, modela o histórico com dbt (modelo
dimensional, carga incremental por partição, snapshots, contracts, testes de
qualidade e volume, teste unitário e camada semântica) e entrega um painel Power BI que compara a nossa tarifa com a do
mercado **na mesma antecedência**.

Os dados são sintéticos, mas reproduzem os problemas reais desse tipo de fonte:

- cada site escreve a cidade e a classe de um jeito (`SAO PAULO (TIETE)/SP`,
  `São Paulo - SP`, `SEMILEITO`, `Semi Leito`);
- o mesmo preço é capturado várias vezes, há reenvios com preço corrigido e
  capturas que chegam com dias de atraso;
- saídas esgotadas vêm sem preço, e esgotamento é informação de demanda, não
  dado ruim;
- rotas fora da nossa malha e rótulos de classe desconhecidos aparecem no meio;
- um concorrente pratica tarifa fixa, os outros fazem precificação dinâmica;
- algumas capturas ficam registradas depois do horário da partida (relógio do
  scraper adiantado), e não podem ser tratadas como tarifa à venda.

## Arquitetura

```mermaid
flowchart LR
    G[generate_data.py<br/>Parquet por data de ingestão] --> L[load_to_bigquery.py<br/>load job por partição]
    L --> R[(raw.price_captures<br/>partição: _ingest_date)]
    SEED[seed: service_class_map] --> F1
    R --> S[staging<br/>tipos, textos, data local]
    S --> F1[fct_fare_capture<br/>incremental + contract]
    F1 --> F2[fct_fare_snapshot_daily<br/>incremental]
    F2 --> I[int_fare_changes<br/>LAG + períodos]
    I --> F3[fct_fare_interval]
    F2 --> A[agg_fare_curve<br/>contract]
    A --> SL[camada semântica<br/>métricas MetricFlow]
    A --> PBI[Power BI]
    RC[(raw.routes<br/>raw.competitors)] --> SN[snapshots<br/>SCD tipo 2]
    F2 --> PBI
    F3 --> PBI
```

| Camada | Ferramenta | Pasta |
|---|---|---|
| Geração e ingestão | Python, PyArrow, google-cloud-bigquery | `ingestion/` |
| Transformação e testes | dbt Core + dbt-bigquery + dbt_utils | `dbt/` |
| Integração contínua | GitHub Actions | `.github/workflows/` |
| Visualização | Power BI | `powerbi/` |

### Linhagem no dbt docs

Das fontes `raw` ao painel e às métricas da camada semântica (`dbt docs`,
seleção `+agg_fare_curve+`):

![Linhagem do projeto no dbt docs](docs/img/linhagem.png)

Cada mart publica grão, dono, SLA e contexto para agentes de IA, além do
contract, da partição e do cluster:

![Metadados do agg_fare_curve no dbt docs](docs/img/agg_fare_curve_detalhes.png)

## Painel Power BI

Quatro páginas, no projeto [`powerbi/painel-tarifas/`](powerbi/painel-tarifas/)
(formato `.pbip`, versionado como texto). Montagem, relacionamentos e medidas em
[`powerbi/README.md`](powerbi/README.md).

**Visão geral:** índice de tarifa (mercado ÷ nós), variação na última semana de
capturas, rotas em que estamos acima de todos os concorrentes e evolução do
índice só para saídas com a curva de antecedência completa.

![Visão geral](docs/img/painel-visao-geral.png)

**Curva de antecedência:** nossa tarifa x mercado de 60 dias antes até o dia da
viagem, diferença por faixa de antecedência, esgotamento e distância para o
concorrente mais barato por rota (comparação linha a linha).

![Curva de antecedência](docs/img/painel-curva-antecedencia.png)

**Concorrentes:** quem muda a tarifa (e quem pratica tarifa fixa), quem lidera
em preço entre os concorrentes, preço x esgotamento e tarifa por classe.

![Concorrentes](docs/img/painel-concorrentes.png)

**Saída (detalhe):** a evolução da tarifa de cada empresa numa saída escolhida,
em degraus, e o histórico de vigência de cada preço (`[valid_from, valid_to)`).

![Saída (detalhe)](docs/img/painel-saida-detalhe.png)

## Modelagem

| Modelo | Grão | Materialização |
|---|---|---|
| `fct_fare_capture` | uma captura: concorrente, rota, saída (data e hora), classe, momento da captura | incremental, `insert_overwrite`, partição por `capture_date`, cluster por rota, data da saída e concorrente, contract |
| `fct_fare_snapshot_daily` | concorrente x rota x saída x classe x dia de captura (última captura do dia) | incremental, `insert_overwrite`, partição por `capture_date` |
| `fct_fare_interval` | período de mesma tarifa (ou de esgotamento) de uma saída | incremental, `insert_overwrite`, partição diária por `departure_date` |
| `agg_fare_curve` | rota x classe x data da saída x antecedência: nossa tarifa x mercado | incremental, `insert_overwrite`, partição por `departure_date`, contract |
| `dim_departure` | uma saída: empresa x rota x classe x data e hora, com chave `INT64` (`FARM_FINGERPRINT`) e resumo da saída | incremental, `insert_overwrite`, partição diária por `departure_date` |
| `dim_route`, `dim_service_class`, `dim_competitor`, `dim_date` | um registro por chave | tabela |
| `snap_routes`, `snap_competitors` | uma versão de cada cadastro (SCD tipo 2) | snapshot, estratégia `check` |
| `dim_route_history`, `dim_competitor_history` | uma versão de cada cadastro por dia de vigência, `[valid_from, valid_to)` | tabela, gerada pela macro `scd2_history` |

Decisões principais:

- **Duas datas, um conceito central.** Toda captura tem a data da captura e a
  data da saída. A diferença entre elas é a **antecedência**, o eixo da
  precificação no rodoviário: a tarifa sobe conforme a saída se aproxima.
  Comparar a nossa tarifa com a do concorrente só faz sentido na mesma
  antecedência, e é esse o grão da `agg_fare_curve`.
- **Partição por data de captura na fato de capturas.** A carga diária toca só
  as datas capturadas. Particionar por data da saída obrigaria cada carga a
  reescrever dezenas de partições, porque o scraper consulta saídas de até 60
  dias à frente. O cluster por rota e data da saída compensa nas consultas por
  saída, e o mart de curva, que é incremental por data da saída, é particionado por
  data da saída, que é como o painel filtra.
- **Fato de intervalos.** O preço de uma saída muda ao longo das capturas. A
  `fct_fare_interval` guarda cada período de mesma tarifa como intervalo
  semiaberto `[valid_from, valid_to)` ([ADR 0003](docs/adr/0003-intervalos-semiabertos.md)):
  com os dados padrão, 2,2 milhões de linhas diárias viram 424 mil
  períodos (4,7 por saída em média). "Esgotado" é um estado próprio: a saída que
  esgota e volta a ter assento gera períodos novos.
- **Gaps and islands.** `LAG` compara o estado da tarifa com o anterior, uma
  soma acumulada das mudanças numera o período, e o `GROUP BY` no período gera o
  intervalo. Um teste unitário do dbt cobre os casos de preço que volta a um
  valor antigo e de esgotamento.
- **De-para de cidades e classes.** A grafia de cada site é convertida para a
  nossa cidade (tabela de aliases) e a nossa classe (seed versionado). O que não
  converte fica na fato de capturas, com chave nula, e gera alerta, em vez de
  sumir em silêncio.
- **Data local.** `captured_at` é TIMESTAMP (UTC). A data da captura é calculada
  em `America/Sao_Paulo`: uma captura às 22h já é o dia seguinte em UTC.
  `departure_at` é DATETIME, sem fuso, como aparece no site.
- **Dinheiro em NUMERIC**, não FLOAT.
- **Chave da saída em INT64.** A `dim_departure` liga o snapshot diário e os
  períodos de tarifa pela mesma saída (`departure_key`, gerada pela macro
  `departure_key` com `FARM_FINGERPRINT`). Chave inteira, e não o hash em texto
  do `generate_surrogate_key`, porque no Power BI ela comprime melhor e deixa
  relacionamentos e `DISTINCTCOUNT` mais baratos. Um teste no grão natural pega
  uma eventual colisão do hash.
- **Cadastro na data do fato.** Os snapshots guardam cada versão de rotas e
  empresas; a macro `scd2_history` transforma cada snapshot numa dimensão por
  data, e o snapshot diário de tarifas traz o canal da empresa **vigente na data
  da captura** por join de intervalo. A primeira versão vale desde o início da
  série, porque o snapshot começou depois das capturas
  ([ADR 0004](docs/adr/0004-historico-de-cadastros.md)).

## Carga incremental

A tabela bruta é particionada por **data de ingestão**; as fatos, por **data de
captura**. Uma captura atrasada chega numa ingestão posterior, mas pertence a
uma partição de captura antiga. Por isso o incremental não usa "linhas novas":
usa **datas de captura afetadas** (`dbt/macros/incremental_dates.sql`):

1. ponto de corte = maior data de ingestão já processada − `lookback_days` (padrão 3);
2. datas afetadas = datas de captura que receberam alguma linha a partir do corte;
3. o modelo reprocessa essas datas por inteiro, e o `insert_overwrite` substitui
   só essas partições.

A `fct_fare_interval`, o `agg_fare_curve` e a `dim_departure` seguem a mesma ideia no outro eixo:
**datas de saída afetadas**. Uma captura nova de uma saída pode estender o
último período de tarifa ou mudar a média do mercado daquela saída, então todas
as linhas da data de saída são recalculadas e a partição diária é substituída.
Dois cuidados:

- a partição da `fct_fare_interval` passou de mensal para **diária**: com
  partição mensal, o `insert_overwrite` apagaria as outras saídas do mês;
- a janela do `int_fare_changes` inclui `departure_date` na partição. O
  resultado não muda (a data deriva de `departure_at`), mas o BigQuery passa a
  aplicar o filtro de datas de saída antes da janela e a aproveitar o cluster.

As datas são calculadas antes do modelo (`run_query`) e entram no SQL como
literais. Filtros constantes garantem o partition pruning no BigQuery, o que não
acontece com uma subquery.

A carga bruta também é idempotente: cada arquivo vai para a sua partição
(`price_captures$AAAAMMDD`) com `WRITE_TRUNCATE`. Rodar de novo substitui, não
duplica.

## Qualidade

| Verificação | Onde | Severidade |
|---|---|---|
| **Contract** (nomes, tipos e not null das colunas) | `fct_fare_capture`, `agg_fare_curve` | erro no build |
| **Teste unitário** dos períodos de tarifa | `int_fare_changes` | erro |
| Grão único (`unique_combination_of_columns`) | todas as fatos e a curva | erro |
| Integridade com as dimensões | fatos | erro |
| Nenhuma captura em data posterior à da saída | `fct_fare_capture` | erro |
| Captura depois do **horário** da saída (comparado no horário local); a linha fica na fato e sai do snapshot diário | `fct_fare_capture` | alerta |
| Toda linha do snapshot diário encontra a versão do cadastro da empresa vigente na data da captura | `fct_fare_snapshot_daily` | erro |
| Versões das dimensões históricas encadeadas, sem buraco nem sobreposição, e no máximo uma vigente por chave | `tests/assert_history_versions_are_contiguous.sql` | erro |
| Preço presente e positivo quando não está esgotado (preço nulo reprova) | `fct_fare_capture` | erro |
| Períodos sem sobreposição | `tests/assert_fare_intervals_do_not_overlap.sql` | erro |
| Rota fora da malha ou grafia desconhecida | `fct_fare_capture.route_id` | alerta |
| Rótulo de classe fora do seed | `fct_fare_capture.class_code` | alerta |
| Variação de tarifa acima de 50% de um dia para o outro | `tests/assert_no_extreme_fare_jump.sql` | alerta |
| Atualização da fonte (`source freshness`) | `raw.price_captures` | alerta em 2 dias, erro em 4 |
| **Schema da fonte**: colunas esperadas pelo staging (`has_expected_columns`) | `raw.price_captures` | erro |
| **Volume por concorrente**: cada um dos 7 últimos dias completos x média dos 7 anteriores, faixa de 0,5 a 2, com calendário contínuo (dia sem dados conta como zero) (`volume_vs_baseline`) | `fct_fare_capture` | alerta |
| **Somas exatas fecham com as médias da linha** (tolerância do arredondamento) | `agg_fare_curve` | erro |

Anomalias de preço e de-paras faltando são **alerta**: podem ser feriado ou
rota nova e devem ser investigados antes de parar a carga.

Os dois testes genéricos novos ficam em `dbt/tests/generic/` e servem para
qualquer modelo. O contract protege o que publicamos; o teste de schema protege
o que recebemos; o de volume pega o scraper de um concorrente que parou, um dia
que não chegou ou um reenvio em massa, que passam por todos os outros testes.

## Camada semântica e contexto para IA

- **Métricas** (`dbt/models/marts/_semantic.yml`, MetricFlow): tarifa média nossa
  e do mercado, índice de preço e taxas de esgotamento, definidas uma vez como
  razão de somas exatas, gravadas no mart sem arredondamento. A média das médias por linha dá número errado assim que se
  agrega mais de uma rota ou dia; as medidas DAX do painel usam as mesmas
  fórmulas. Decisão registrada no [ADR 0002](docs/adr/0002-metricas-na-camada-semantica.md).
- **Metadados estruturados**: cada mart declara em `meta` o grão, o dono, o SLA
  e um `ai_context` (quando usar a tabela e o erro mais provável, como a
  semântica semiaberta de `valid_from`/`valid_to`). Termos de
  negócio ficam em doc blocks (`_docs.md`). Tudo vai para o `manifest.json`.
- **[`docs/ai-context.md`](docs/ai-context.md)**: regras para um agente (LLM)
  consultar os dados sem alucinar - qual tabela, como agregar, o que é nulo,
  qual das duas datas usar.
- **Exposures** (`_exposures.yml`): o painel aparece na linhagem do dbt docs, e
  `dbt ls --select +exposure:painel_tarifas_concorrencia` lista tudo de que ele depende.

## Padrões do time

- [`docs/convencoes-modelagem.md`](docs/convencoes-modelagem.md): camadas,
  nomes, o que toda fato precisa declarar, quando usar incremental e severidade
  dos testes.
- [`docs/adr/`](docs/adr/): decisões de arquitetura (partição da fato de
  capturas, métricas na camada semântica, intervalos semiabertos, histórico de
  cadastros, arquitetura operacional).

## Operação

- **[Runbook](docs/runbook.md):** carga diária e completa, reprocessamento de um
  período, o que fazer quando um contract ou o teste de volume falha, os 3
  alertas esperados e como conferir os custos.
- **Registro de execuções:** um hook `on-run-end` grava cada nó executado
  (status, linhas, bytes, duração, job do BigQuery e mensagem) em
  `<dataset>_meta.pipeline_execution_log`, particionada pela data da execução.
- **Contêiner:** o `Dockerfile` empacota o dbt-bigquery e o projeto; a mesma
  imagem roda no computador e seria o Cloud Run Job da arquitetura agendada.
- **[ADR 0005](docs/adr/0005-arquitetura-operacional.md):** desenho de produção
  com Cloud Scheduler, Cloud Workflows, Cloud Run Job, Workload Identity
  Federation e Cloud Monitoring, e por que ele não está implantado: os dados são
  sintéticos e não há fonte nova chegando todo dia.

## Execução no BigQuery

Resultado com os dados padrão (180 dias, 2.467.752 capturas):

| Execução | Resultado |
|---|---|
| `dbt build --full-refresh` (carga completa) | 94 nós: 90 aprovados, 3 alertas, 0 erros, em cerca de 1,5 min |
| `dbt build --select fct_fare_capture+` (incremental) | 49 nós: 45 aprovados, 3 alertas, 0 erros; 4 datas de captura e 39 datas de saída afetadas reprocessadas |
| `dbt source freshness` | aprovado |

Os três alertas são os previstos: 7.200 capturas fora da nossa malha e 6.480 com
rótulo de classe desconhecido, exatamente o que o gerador injeta, e 2.926
capturas registradas depois do horário da partida, que ficam na fato de capturas
e saem do snapshot diário.

| Modelo | Linhas | Carga completa | Incremental | Redução |
|---|---|---|---|---|
| `fct_fare_capture` | 2,4 milhões | 247,6 MiB | 22,7 MiB | 11x |
| `fct_fare_snapshot_daily` | 2,2 milhões | 272,3 MiB | 14,4 MiB | 19x |
| `fct_fare_interval` | 423,4 mil | 166,8 MiB | 14,8 MiB | 11x |
| `agg_fare_curve` | 498,8 mil | 132,8 MiB | 24,9 MiB | 5x |
| `dim_departure` | 90,4 mil | 170,1 MiB | 5,0 MiB | 34x |

O incremental por datas afetadas processa de 5 a 34 vezes menos bytes que a
carga completa. O `agg_fare_curve` ganha menos porque lê o snapshot diário pela
data da saída, que é a segunda coluna do cluster (a partição é por data de
captura): o BigQuery descarta menos blocos. O ganho cresce com o histórico,
porque as datas afetadas continuam sendo poucas enquanto a tabela aumenta.

## Custo

- Carga por load job (gratuita), não por streaming.
- `require_partition_filter` na tabela bruta: nenhuma consulta lê o histórico
  inteiro sem querer.
- `maximum_bytes_billed` de 10 GB em todos os targets do dbt (`dbt/profiles.yml`).
- O Power BI lê a curva agregada, não a fato de capturas.
- **Janela de testes:** o `pipeline_execution_log` mostrou que, numa carga
  incremental, os testes processavam 832 MiB e os modelos 116 MiB, porque os
  testes liam as tabelas inteiras. Os quatro testes mais pesados (unicidade das
  fatos e variação extrema de tarifa) passaram a olhar só os últimos 14 dias nas
  cargas incrementais, e os testes caíram de 832 para 443 MiB (-47%) por
  execução. A carga completa e o CI continuam testando tudo
  (`dbt/macros/test_window.sql`).

`dbt/analyses/custo_particao_cluster.sql` traz as consultas para medir o efeito
da partição e do cluster (fato inteira x uma semana de captura x uma semana com
filtro de rota e data da saída). Os bytes processados de cada modelo, na carga
completa e na incremental, estão em [Execução no BigQuery](#execução-no-bigquery).

## Como rodar

### 1. Google Cloud

1. Crie um projeto no Google Cloud e ative a API do BigQuery.
2. Ative o faturamento e crie um **alerta de orçamento** baixo. O nível gratuito
   do BigQuery (1 TiB de consulta por mês e 10 GiB de armazenamento) cobre este
   projeto. No **sandbox** (sem faturamento) a carga funciona, mas os modelos
   incrementais não, porque o sandbox não permite DML (`MERGE`).
3. Autentique: `gcloud auth application-default login`.

### 2. Dados

```bash
cd ingestion
python -m venv .venv && source .venv/bin/activate   # Windows: .venv\Scripts\activate
pip install -r requirements-dev.txt
pytest -q tests

python generate_data.py --out ../data --days 180
python load_to_bigquery.py --project SEU_PROJETO --data ../data
```

Com os valores padrão: 2,47 milhões de capturas de 5 empresas em 24 rotas e 378
serviços regulares, em 183 arquivos (43 MB em Parquet). Para simular a carga
diária, use `--start` e `--end` no `load_to_bigquery.py`.

### 3. dbt

```bash
cd dbt
pip install "dbt-bigquery>=1.10,<2"
export GCP_PROJECT=SEU_PROJETO DBT_DATASET=dev DBT_PROFILES_DIR=.
dbt deps
dbt build                                  # seed + snapshots + modelos + contracts + testes
dbt build --select fct_fare_capture+       # segunda execução: caminho incremental
dbt source freshness
dbt docs generate && dbt docs serve        # documentação e linhagem
```

Os modelos ficam nos datasets `dev_staging`, `dev_intermediate`, `dev_marts` e
`dev_reference` (seed).

### 4. Power BI

Abra `powerbi/painel-tarifas/painel-tarifas.pbip` no Power BI Desktop, entre com
a conta Google no conector do BigQuery e clique em **Atualizar**. O projeto
aponta para o dataset `dev_marts` do projeto `competitor-price-history`; para
usar o seu, troque o projeto de faturamento e o dataset nas consultas (Página
Inicial > Transformar dados).

[`powerbi/README.md`](powerbi/README.md) explica a conexão, o modelo com a data
em dois papéis, as medidas DAX e o layout das páginas.

### 5. CI

O workflow `.github/workflows/ci.yml` roda em todo pull request:

1. `pytest` do gerador;
2. `dbt parse --warn-error`, que roda sempre, sem warehouse, e valida Jinja,
   refs, YAML, snapshots, exposures e o manifesto semântico;
3. `dbt build` completo num dataset temporário (`ci_<número do PR>`);
4. segunda execução dos incrementais, para validar o caminho `is_incremental()`;
5. remoção dos datasets temporários.

Para ativar o passo do dbt:
- crie uma service account com os papéis **BigQuery Data Editor** e **BigQuery Job User**;
- no GitHub, em *Settings > Secrets and variables > Actions*, crie o segredo
  `GCP_SA_KEY` (JSON da chave) e a variável `GCP_PROJECT`.

Sem a variável `GCP_PROJECT`, o CI roda os testes do gerador e o `dbt parse`.

## Próximos passos

- Histórico de vendas e ocupação da nossa empresa, para cruzar tarifa do mercado com demanda.
- Tempo de reação: quanto tempo o concorrente leva para responder a uma mudança nossa.
- Slim CI com `state:modified+` comparando com o manifesto da `main`.
- Janela de testes pelas mesmas datas afetadas que o incremental reprocessou, em
  vez dos últimos 14 dias a partir de hoje. Até lá, um backfill de datas antigas
  pede `dbt test --vars '{test_window_days: null}'` (runbook).
- Implantar a arquitetura agendada do ADR 0005: imagem da ingestão, Workload
  Identity Federation no lugar do segredo `GCP_SA_KEY` do CI e atualização do
  Power BI só depois de um `build` sem erro.
- Captura de mudanças (CDC) a partir do banco de origem, em vez de arquivos.
- Power BI lendo a camada semântica diretamente, sem repetir as fórmulas em DAX.
- Cobertura real da curva de antecedência por saída (`days_captured` e
  `max_days_before_departure` da `dim_departure`, com cobertura mínima
  documentada), no lugar da janela de 60 dias usada no gráfico de evolução do
  índice. A janela funciona com os dados sintéticos porque o gerador captura
  todas as rotas igualmente, mas não garante cobertura com um scraper real.
- Agente de perguntas em linguagem natural sobre as métricas, usando `docs/ai-context.md`.

## Estrutura

```
competitor-price-history/
├── ingestion/
│   ├── generate_data.py
│   ├── load_to_bigquery.py
│   └── tests/
├── dbt/
│   ├── models/{staging,intermediate,marts}/
│   │   └── marts/{_semantic,_exposures}.yml, _docs.md
│   ├── snapshots/_snapshots.yml
│   ├── seeds/service_class_map.csv
│   ├── macros/{incremental_dates,antecedence_band,scd2_history,departure_key,
│   │           log_pipeline_execution,test_window}.sql
│   ├── tests/generic/{volume_vs_baseline,has_expected_columns}.sql
│   ├── tests/
│   ├── analyses/
│   ├── dbt_project.yml
│   └── profiles.yml
├── docs/
│   ├── ai-context.md
│   ├── convencoes-modelagem.md
│   ├── runbook.md
│   └── adr/
├── powerbi/
│   ├── painel-tarifas/        (projeto .pbip: relatório e modelo semântico em texto)
│   ├── README.md
│   ├── medidas.dax
│   └── tema-precos.json
├── Dockerfile                 (imagem de execução do dbt)
└── .github/workflows/ci.yml
```

Distâncias entre cidades são aproximadas; empresas concorrentes são fictícias.
