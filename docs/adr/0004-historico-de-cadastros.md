# ADR 0004 - Histórico de cadastros a partir dos snapshots

- **Status:** aceita
- **Data:** 2026-11

## Contexto

Os snapshots `snap_routes` e `snap_competitors` guardavam cada versão dos
cadastros, mas nenhum modelo os lia: as dimensões usavam só o cadastro atual.
Uma empresa que troca de canal de venda (site para aplicativo, por exemplo)
reescreveria o passado de todas as análises por canal.

Usar o snapshot diretamente tem três problemas:

1. `dbt_valid_from` marca quando o dbt rodou, não quando o cadastro mudou;
2. o snapshot começou a rodar depois que já existiam meses de capturas, então
   nenhuma captura antiga encontraria versão vigente;
3. os fatos se juntam por data de captura, e o snapshot trabalha com timestamp.

## Decisão

- A macro `scd2_history` gera uma dimensão histórica por **data** a partir de
  cada snapshot (`dim_route_history`, `dim_competitor_history`).
- A **primeira versão** de cada chave vale desde `var('start_date')`. É uma
  premissa explícita: sem informação anterior, o primeiro cadastro conhecido é
  tratado como o de sempre.
- Mais de uma mudança no mesmo dia: vale a última versão do dia.
- Intervalo semiaberto `[valid_from, valid_to)`, como no ADR 0003; chave removida
  da origem encerra na data da remoção.
- O `fct_fare_snapshot_daily` traz `competitor_channel` por join de intervalo
  (versão vigente na data da captura).

## Consequências

- Mudanças de cadastro deixam de reescrever o passado nas análises por canal.
- Testes garantem que toda linha do snapshot diário encontra uma versão e que as
  versões se encadeiam sem buraco nem sobreposição.
- O `agg_fare_curve` continua usando `is_own_company` do cadastro atual: é um
  atributo que não muda.
- Como o snapshot diário é incremental, uma correção retroativa de cadastro só
  chega às datas antigas com `--full-refresh`.
