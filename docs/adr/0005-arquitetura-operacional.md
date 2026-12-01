# ADR 0005 - Arquitetura operacional

- **Status:** proposta. Implementados: imagem de execução (`Dockerfile`) e
  registro de execuções (`pipeline_execution_log`). O restante está desenhado,
  mas não implantado.
- **Data:** 2026-11

## Contexto

Hoje o pipeline roda à mão: `load_to_bigquery.py` e depois `dbt build`, a partir
de um computador autenticado com `gcloud auth application-default login`. O CI
valida o projeto em cada pull request, mas usa uma chave JSON de service account
guardada como segredo no GitHub.

Em produção, o scraper entregaria um arquivo por dia e o pipeline precisaria:

1. rodar sozinho, depois da chegada do arquivo;
2. parar quando a fonte não chegou ou mudou de formato, sem publicar dado
   quebrado;
3. avisar alguém quando falhar;
4. guardar o histórico de execuções (o que rodou, quanto processou, o que
   alertou);
5. não depender de chaves de longa duração.

## Decisão

Arquitetura de destino, toda serverless e cobrada por uso:

```
Cloud Scheduler (diário, 06:00 America/Sao_Paulo)
        │
        ▼
Cloud Workflows: pipeline-tarifas
        │ 1. Cloud Run Job "ingestao"   → load_to_bigquery.py --start D-1 --end D-1
        │ 2. Cloud Run Job "dbt"        → dbt source freshness
        │ 3. Cloud Run Job "dbt"        → dbt build
        │ 4. API do Power BI            → atualização do modelo semântico
        │    (falha em qualquer passo interrompe os seguintes: o painel só
        │     é atualizado depois de um build sem erro)
        ▼
BigQuery: raw → staging → intermediate → marts → Power BI
          <dataset>_meta.pipeline_execution_log (on-run-end do dbt)
        │
        ▼
Cloud Logging + Cloud Monitoring: logs dos jobs e alerta por e-mail quando a
execução do Workflow falha ou o job é interrompido
```

| Peça | Escolha | Motivo |
|---|---|---|
| Execução | **Cloud Run Job** com a imagem do `Dockerfile` | Contêiner sem servidor, cobrado pelos segundos de execução. A mesma imagem roda no computador e no Google Cloud. |
| Orquestração | **Cloud Workflows** | Quatro passos em sequência, com retentativa e parada no erro. Não precisa de um cluster sempre ligado. |
| Publicação | Atualização do modelo semântico do Power BI pela API, como último passo | Um `build` com erro pode deixar os marts parcialmente atualizados (os testes rodam depois de cada modelo ser gravado). Atualizar o painel só depois do `build` completo impede que ele mostre uma execução pela metade. |
| Agendamento | **Cloud Scheduler** | Dispara o Workflow uma vez por dia. |
| Autenticação na execução | Conta de serviço própria do job, **sem chave** | O `profiles.yml` usa o método `oauth`, que pega a credencial do ambiente. Papéis mínimos: BigQuery Data Editor nos datasets do projeto e BigQuery Job User. |
| Autenticação no CI | **Workload Identity Federation** | O GitHub Actions troca o token OIDC da execução por uma credencial de curta duração. Substitui o segredo `GCP_SA_KEY` e acaba com a chave JSON guardada no GitHub. |
| Histórico de execuções | `pipeline_execution_log` (macro no `on-run-end`) | Uma linha por nó: status, linhas, bytes, duração, job do BigQuery e mensagem. Fica no BigQuery, ao lado dos dados, e responde "quanto este modelo custa por dia" ou "desde quando este teste alerta". |
| Alertas | **Cloud Logging e Cloud Monitoring** sobre os jobs e o Workflow | Falha de execução vira alerta. Cobrem o que o `pipeline_execution_log` não vê: o registro é gravado no fim da execução (`on-run-end`), então um contêiner encerrado ou uma interrupção do ambiente não deixam linha na tabela, mas deixam log e falha no Workflow. Os alertas de qualidade (severidade `warn`) ficam no `pipeline_execution_log` e podem virar um segundo alerta quando passarem de um limite. |

O que o pipeline já tem e continua valendo nessa arquitetura:

- `dbt source freshness` com erro em 4 dias impede o `build` com fonte parada;
- contracts são verificados antes de gravar: com falha, a tabela do modelo não
  muda. Testes com severidade `error` rodam depois que o modelo foi gravado e
  impedem os modelos seguintes, mas não desfazem a gravação; por isso a
  publicação no Power BI é um passo separado, depois do `build`;
- incremental por datas afetadas e carga bruta idempotente: reexecutar o
  Workflow inteiro é seguro;
- `maximum_bytes_billed` de 10 GB e alerta de orçamento como travas de custo.

### Alternativas consideradas

- **Cloud Composer (Airflow):** resolve dependências complexas, mas mantém um
  ambiente ligado o tempo todo, com custo mensal fixo alto para três passos por
  dia.
- **Agendamento no GitHub Actions (`schedule`):** o mais simples e sem custo de
  orquestração. É uma boa primeira etapa, mas mistura CI com produção, não tem
  retentativa por passo e o horário de execução não é garantido.
- **dbt Cloud:** agenda e guarda o histórico do dbt, mas não cobre a carga
  bruta e tem licença por usuário.

## Por que não está rodando

- **Os dados são sintéticos.** O gerador cria o histórico inteiro de uma vez;
  não existe uma fonte que entregue um arquivo novo por dia. Agendar o pipeline
  só repetiria a mesma carga.
- **Custo e manutenção sem retorno.** O projeto roda num orçamento de US$ 2 por
  mês. Jobs diários, conta de serviço, federação de identidade e alertas
  precisariam de manutenção para um pipeline sem dado novo.
- **O que dá para validar sem nuvem já está feito:** a imagem roda o mesmo
  `dbt build` do computador, e o `pipeline_execution_log` grava cada execução
  manual. Implantar o restante é configuração (`gcloud run jobs create`,
  definição do Workflow em YAML, `gcloud scheduler jobs create`), sem mudança
  no projeto dbt.

## Consequências

- O runbook ([`docs/runbook.md`](../runbook.md)) cobre a operação manual de
  hoje e os mesmos diagnósticos servem para a execução agendada.
- Implantar exige: Artifact Registry para as imagens, duas contas de serviço
  (execução e CI), o pool de Workload Identity Federation ligado ao repositório
  e o canal de notificação do Monitoring.
- O `Dockerfile` atual empacota só o dbt. A ingestão (`load_to_bigquery.py`,
  `google-cloud-bigquery`) precisa de uma segunda imagem ou de um segundo
  estágio na mesma imagem antes de virar o job "ingestao".
- O CI ainda autentica com a chave JSON do segredo `GCP_SA_KEY`. A troca por
  Workload Identity Federation está desenhada aqui, mas não implementada.
- Com dados reais chegando, o primeiro passo seria o agendamento no GitHub
  Actions com Workload Identity Federation (custo zero), e a migração para
  Workflows quando houver mais de uma fonte ou dependência entre cargas.
