-- Watch Talk, p50/p90 per UTC day for each hop (docs/plan-observability.md → Voice input → Watch Talk).
-- Live data only. Run: ./query.sh "$(cat talk-hops.sql)"
WITH talks AS (
  SELECT toDate(Timestamp) AS day, Body FROM otel_logs
  WHERE ServiceName = 'mclaude-ios' AND EventName = 'mclaude.voice.talk' AND Timestamp > now() - INTERVAL 30 DAY
    AND ResourceAttributes['mclaude.simulator'] != 'true' AND ResourceAttributes['mclaude.server.port'] IN ('', '8377')
),
relay AS (SELECT day, r FROM talks ARRAY JOIN JSONExtractArrayRaw(Body, 'relay') AS r),
hops AS (
  SELECT day, '1 watch<->phone (hop_ms)' AS hop, JSONExtractInt(w, 'hop_ms') AS ms
    FROM talks ARRAY JOIN JSONExtractArrayRaw(Body, 'watch') AS w
    WHERE JSONExtractString(w, 'kind') = 'chunks_reply' AND JSONHas(w, 'hop_ms')
  UNION ALL SELECT day, '2 watch->phone one-way (wcs_ms)', JSONExtractInt(r, 'wcs_ms') FROM relay WHERE JSONHas(r, 'wcs_ms')
  UNION ALL SELECT day, '3 phone wait (wait_ms)', JSONExtractInt(r, 'wait_ms') FROM relay WHERE JSONHas(r, 'wait_ms')
  UNION ALL SELECT day, '4 phone->server upload (ms)', JSONExtractInt(r, 'ms') FROM relay
  UNION ALL SELECT day, '5 network (ms - server_ms)', JSONExtractInt(r, 'ms') - JSONExtractInt(r, 'server_ms') FROM relay WHERE JSONHas(r, 'server_ms')
  UNION ALL SELECT day, '6 new-connection handshake (connect_ms)', JSONExtractInt(r, 'connect_ms') FROM relay WHERE JSONExtractBool(r, 'reused') = 0 AND JSONHas(r, 'connect_ms')
  UNION ALL SELECT day, '7 server handling (server_ms)', JSONExtractInt(r, 'server_ms') FROM relay WHERE JSONHas(r, 'server_ms')
  UNION ALL SELECT day, '0 watch chunk round trip (chunks_reply.ms)', JSONExtractInt(w, 'ms')
    FROM talks ARRAY JOIN JSONExtractArrayRaw(Body, 'watch') AS w WHERE JSONExtractString(w, 'kind') = 'chunks_reply'
)
SELECT day, hop, count() AS n, round(quantile(0.5)(ms)) AS p50, round(quantile(0.9)(ms)) AS p90
FROM hops GROUP BY day, hop ORDER BY day, hop
