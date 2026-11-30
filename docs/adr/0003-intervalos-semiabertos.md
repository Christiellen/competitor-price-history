# ADR 0003 - Períodos de tarifa como intervalos semiabertos

- **Status:** aceita
- **Data:** 2026-11

## Contexto

A `fct_fare_interval` guarda cada período de mesma tarifa de uma saída com
`valid_from` e `valid_to`. A primeira versão gravava `valid_to` como a véspera do
período seguinte (intervalo fechado), enquanto o `ai_context` do modelo orientava
a consulta `valid_to > data` (intervalo semiaberto). Quem seguisse a orientação,
inclusive um agente de IA, perderia o último dia de cada período.

## Opções

1. **Fechado `[valid_from, valid_to]`:** `valid_to` é o último dia do período.
   Lê bem para pessoas, mas exige `date_sub` no SQL e `<=` nas consultas, e quebra
   se a granularidade mudar de dia para hora.
2. **Semiaberto `[valid_from, valid_to)`:** `valid_to` é o início do período
   seguinte e não pertence a este.

## Decisão

Opção 2. `valid_to = lead(valid_from)`, sem ajuste; o período vigente tem
`valid_to` nulo. A tarifa numa data D é a do período com `valid_from <= D` e
(`valid_to > D` ou `valid_to` nulo). É a mesma convenção dos snapshots do dbt
(`dbt_valid_from` / `dbt_valid_to`).

## Consequências

- Períodos consecutivos encostam sem buraco nem sobreposição: o `valid_to` de um
  é o `valid_from` do seguinte.
- O teste `fare_interval_dates_are_ordered` passou a exigir `valid_to > last_seen_date`.
- A regra está no `ai_context` do modelo, na descrição das colunas e em
  `docs/ai-context.md`.
- Quem consumia `valid_to` como último dia do período precisa trocar `<=` por `<`.
