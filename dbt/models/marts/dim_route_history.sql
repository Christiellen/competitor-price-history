-- Histórico do cadastro de rotas (SCD tipo 2), a partir de snap_routes.
-- Responde "qual era a distância cadastrada da rota em tal data". Regras na
-- macro scd2_history e no ADR 0004.
{{ scd2_history(ref('snap_routes'), 'route_id', ['origin_locality_id', 'destination_locality_id', 'distance_km']) }}
