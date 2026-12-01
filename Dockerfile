# Imagem de execução do dbt (dbt-bigquery + o projeto).
# É a peça que o Cloud Run Job executaria na arquitetura do ADR 0005.
#
#   docker build -t price-history-dbt .
#   docker run --rm -e GCP_PROJECT=meu-projeto -e DBT_DATASET=dev \
#     -v "$HOME/.config/gcloud:/home/dbt/.config/gcloud:ro" \
#     price-history-dbt build
#
# Sem chave dentro da imagem: localmente usa as credenciais do
# `gcloud auth application-default login` montadas no contêiner; no Google
# Cloud, a conta de serviço do próprio job (método oauth do profiles.yml).

FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    DBT_PROFILES_DIR=/app/dbt \
    DBT_TARGET=dev \
    GCP_LOCATION=US \
    DBT_SEND_ANONYMOUS_USAGE_STATS=false

RUN pip install "dbt-bigquery>=1.10,<2" \
 && useradd --create-home --uid 1000 dbt

WORKDIR /app/dbt
COPY --chown=dbt:dbt dbt/ /app/dbt/

USER dbt
# pacotes resolvidos na construção: a execução não depende do dbt Hub
RUN GCP_PROJECT=build-only dbt deps

ENTRYPOINT ["dbt"]
CMD ["build"]
