-- Histórico do cadastro de empresas (SCD tipo 2), a partir de snap_competitors.
-- Usado no join por intervalo do fct_fare_snapshot_daily (canal vigente na
-- data da captura). Regras na macro scd2_history e no ADR 0004.
{{ scd2_history(ref('snap_competitors'), 'competitor_id', ['competitor_name', 'channel', 'is_own_company']) }}
