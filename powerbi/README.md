# Painel Power BI - Tarifas da Concorrência no Rodoviário

O painel lê a camada `marts` gerada pelo dbt no BigQuery. Toda a regra de
negócio (deduplicação, de-para de cidades e classes, antecedência, períodos de
tarifa, posição frente ao mercado) fica no dbt: o Power BI só relaciona as
tabelas e calcula as medidas.

| Arquivo | Conteúdo |
|---|---|
| `painel-tarifas/` | Projeto do painel (`.pbip`): relatório e modelo semântico em texto (TMDL) |
| `medidas.dax` | Todas as medidas DAX, comentadas (as mesmas da tabela `_Medidas` do projeto) |
| `tema-precos.json` | Tema de cores e fontes (Design > Temas > Procurar temas) |

O painel é versionado como **Projeto do Power BI (.pbip)**, que guarda páginas,
tabelas, relacionamentos e medidas em arquivos de texto: dá para revisar
mudanças no Git. O cache com os dados importados (`.pbi/cache.abf`) fica fora do
repositório; ao abrir o projeto, clique em **Atualizar**.

## 1. Conectar ao BigQuery

1. Power BI Desktop > **Obter dados** > **Google BigQuery** > entrar com a conta Google.
2. Navegue até `<seu-projeto>` > `<dataset>_marts` (por exemplo `dev_marts`).
3. Selecione as tabelas e clique em **Transformar dados**:

| Tabela no BigQuery | Nome no Power BI | Papel |
|---|---|---|
| `agg_fare_curve` | `Curva` | fato principal: rota x classe x saída x antecedência |
| `fct_fare_snapshot_daily` | `Tarifa` | fato: empresa x saída x classe x dia de captura |
| `fct_fare_interval` | `Periodo` | fato: períodos de mesma tarifa |
| `dim_route` | `Rota` | dimensão |
| `dim_service_class` | `Classe` | dimensão |
| `dim_competitor` | `Empresa` | dimensão (inclui a nossa, `is_own_company`) |
| `dim_departure` | `Saida` | dimensão de saídas (empresa x rota x classe x data e hora) |
| `dim_date` | `DataSaida` | dimensão de datas, papel "data da saída" |
| `dim_date` (Referência) | `DataCaptura` | dimensão de datas, papel "data da captura" |

Para o segundo papel da data, clique com o botão direito em `DataSaida` no
Power Query > **Referência** e renomeie para `DataCaptura`.

**Import x DirectQuery.** Com o volume padrão (cerca de 500 mil linhas na curva
e 2,2 milhões no snapshot), **Import** é a melhor escolha. Com o volume real,
importe a `Curva` com **atualização incremental** (parâmetros `RangeStart` e
`RangeEnd` filtrando `departure_date`, o que aproveita a partição) e deixe a
`Tarifa` em DirectQuery ou fora do modelo.

## 2. Modelo

Marque `DataSaida` como tabela de datas (coluna `date_day`).

```
DataSaida[date_day]    1 ──* Curva[departure_date]
DataCaptura[date_day]  1 ──* Curva[capture_date]
DataSaida[date_day]    1 ──* Tarifa[departure_date]
DataCaptura[date_day]  1 ──* Tarifa[capture_date]
DataSaida[date_day]    1 ──* Periodo[departure_date]
Rota[route_id]         1 ──* Curva[route_id]        (e Tarifa, Periodo)
Classe[class_code]     1 ──* Curva[class_code]      (e Tarifa, Periodo)
Empresa[competitor_id] 1 ──* Tarifa[competitor_id]  (e Periodo)
Empresa[competitor_id] 1 ┄┄* Curva[cheapest_competitor_id]   (INATIVO)
Saida[departure_key]   1 ──* Tarifa[departure_key]
Saida[departure_key]   1 ──* Periodo[departure_key]
```

Todos com filtro em direção única, das dimensões para as fatos.

A `Saida` não se liga a `Rota`, `Classe` nem `Empresa`: esses filtros já chegam
às fatos direto, e um segundo caminho deixaria o modelo ambíguo. Por isso a
`Saida` serve para filtrar por horário e para os atributos da saída, e a
contagem de saídas usa `DISTINCTCOUNT ( Tarifa[departure_key] )`. Na
segmentação de horário (`Saida[departure_time]`), o filtro de visual
"Horário disponível no recorte = 1" faz a lista mostrar só os horários que
existem na rota, classe e data selecionadas (a medida leva esses filtros à
`Saida` com `TREATAS`).

Ajustes de coluna:
- Oculte as chaves (`*_id`, `*_key`) e `ingested_at`.
- `Curva[antecedence_band]`: classificar por `antecedence_band_order`.
- `DataSaida[month_short_pt]`: classificar por `month`; `day_name_pt`: por `day_of_week`.
- Preços em moeda (R$), `price_index` com 3 casas, medidas de % em percentual.

## 3. Medidas

O projeto `painel-tarifas/` já traz a tabela `_Medidas` com as 27 medidas, em
pastas (Visão geral, Curva de antecedência, Esgotamento, Concorrentes, Textos
dinâmicos, Saída (detalhe)). O arquivo `medidas.dax` tem as mesmas medidas,
comentadas. As principais:

| Medida | Leitura |
|---|---|
| `Índice de Tarifa` | tarifa média do mercado ÷ a nossa, na mesma antecedência, só nas linhas em que os dois lados têm tarifa. Acima de 1, o mercado está mais caro |
| `Diferença do Mercado` | o índice em diferença percentual (índice - 1), para gráficos que divergem a partir de zero. Vazio quando não há comparação |
| `Variação do Índice (7 dias)` | índice das capturas da última semana menos o da semana anterior (tempo da captura). Vazio se faltar uma das semanas |
| `% Mais Caros que Todos` | em quanto das combinações comparáveis estamos acima de todos os concorrentes |
| `Distância para o Mais Barato` | quanto estamos acima (ou abaixo) do concorrente mais barato, comparando linha a linha |
| `Saídas Monitoradas` | saídas únicas: `DISTINCTCOUNT ( Tarifa[departure_key] )` |
| `Observações de Tarifa` | volume capturado: uma observação por empresa, saída e dia de captura |
| `Taxa de Esgotamento` | sinal de demanda: quem esgota mais e com que antecedência |
| `Mudanças por Saída` | quem pratica precificação dinâmica (perto de zero = tarifa fixa) |
| `Vezes que Foi o Mais Barato` | qual concorrente lidera em preço (a nossa empresa não entra) |

Medidas que podem não ter dado devolvem vazio, nunca um número calculado sobre
vazio: no DAX, `BLANK() - 1` vale -1 e apareceria como -100%.

## 4. Páginas

Todas as páginas têm cabeçalho com `Data da Última Captura` (que ignora os
filtros). As páginas 1 a 3 têm segmentações sincronizadas de classe, rota e
período da saída. A página 4 tem segmentações próprias, sem sincronização,
porque investiga uma saída específica e não deve herdar o recorte amplo das
outras páginas.

**Visão geral**
- Título dinâmico: `Título Índice` (mercado X% mais caro ou mais barato, ou paridade).
- Cinco cartões: `Índice de Tarifa`, `Variação do Índice (7 dias)`, `% Mais Caros que Todos`, `Saídas Monitoradas` e `Observações de Tarifa`.
- Linha: `Índice (saídas com curva completa)` por `DataSaida[date_day]`, com linha de paridade em 1. Só entram saídas vistas em todas as antecedências (a partir de 60 dias depois do início das capturas e até a última captura).
- Barras: `% Mais Caros que Todos` por `Rota[city_pair]`.

**Curva de antecedência**
- Linhas: `Nossa Tarifa Média` e `Tarifa Média do Mercado` por `Curva[Antecedência (eixo)]`, coluna calculada com a antecedência negativa e formato `0;0;0`, para o eixo contínuo ir de 60 dias antes (esquerda) ao dia da viagem (direita).
- Colunas: `Diferença do Mercado` por `antecedence_band`, divergindo a partir de zero.
- Linhas: `Taxa de Esgotamento - Nossa` e `- Mercado` pelo mesmo eixo de antecedência.
- Matriz: rota x faixa de antecedência com `Distância para o Mais Barato`, gradiente verde (`#63BE7B`, -5%), branco (0) e vermelho (`#F8696B`, 25%).

**Concorrentes**
- Barras: `Mudanças por Saída` por empresa (revela quem tem tarifa fixa).
- Colunas: `Vezes que Foi o Mais Barato` por empresa.
- Dispersão: `Taxa de Esgotamento` (X) x `Tarifa Média` (Y), um ponto por empresa, com rótulos e a nossa empresa destacada. O eixo X é ampliado: as taxas são muito parecidas.
- Matriz: empresa x classe com `Tarifa Média` e `Variação Média por Mudança`.

**Saída (detalhe)**
- Segmentações: rota, classe e data da saída com seleção única; horário (`Saida[departure_time]`) também com seleção única e filtro de visual `Horário disponível no recorte = 1`. Sem horário selecionado, a página compara todas as empresas do dia; com um horário, isola aquela saída.
- Linhas em degrau: `Tarifa Média` por `DataCaptura[date_day]`, legenda = empresa. Subtítulo dinâmico (`Subtítulo Evolução da Tarifa`).
- Tabela de `Periodo`: empresa, saída, tarifa (R$), esgotado (Sim/Não, coluna criada no Power Query), desde, até (exclusive), antecedência inicial e variação.

## 5. Atualização

- Power BI Service: publique e configure a credencial do BigQuery no conjunto de
  dados (OAuth da conta Google). O conector do BigQuery não precisa de gateway.
- Agende a atualização para depois do `dbt build` (por exemplo, dbt às 6h e
  Power BI às 7h).
