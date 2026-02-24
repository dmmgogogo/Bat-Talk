-- ==========================================
-- Call Diagnostics Dashboard Queries
-- ==========================================
-- 默认统计最近 7 天，可自行调整 WHERE created_at 条件。

-- 1) 通话建立耗时分布（setup_ms）
WITH call_end AS (
  SELECT
    call_id,
    MAX(created_at) AS created_at,
    MAX(CASE WHEN event = 'call_session_ended' THEN payload_json END) AS payload
  FROM call_diag_events
  WHERE created_at >= NOW() - INTERVAL '7 days'
  GROUP BY call_id
),
parsed AS (
  SELECT
    call_id,
    created_at,
    NULLIF((payload::jsonb ->> 'setup_ms'), '')::INT AS setup_ms
  FROM call_end
  WHERE payload IS NOT NULL
)
SELECT
  COUNT(*) AS total_calls,
  ROUND(AVG(setup_ms)::numeric, 2) AS avg_setup_ms,
  PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY setup_ms) AS p50_setup_ms,
  PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY setup_ms) AS p90_setup_ms,
  PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY setup_ms) AS p95_setup_ms
FROM parsed
WHERE setup_ms IS NOT NULL;


-- 2) 失败阶段分布
WITH failed_calls AS (
  SELECT DISTINCT call_id
  FROM call_diag_events
  WHERE created_at >= NOW() - INTERVAL '7 days'
    AND event = 'call_session_ended'
    AND payload_json::jsonb ->> 'result' = 'failed'
),
first_failure AS (
  SELECT
    e.call_id,
    MIN(e.created_at) AS first_failed_at
  FROM call_diag_events e
  JOIN failed_calls f ON f.call_id = e.call_id
  WHERE e.event IN (
    'turn_credentials_failed',
    'ice_failed',
    'remote_candidate_add_failed',
    'call_marked_failed'
  )
  GROUP BY e.call_id
),
stage_pick AS (
  SELECT
    ff.call_id,
    e.stage,
    e.event
  FROM first_failure ff
  JOIN call_diag_events e
    ON e.call_id = ff.call_id
   AND e.created_at = ff.first_failed_at
)
SELECT
  COALESCE(stage, 'unknown') AS failure_stage,
  COALESCE(event, 'unknown') AS failure_event,
  COUNT(*) AS failed_calls
FROM stage_pick
GROUP BY 1, 2
ORDER BY failed_calls DESC;


-- 3) relay / tcp 占比（基于 selected_candidate_pair）
WITH ended_calls AS (
  SELECT DISTINCT call_id
  FROM call_diag_events
  WHERE created_at >= NOW() - INTERVAL '7 days'
    AND event = 'call_session_ended'
),
candidate_stat AS (
  SELECT
    call_id,
    MAX(payload_json::jsonb -> 'local_candidate_types') AS local_types_end,
    MAX(payload_json::jsonb -> 'remote_candidate_types') AS remote_types_end
  FROM call_diag_events
  WHERE created_at >= NOW() - INTERVAL '7 days'
    AND event = 'call_session_ended'
  GROUP BY call_id
),
selected_pair AS (
  SELECT
    call_id,
    MAX(payload_json::jsonb) AS pair_payload
  FROM call_diag_events
  WHERE created_at >= NOW() - INTERVAL '7 days'
    AND event = 'selected_candidate_pair'
  GROUP BY call_id
)
SELECT
  COUNT(*) AS total_calls,
  COUNT(*) FILTER (
    WHERE COALESCE((local_types_end ->> 'relay')::INT, 0) > 0
       OR COALESCE((remote_types_end ->> 'relay')::INT, 0) > 0
  ) AS relay_calls,
  ROUND(
    100.0 * COUNT(*) FILTER (
      WHERE COALESCE((local_types_end ->> 'relay')::INT, 0) > 0
         OR COALESCE((remote_types_end ->> 'relay')::INT, 0) > 0
    ) / NULLIF(COUNT(*), 0),
    2
  ) AS relay_ratio_percent,
  COUNT(*) FILTER (
    WHERE LOWER(COALESCE(pair_payload -> 'local_candidate' ->> 'protocol', '')) = 'tcp'
       OR LOWER(COALESCE(pair_payload -> 'remote_candidate' ->> 'protocol', '')) = 'tcp'
  ) AS tcp_calls,
  ROUND(
    100.0 * COUNT(*) FILTER (
      WHERE LOWER(COALESCE(pair_payload -> 'local_candidate' ->> 'protocol', '')) = 'tcp'
         OR LOWER(COALESCE(pair_payload -> 'remote_candidate' ->> 'protocol', '')) = 'tcp'
    ) / NULLIF(COUNT(*), 0),
    2
  ) AS tcp_ratio_percent
FROM ended_calls ec
JOIN candidate_stat cs ON cs.call_id = ec.call_id
LEFT JOIN selected_pair sp ON sp.call_id = ec.call_id;
